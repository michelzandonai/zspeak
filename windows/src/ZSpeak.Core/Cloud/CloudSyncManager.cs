using System.Text.Json;
using ZSpeak.Core.Models;
using ZSpeak.Core.Persistence;

namespace ZSpeak.Core.Cloud;

/// <summary>
/// Coordena autenticação multi-tenant e sincronização bidirecional offline-first no Windows:
/// - Pull paginado com cursor opaco (`cursor` / `nextCursor` / `hasMore`) baseado em `server_synced_at`
/// - Push baseado em dirty-flag local (sem comparação frágil de relógios)
/// - Fila `pendingResync` para nunca descartar mutações ocorridas durante `SyncNowAsync`
/// - HTTP 401 preserva TODOS os dados e WAVs locais (pede apenas re-login)
/// - Logout explícito preserva todos os arquivos WAV locais em disco
/// - HTTP 400/422 em `change-password` preserva a sessão ativa
/// </summary>
public sealed class CloudSyncManager : IDisposable
{
    private const int MaxSyncPages = 100;
    private const int DefaultPageLimit = 200;

    private readonly CloudAccountStore _accountStore;
    private readonly ICloudSyncClient _client;
    private readonly VocabularyStore _vocabularyStore;
    private readonly HistoryStore _historyStore;
    private readonly Func<AppSettings> _getSettings;
    private readonly Func<AppSettings, Task> _applyRemoteSettings;
    private readonly TimeSpan _debounceDelay;
    private readonly SemaphoreSlim _syncLock = new(1, 1);
    private readonly object _scheduleLock = new();

    private CancellationTokenSource? _debounceCts;
    private CancellationTokenSource? _periodicCts;
    private volatile bool _isSyncing;
    private volatile bool _pendingResync;
    private int _consecutiveFailures;
    private IReadOnlyList<CloudSessionInfo> _sessions = Array.Empty<CloudSessionInfo>();
    private string? _errorMessage;
    private string _registrationMode = "closed";
    private bool _disposed;

    public event Action? StateChanged;
    public event Action? DataChanged;

    public CloudSyncManager(
        CloudAccountStore accountStore,
        ICloudSyncClient client,
        VocabularyStore vocabularyStore,
        HistoryStore historyStore,
        Func<AppSettings> getSettings,
        Func<AppSettings, Task> applyRemoteSettings,
        TimeSpan? debounceDelay = null)
    {
        _accountStore = accountStore;
        _client = client;
        _vocabularyStore = vocabularyStore;
        _historyStore = historyStore;
        _historyStore.HasCloudOwner = () => accountStore.CurrentUser is not null || accountStore.LastSyncedUserId is not null;
        _getSettings = getSettings;
        _applyRemoteSettings = applyRemoteSettings;
        _debounceDelay = debounceDelay ?? TimeSpan.FromMilliseconds(1500);

        _vocabularyStore.LocalMutation += ScheduleSync;
        _historyStore.LocalMutation += ScheduleSync;
    }

    public CloudUserProfile? User => _accountStore.CurrentUser;
    public string BaseUrl
    {
        get => _accountStore.BaseUrl;
        set
        {
            _accountStore.BaseUrl = value;
            NotifyStateChanged();
        }
    }

    public bool SessionExpired => _accountStore.SessionExpired;
    public bool IsAuthenticated => User is not null && !string.IsNullOrWhiteSpace(_accountStore.Token) && !SessionExpired;
    public bool IsSyncing => _isSyncing;
    public bool HasPendingResync => _pendingResync;
    public string? LastSyncAt => _accountStore.LastSyncAt;
    public string? LastSyncCursor => _accountStore.LastSyncCursor;
    public string? ErrorMessage => _errorMessage;
    public string RegistrationMode => _registrationMode;
    public IReadOnlyList<CloudSessionInfo> Sessions => _sessions;

    /// <summary>
    /// Sinaliza que uma preferência sincronizável mudou localmente e deve ser enviada no próximo sync.
    /// </summary>
    public void MarkPreferencesDirty()
    {
        _accountStore.MarkPreferencesDirty();
        ScheduleSync();
    }

    public void StartPeriodicSync(TimeSpan? interval = null)
    {
        StopPeriodicSync();
        var period = interval ?? TimeSpan.FromMinutes(2);
        var cts = new CancellationTokenSource();
        _periodicCts = cts;
        _ = Task.Run(async () =>
        {
            using var timer = new PeriodicTimer(period);
            try
            {
                while (await timer.WaitForNextTickAsync(cts.Token).ConfigureAwait(false))
                {
                    if (IsAuthenticated && !_isSyncing)
                    {
                        await SyncNowAsync(userInitiated: false, cancellationToken: cts.Token).ConfigureAwait(false);
                    }
                }
            }
            catch (OperationCanceledException)
            {
                // Encerramento normal do timer periódico.
            }
        }, cts.Token);
    }

    public void StopPeriodicSync()
    {
        var cts = Interlocked.Exchange(ref _periodicCts, null);
        if (cts is not null)
        {
            cts.Cancel();
            cts.Dispose();
        }
    }

    public async Task RefreshAuthConfigAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            var config = await _client.GetAuthConfigAsync(_accountStore.BaseUrl, cancellationToken).ConfigureAwait(false);
            if (!string.IsNullOrWhiteSpace(config.RegistrationMode))
            {
                _registrationMode = config.RegistrationMode;
                NotifyStateChanged();
            }
        }
        catch
        {
            // Endpoint opcional; mantém modo padrão conservador.
        }
    }

    public async Task RegisterAsync(
        string name,
        string email,
        string password,
        string? inviteCode = null,
        CancellationToken cancellationToken = default)
    {
        var response = await _client.RegisterAsync(
            _accountStore.BaseUrl,
            name,
            email,
            password,
            inviteCode,
            cancellationToken).ConfigureAwait(false);

        await ApplyAuthenticatedSessionAsync(response.Token, response.User, isNewRegistration: true, cancellationToken)
            .ConfigureAwait(false);
        await SyncNowAsync(userInitiated: true, cancellationToken: cancellationToken).ConfigureAwait(false);
    }

    public async Task LoginAsync(
        string email,
        string password,
        CancellationToken cancellationToken = default)
    {
        var response = await _client.LoginAsync(
            _accountStore.BaseUrl,
            email,
            password,
            cancellationToken).ConfigureAwait(false);

        await ApplyAuthenticatedSessionAsync(response.Token, response.User, isNewRegistration: false, cancellationToken)
            .ConfigureAwait(false);
        await SyncNowAsync(userInitiated: true, cancellationToken: cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Logout explícito: revoga sessão no servidor (best-effort), isola textos/vocabulário sincronizados
    /// e PRESERVA todos os arquivos WAV locais em disco.
    /// </summary>
    public async Task LogoutAsync(CancellationToken cancellationToken = default)
    {
        string? token;
        string server;
        await _syncLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            token = _accountStore.Token;
            server = _accountStore.BaseUrl;
            if ((_accountStore.CurrentUser?.Id ?? _accountStore.LastSyncedUserId) is { } owner)
                await SavePendingAsync(owner, cancellationToken).ConfigureAwait(false);
            CancelDebounce();
            StopPeriodicSync();
            _pendingResync = false;
            await ResetLocalStoresAsync().ConfigureAwait(false);
            _accountStore.ClearSession();
            _sessions = Array.Empty<CloudSessionInfo>();
            _errorMessage = null;
        }
        finally { _syncLock.Release(); }

        if (!string.IsNullOrWhiteSpace(token))
        {
            try { await _client.LogoutAsync(server, token, cancellationToken).ConfigureAwait(false); }
            catch { /* A sessão local já foi isolada. */ }
        }

        DataChanged?.Invoke();
        NotifyStateChanged();
    }

    public async Task ChangePasswordAsync(
        string currentPassword,
        string newPassword,
        bool revokeOtherSessions,
        CancellationToken cancellationToken = default)
    {
        var token = _accountStore.Token;
        if (string.IsNullOrWhiteSpace(token) || SessionExpired)
        {
            throw new CloudApiException(
                CloudApiErrorKind.Unauthenticated,
                "Sessão expirada ou inválida. Entre novamente na sua conta.");
        }

        try
        {
            await _client.ChangePasswordAsync(
                _accountStore.BaseUrl,
                token,
                currentPassword,
                newPassword,
                revokeOtherSessions,
                cancellationToken).ConfigureAwait(false);
            _errorMessage = null;
            await RefreshSessionsAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (CloudApiException ex) when (ex.Kind == CloudApiErrorKind.Unauthenticated)
        {
            HandleUnauthorizedWithoutWipe(ex.Message);
            throw;
        }
        // HTTP 400/422 (InvalidCurrentPassword / ValidationError) propaga sem invalidar sessão nem dados locais.
    }

    public async Task RefreshSessionsAsync(CancellationToken cancellationToken = default)
    {
        var token = _accountStore.Token;
        if (string.IsNullOrWhiteSpace(token) || SessionExpired)
        {
            _sessions = Array.Empty<CloudSessionInfo>();
            NotifyStateChanged();
            return;
        }

        try
        {
            _sessions = await _client.ListSessionsAsync(_accountStore.BaseUrl, token, cancellationToken).ConfigureAwait(false);
            NotifyStateChanged();
        }
        catch (CloudApiException ex) when (ex.Kind == CloudApiErrorKind.Unauthenticated)
        {
            HandleUnauthorizedWithoutWipe(ex.Message);
        }
        catch (Exception ex)
        {
            _errorMessage = ex.Message;
            NotifyStateChanged();
        }
    }

    public async Task RevokeSessionAsync(string sessionId, CancellationToken cancellationToken = default)
    {
        var token = _accountStore.Token;
        if (string.IsNullOrWhiteSpace(token) || SessionExpired)
        {
            return;
        }

        try
        {
            await _client.RevokeSessionAsync(_accountStore.BaseUrl, token, sessionId, cancellationToken).ConfigureAwait(false);
            await RefreshSessionsAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (CloudApiException ex) when (ex.Kind == CloudApiErrorKind.Unauthenticated)
        {
            HandleUnauthorizedWithoutWipe(ex.Message);
        }
        catch (Exception ex)
        {
            _errorMessage = ex.Message;
            NotifyStateChanged();
        }
    }

    /// <summary>
    /// Agenda um sync debounced. Se um sync já estiver em andamento, marca `pendingResync`
    /// para executar um novo ciclo imediatamente ao terminar sem perder a mutação local.
    /// </summary>
    public void ScheduleSync()
    {
        if (_disposed || !IsAuthenticated)
        {
            return;
        }

        if (_isSyncing)
        {
            _pendingResync = true;
            return;
        }

        CancellationTokenSource cts;
        lock (_scheduleLock)
        {
            _debounceCts?.Cancel();
            _debounceCts?.Dispose();
            cts = new CancellationTokenSource();
            _debounceCts = cts;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(_debounceDelay, cts.Token).ConfigureAwait(false);
                if (!cts.IsCancellationRequested)
                {
                    await SyncNowAsync(userInitiated: false, cancellationToken: cts.Token).ConfigureAwait(false);
                }
            }
            catch (OperationCanceledException)
            {
                // Debounce substituído ou cancelado.
            }
        });
    }

    /// <summary>
    /// Executa sincronização bidirecional completa (pull paginado + push dirty-flag).
    /// Retorna true se sincronizou com sucesso e false em caso de falha.
    /// </summary>
    public async Task<bool> SyncNowAsync(bool userInitiated = false, CancellationToken cancellationToken = default)
    {
        if (!IsAuthenticated)
        {
            if (userInitiated && SessionExpired)
            {
                _errorMessage = "Sessão expirada. Entre novamente para sincronizar (seus dados locais estão preservados).";
                NotifyStateChanged();
            }
            return false;
        }

        if (_isSyncing)
        {
            _pendingResync = true;
            return false;
        }

        await _syncLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        var succeeded = false;
        try
        {
            while (true)
            {
                _pendingResync = false;
                if (!IsAuthenticated)
                {
                    break;
                }

                _isSyncing = true;
                if (userInitiated)
                {
                    _errorMessage = null;
                }
                NotifyStateChanged();

                CreatePreCloudBackupsIfNeeded();
                var cycleOk = await RunSingleSyncCycleAsync(userInitiated, cancellationToken).ConfigureAwait(false);
                succeeded = cycleOk;

                if (!cycleOk || !_pendingResync || !IsAuthenticated)
                {
                    break;
                }

                // Novo ciclo imediato disparado por mutação local durante o sync anterior.
                userInitiated = false;
            }
        }
        finally
        {
            _isSyncing = false;
            _syncLock.Release();
            NotifyStateChanged();
        }

        return succeeded;
    }

    private async Task<bool> RunSingleSyncCycleAsync(bool userInitiated, CancellationToken cancellationToken)
    {
        var activeUser = _accountStore.CurrentUser;
        var token = _accountStore.Token;
        if (activeUser is null || string.IsNullOrWhiteSpace(token))
        {
            return false;
        }

        try
        {
            var previousUserId = _accountStore.LastSyncedUserId;
            var isInitialPull = !string.Equals(previousUserId, activeUser.Id, StringComparison.Ordinal)
                || string.IsNullOrWhiteSpace(_accountStore.LastSyncCursor);

            if (!string.IsNullOrWhiteSpace(previousUserId)
                && !string.Equals(previousUserId, activeUser.Id, StringComparison.Ordinal))
            {
                await SavePendingAsync(previousUserId, cancellationToken).ConfigureAwait(false);
                await ResetLocalStoresAsync().ConfigureAwait(false);
                _accountStore.LastSyncedUserId = null;
                _accountStore.LastSyncCursor = null;
                _accountStore.LastSyncAt = null;
            }

            // 1) PULL PAGINADO baseado em server_synced_at (`cursor` / `nextCursor` / `hasMore`)
            var currentCursor = isInitialPull ? null : _accountStore.LastSyncCursor;
            var latestPullCursor = currentCursor;
            var latestServerTime = _accountStore.LastSyncAt;
            var anyDataChanged = false;
            CloudPreferencesDto? latestRemotePrefs = null;

            for (var pageIndex = 0; pageIndex < MaxSyncPages; pageIndex++)
            {
                var pullRes = await _client.PullSyncAsync(
                    _accountStore.BaseUrl,
                    token,
                    cursor: currentCursor,
                    limit: DefaultPageLimit,
                    cancellationToken: cancellationToken).ConfigureAwait(false);

                var vocabChanged = await _vocabularyStore.ApplyRemoteDeltaAsync(
                    pullRes.Vocabulary,
                    rekeyedIds: null,
                    isInitialAccountPull: isInitialPull,
                    cancellationToken: cancellationToken).ConfigureAwait(false);
                var historyChanged = await _historyStore.ApplyRemoteRecordsAsync(
                    pullRes.Transcriptions,
                    cancellationToken: cancellationToken).ConfigureAwait(false);

                if (vocabChanged || historyChanged)
                {
                    anyDataChanged = true;
                }

                if (pullRes.Preferences is not null)
                {
                    latestRemotePrefs = pullRes.Preferences;
                }

                if (!string.IsNullOrWhiteSpace(pullRes.ServerTime))
                {
                    latestServerTime = pullRes.ServerTime;
                }

                var pageCursor = !string.IsNullOrWhiteSpace(pullRes.NextCursor)
                    ? pullRes.NextCursor
                    : pullRes.ServerTime;
                if (!string.IsNullOrWhiteSpace(pageCursor))
                {
                    latestPullCursor = pageCursor;
                }

                if (!pullRes.HasMore
                    || string.IsNullOrWhiteSpace(pullRes.NextCursor)
                    || string.Equals(pullRes.NextCursor, currentCursor, StringComparison.Ordinal))
                {
                    break;
                }

                currentCursor = pullRes.NextCursor;
            }

            // Aplica preferências remotas somente se não houver alteração local mais recente pendente.
            if (latestRemotePrefs is not null)
            {
                var remotePrefUpdated = CloudTimestamp.ParseOrNull(latestRemotePrefs.UpdatedAt);
                var localPrefUpdated = _accountStore.PreferencesUpdatedAt;
                var localWins = _accountStore.PreferencesDirty
                    && localPrefUpdated is not null
                    && (remotePrefUpdated is null || localPrefUpdated > remotePrefUpdated);

                if (!localWins)
                {
                    var appliedSettings = MergeRemotePreferences(_getSettings(), latestRemotePrefs.Values);
                    await _applyRemoteSettings(appliedSettings).ConfigureAwait(false);
                    _accountStore.ClearPreferencesDirty();
                    anyDataChanged = true;
                }
            }

            // 2) PUSH DIRTY-FLAG LOCAL (sem comparação de relógio local vs relógio do servidor!)
            var (localVocab, rawVocabWatermarks) = _vocabularyStore.GetSyncableSnapshot(includeAll: isInitialPull);
            var (localTranscriptions, historyWatermarks) = _historyStore.GetSyncableSnapshot(includeAll: isInitialPull);
            var pushPrefsTimestamp = _accountStore.PreferencesDirty
                ? (_accountStore.PreferencesUpdatedAt ?? DateTimeOffset.UtcNow)
                : (DateTimeOffset?)null;
            var localPrefs = pushPrefsTimestamp is { } prefTs
                ? BuildPreferencesDto(_getSettings(), prefTs)
                : null;

            if (localVocab.Count > 0 || localTranscriptions.Count > 0 || localPrefs is not null)
            {
                var request = new CloudSyncPushRequest
                {
                    Vocabulary = localVocab, Transcriptions = localTranscriptions, Preferences = localPrefs
                };
                foreach (var batch in request.Batches())
                {
                    var pushRes = await _client.PushSyncAsync(
                        _accountStore.BaseUrl, token, batch, cancellationToken).ConfigureAwait(false);
                    if (!batch.ConfirmedBy(pushRes))
                        throw new CloudApiException(CloudApiErrorKind.ServerError,
                            "Parte do envio ficou pendente. Sincronize novamente.");

                    var vocabWatermarks = batch.Vocabulary.Select(item => Guid.Parse(item.Id))
                        .ToDictionary(id => id, id => rawVocabWatermarks[id]);
                    var batchHistory = batch.Transcriptions.Select(item => Guid.Parse(item.Id))
                        .ToDictionary(id => id, id => historyWatermarks[id]);
                    if (pushRes.RekeyedVocabularyIds is { Count: > 0 })
                    {
                        foreach (var (oldIdStr, canonicalIdStr) in pushRes.RekeyedVocabularyIds)
                        {
                            if (Guid.TryParse(oldIdStr, out var oldId)
                                && Guid.TryParse(canonicalIdStr, out var canonicalId)
                                && vocabWatermarks.TryGetValue(oldId, out var ts))
                            {
                                vocabWatermarks[canonicalId] = ts;
                            }
                        }

                        var rekeyed = await _vocabularyStore.ApplyRemoteDeltaAsync(
                            Array.Empty<CloudVocabularyDto>(),
                            rekeyedIds: pushRes.RekeyedVocabularyIds,
                            isInitialAccountPull: false,
                            cancellationToken: cancellationToken).ConfigureAwait(false);
                        if (rekeyed)
                        {
                            anyDataChanged = true;
                        }
                    }

                    // Limpa dirty-flag apenas dos itens que não sofreram nova edição durante o push.
                    await _vocabularyStore.MarkSyncedAsync(
                        FilterUnmodifiedSincePush(_vocabularyStore.Entries, _vocabularyStore.Tombstones, vocabWatermarks),
                        cancellationToken).ConfigureAwait(false);
                    await _historyStore.MarkSyncedAsync(
                        FilterUnmodifiedSincePush(_historyStore.Records, _historyStore.Tombstones, batchHistory),
                        cancellationToken).ConfigureAwait(false);

                    if (batch.Preferences is not null && pushPrefsTimestamp is { } pushedPrefTs)
                    {
                        _accountStore.ClearPreferencesDirty(pushedPrefTs);
                    }

                    if (!string.IsNullOrWhiteSpace(pushRes.ServerTime))
                    {
                        latestServerTime = pushRes.ServerTime;
                    }
                }
            }

            // Conserva o arquivo de recuperação até que todos os lotes tenham sido confirmados.
            File.Delete(PendingPath(activeUser.Id));
            _accountStore.LastSyncedUserId = activeUser.Id;
            if (!string.IsNullOrWhiteSpace(latestPullCursor))
            {
                _accountStore.LastSyncCursor = latestPullCursor;
            }
            if (!string.IsNullOrWhiteSpace(latestServerTime))
            {
                _accountStore.LastSyncAt = latestServerTime;
            }

            _consecutiveFailures = 0;
            _errorMessage = null;

            if (anyDataChanged)
            {
                DataChanged?.Invoke();
            }

            return true;
        }
        catch (CloudApiException ex) when (ex.Kind == CloudApiErrorKind.Unauthenticated)
        {
            // CRÍTICO: HTTP 401 NUNCA apaga dados locais nem WAVs! Apenas pede re-login.
            HandleUnauthorizedWithoutWipe(ex.Message);
            return false;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _consecutiveFailures++;
            _errorMessage = ex.Message;
            if (!userInitiated && _consecutiveFailures <= 4 && IsAuthenticated)
            {
                ScheduleRetryWithBackoff(_consecutiveFailures);
            }
            return false;
        }
    }

    private void HandleUnauthorizedWithoutWipe(string message)
    {
        CancelDebounce();
        _pendingResync = false;
        _accountStore.MarkSessionExpired();
        _sessions = Array.Empty<CloudSessionInfo>();
        _errorMessage = string.IsNullOrWhiteSpace(message)
            ? "Sessão expirada. Entre novamente para sincronizar — seus dados e áudios locais foram preservados."
            : $"{message} Seus dados e áudios locais foram preservados.";
        NotifyStateChanged();
    }

    private sealed record PendingChanges(string Owner, IReadOnlyList<CloudVocabularyDto> Vocabulary,
        IReadOnlyList<CloudTranscriptionDto> Transcriptions, HashSet<Guid> AudioIds, CloudPreferencesDto? Preferences);

    private string PendingPath(string owner)
    {
        var bytes = System.Text.Encoding.UTF8.GetBytes(_accountStore.BaseUrl + "\n" + owner);
        var hash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes));
        return Path.Combine(_accountStore.RootDirectory, $"pending-{hash}.json");
    }

    private async Task ResetLocalStoresAsync()
    {
        await _vocabularyStore.ResetForAccountSwitchAsync().ConfigureAwait(false);
        await _historyStore.ResetForAccountSwitchAsync(preserveAudioFiles: true).ConfigureAwait(false);
    }

    private async Task SavePendingAsync(string owner, CancellationToken cancellationToken)
    {
        var path = PendingPath(owner);
        var texts = _historyStore.GetSyncableRecords(includeAll: false);
        var words = _vocabularyStore.GetSyncableItems(includeAll: false);
        var prefs = _accountStore.PreferencesDirty
            ? BuildPreferencesDto(_getSettings(), _accountStore.PreferencesUpdatedAt ?? DateTimeOffset.UtcNow)
            : null;
        if (texts.Count == 0 && words.Count == 0 && prefs is null)
        {
            File.Delete(path);
            return;
        }
        var audio = _historyStore.Records
            .Where(r => r.AudioFileName is not null && _historyStore.DirtyIds.Contains(r.Id))
            .Select(r => r.Id).ToHashSet();
        var pending = new PendingChanges(owner, words, texts, audio, prefs);
        var buffer = JsonSerializer.SerializeToUtf8Bytes(pending);
        Directory.CreateDirectory(_accountStore.RootDirectory);
        var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            await File.WriteAllBytesAsync(temp, buffer, cancellationToken).ConfigureAwait(false);
            File.Move(temp, path, overwrite: true);
        }
        finally { File.Delete(temp); }
    }

    private async Task ApplyAuthenticatedSessionAsync(
        string token, CloudUserProfile newUser, bool isNewRegistration, CancellationToken cancellationToken)
    {
        await _syncLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var path = PendingPath(newUser.Id);
            PendingChanges? pending = null;
            if (File.Exists(path))
            {
                var bytes = await File.ReadAllBytesAsync(path, cancellationToken).ConfigureAwait(false);
                pending = JsonSerializer.Deserialize<PendingChanges>(bytes);
                if (pending is null || pending.Owner != newUser.Id)
                    throw new InvalidDataException("Não foi possível recuperar as alterações desta conta.");
            }
            var previous = _accountStore.CurrentUser?.Id ?? _accountStore.LastSyncedUserId;
            if (!string.IsNullOrWhiteSpace(previous) && previous != newUser.Id)
            {
                await SavePendingAsync(previous, cancellationToken).ConfigureAwait(false);
                await ResetLocalStoresAsync().ConfigureAwait(false);
                _accountStore.ClearSession();
            }
            _accountStore.SaveAuthSession(token, newUser);
            if (pending is not null)
            {
                await _vocabularyStore.RestorePendingAsync(pending.Vocabulary, cancellationToken).ConfigureAwait(false);
                await _historyStore.RestorePendingAsync(pending.Transcriptions, pending.AudioIds, cancellationToken)
                    .ConfigureAwait(false);
                if (pending.Preferences is { } prefs)
                {
                    await _applyRemoteSettings(MergeRemotePreferences(_getSettings(), prefs.Values)).ConfigureAwait(false);
                    _accountStore.MarkPreferencesDirty(CloudTimestamp.ParseOrNull(prefs.UpdatedAt));
                }
                DataChanged?.Invoke();
            }
            if (isNewRegistration) _accountStore.MarkPreferencesDirty();
            _errorMessage = null;
        }
        finally { _syncLock.Release(); }
        NotifyStateChanged();
    }

    private void ScheduleRetryWithBackoff(int attempt)
    {
        var delaySeconds = Math.Min(120, (int)Math.Pow(2, attempt) * 5);
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(delaySeconds)).ConfigureAwait(false);
                if (!_disposed && IsAuthenticated && !_isSyncing)
                {
                    await SyncNowAsync(userInitiated: false).ConfigureAwait(false);
                }
            }
            catch
            {
                // Ignora cancelamentos em background.
            }
        });
    }

    private void CreatePreCloudBackupsIfNeeded()
    {
        var dir = _accountStore.RootDirectory;
        foreach (var fileName in new[] { "vocabulary.json", "history.json" })
        {
            var source = Path.Combine(dir, fileName);
            var backup = Path.Combine(dir, fileName + ".pre-cloud-sync.bak");
            try
            {
                if (File.Exists(source) && !File.Exists(backup))
                {
                    File.Copy(source, backup, overwrite: false);
                }
            }
            catch
            {
                // Backup preventivo nunca bloqueia sincronização.
            }
        }
    }

    public static CloudPreferencesDto BuildPreferencesDto(AppSettings settings, DateTimeOffset updatedAt)
    {
        var values = new Dictionary<string, JsonElement>
        {
            // Alinhado ao macOS (zspeak/Views/Settings/GeneralPage.swift): "instant" / "clipboard"
            ["pasteMode"] = JsonSerializer.SerializeToElement(settings.AutoPaste ? "instant" : "clipboard"),
            ["playRecordingSounds"] = JsonSerializer.SerializeToElement(settings.SoundFeedback),
            ["showOverlayLatency"] = JsonSerializer.SerializeToElement(settings.ShowLatency),
            ["historyRetentionLimit"] = JsonSerializer.SerializeToElement(settings.HistoryRetentionLimit)
        };

        return new CloudPreferencesDto
        {
            Values = values,
            UpdatedAt = CloudTimestamp.Format(updatedAt)
        };
    }

    public static AppSettings MergeRemotePreferences(
        AppSettings current,
        IReadOnlyDictionary<string, JsonElement> values)
    {
        var updated = current;

        if (values.TryGetValue("pasteMode", out var pasteMode) && pasteMode.ValueKind == JsonValueKind.String)
        {
            var raw = pasteMode.GetString()?.Trim();
            if (string.Equals(raw, "instant", StringComparison.OrdinalIgnoreCase)
                || string.Equals(raw, "paste", StringComparison.OrdinalIgnoreCase))
            {
                updated = updated with { AutoPaste = true };
            }
            else if (string.Equals(raw, "clipboard", StringComparison.OrdinalIgnoreCase)
                || string.Equals(raw, "copy", StringComparison.OrdinalIgnoreCase))
            {
                updated = updated with { AutoPaste = false };
            }
        }

        if (values.TryGetValue("playRecordingSounds", out var sounds)
            && sounds.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            updated = updated with { SoundFeedback = sounds.GetBoolean() };
        }

        if (values.TryGetValue("showOverlayLatency", out var latency)
            && latency.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            updated = updated with { ShowLatency = latency.GetBoolean() };
        }

        if (values.TryGetValue("historyRetentionLimit", out var retention)
            && retention.ValueKind == JsonValueKind.Number
            && retention.TryGetInt32(out var limit)
            && limit >= 0)
        {
            updated = updated with { HistoryRetentionLimit = limit };
        }

        return updated;
    }

    private static IEnumerable<Guid> FilterUnmodifiedSincePush(
        IReadOnlyList<VocabularyEntry> active,
        IReadOnlyList<VocabularyEntry> tombstones,
        IReadOnlyDictionary<Guid, DateTimeOffset> pushedWatermarks)
    {
        var currentById = new Dictionary<Guid, DateTimeOffset>(active.Count + tombstones.Count);
        foreach (var e in active) currentById[e.Id] = e.UpdatedAt;
        foreach (var t in tombstones) currentById[t.Id] = t.UpdatedAt;

        foreach (var (id, pushedAt) in pushedWatermarks)
        {
            if (!currentById.TryGetValue(id, out var currentUpdatedAt) || currentUpdatedAt <= pushedAt)
            {
                yield return id;
            }
        }
    }

    private static IEnumerable<Guid> FilterUnmodifiedSincePush(
        IReadOnlyList<TranscriptionRecord> active,
        IReadOnlyList<TranscriptionRecord> tombstones,
        IReadOnlyDictionary<Guid, DateTimeOffset> pushedWatermarks)
    {
        var currentById = new Dictionary<Guid, DateTimeOffset>(active.Count + tombstones.Count);
        foreach (var r in active) currentById[r.Id] = r.UpdatedAt;
        foreach (var t in tombstones) currentById[t.Id] = t.UpdatedAt;

        foreach (var (id, pushedAt) in pushedWatermarks)
        {
            if (!currentById.TryGetValue(id, out var currentUpdatedAt) || currentUpdatedAt <= pushedAt)
            {
                yield return id;
            }
        }
    }

    private void CancelDebounce()
    {
        lock (_scheduleLock)
        {
            _debounceCts?.Cancel();
            _debounceCts?.Dispose();
            _debounceCts = null;
        }
    }

    private void NotifyStateChanged() => StateChanged?.Invoke();

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _vocabularyStore.LocalMutation -= ScheduleSync;
        _historyStore.LocalMutation -= ScheduleSync;
        CancelDebounce();
        StopPeriodicSync();
        _syncLock.Dispose();
    }
}
