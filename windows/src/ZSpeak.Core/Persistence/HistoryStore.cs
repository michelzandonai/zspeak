using System.Text.Json;
using ZSpeak.Core.Asr;
using ZSpeak.Core.Audio;
using ZSpeak.Core.Cloud;
using ZSpeak.Core.Models;
using ZSpeak.Core.Text;

namespace ZSpeak.Core.Persistence;

/// <summary>
/// Armazenamento de histórico com retenção desacoplada (1.000 textos e 100 WAVs por padrão),
/// gravação opcional de áudio, re-transcrição local, ação "Corrigir no Vocabulário",
/// preservação garantida de WAVs em logout/401 e dirty-flag para Cloud Sync.
/// </summary>
public sealed class HistoryStore
{
    public const int CurrentSchemaVersion = 2;
    public const int DefaultMaxTextRecords = 1000;
    public const int DefaultMaxAudioFiles = 100;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private sealed class HistoryEnvelope
    {
        public int SchemaVersion { get; set; } = CurrentSchemaVersion;
        public List<TranscriptionRecord> Records { get; set; } = new();
        public List<TranscriptionRecord> Tombstones { get; set; } = new();
        public List<Guid> DirtyIds { get; set; } = new();
    }

    private readonly string _root;
    private readonly string _historyPath;
    private readonly string _audioDirectory;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly List<TranscriptionRecord> _records = new();
    private readonly List<TranscriptionRecord> _tombstones = new();
    private readonly HashSet<Guid> _dirtyIds = new();
    private volatile TranscriptionRecord[] _recordsSnapshot = Array.Empty<TranscriptionRecord>();
    private volatile TranscriptionRecord[] _tombstonesSnapshot = Array.Empty<TranscriptionRecord>();
    private volatile HashSet<Guid> _dirtyIdsSnapshot = new();

    public event Action? LocalMutation;
    internal Func<bool>? HasCloudOwner { get; set; }

    public int MaxTextRecords { get; set; } = DefaultMaxTextRecords;
    public int MaxAudioFiles { get; set; } = DefaultMaxAudioFiles;

    public HistoryStore(string? root = null, int maxTextRecords = DefaultMaxTextRecords, int maxAudioFiles = DefaultMaxAudioFiles)
    {
        _root = root ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "zspeak");
        _historyPath = Path.Combine(_root, "history.json");
        _audioDirectory = Path.Combine(_root, "audio");
        MaxTextRecords = maxTextRecords;
        MaxAudioFiles = maxAudioFiles;
    }

    public string AudioDirectory => _audioDirectory;

    // Snapshots imutáveis publicados atomicamente sob _gate: enumeração thread-safe
    // entre UI WPF e workers de Cloud Sync em background.
    public IReadOnlyList<TranscriptionRecord> Records => _recordsSnapshot;
    public IReadOnlyList<TranscriptionRecord> Tombstones => _tombstonesSnapshot;
    public IReadOnlySet<Guid> DirtyIds => _dirtyIdsSnapshot;

    public async Task LoadAsync(CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            Directory.CreateDirectory(_audioDirectory);
            _records.Clear();
            _tombstones.Clear();
            _dirtyIds.Clear();

            var needsSave = false;
            if (File.Exists(_historyPath))
            {
                try
                {
                    var rawJson = await File.ReadAllTextAsync(_historyPath, cancellationToken).ConfigureAwait(false);
                    using var doc = JsonDocument.Parse(rawJson);
                    if (doc.RootElement.ValueKind == JsonValueKind.Array)
                    {
                        var legacy = JsonSerializer.Deserialize<List<TranscriptionRecord>>(rawJson, JsonOptions) ?? new();
                        _records.AddRange(legacy.Where(r => r.DeletedAt is null));
                        needsSave = true;
                    }
                    else if (doc.RootElement.ValueKind == JsonValueKind.Object)
                    {
                        var envelope = JsonSerializer.Deserialize<HistoryEnvelope>(rawJson, JsonOptions);
                        if (envelope is not null)
                        {
                            _records.AddRange(envelope.Records.Where(r => r.DeletedAt is null));
                            _tombstones.AddRange(envelope.Tombstones);
                            foreach (var id in envelope.DirtyIds)
                            {
                                _dirtyIds.Add(id);
                            }
                        }
                    }
                }
                catch (JsonException)
                {
                    var backup = _historyPath + ".corrupt-" + DateTime.UtcNow.ToString("yyyyMMddHHmmss");
                    File.Move(_historyPath, backup, overwrite: true);
                    needsSave = true;
                }
            }

            _records.Sort(static (a, b) => b.CreatedAt.CompareTo(a.CreatedAt));
            if (ApplyRetentionUnlocked(preserveDirty: true))
            {
                needsSave = true;
            }

            if (CompactTombstonesUnlocked(TimeSpan.FromDays(30)))
            {
                needsSave = true;
            }

            PublishSnapshotsUnlocked();

            if (needsSave)
            {
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Adiciona um registro de transcrição e, opcionalmente, salva o WAV 16 kHz associado
    /// respeitando limites desacoplados (1.000 textos / 100 WAVs).
    /// </summary>
    public async Task<TranscriptionRecord> AddRecordAsync(
        string text,
        double audioSeconds,
        double inferenceSeconds,
        float[]? samples = null,
        bool saveAudio = true,
        int sampleRate = 16_000,
        string? targetAppName = null,
        string? modelName = null,
        string? deviceName = null,
        string origin = "local",
        Guid? sourceRecordId = null,
        DateTimeOffset? createdAt = null,
        CancellationToken cancellationToken = default)
    {
        var id = Guid.NewGuid();
        var now = createdAt ?? DateTimeOffset.UtcNow;
        string? audioFileName = null;

        if (saveAudio && samples is { Length: > 0 })
        {
            Directory.CreateDirectory(_audioDirectory);
            audioFileName = $"{id:D}.wav";
            var audioPath = Path.Combine(_audioDirectory, audioFileName);
            PcmWaveFile.Write(audioPath, samples, sampleRate);
        }

        var record = new TranscriptionRecord(id, now, text, audioSeconds, inferenceSeconds)
        {
            AudioFileName = audioFileName,
            ModelName = string.IsNullOrWhiteSpace(modelName) ? "Parakeet TDT 0.6B V3" : modelName,
            TargetAppName = targetAppName,
            Origin = origin,
            DeviceName = string.IsNullOrWhiteSpace(deviceName) ? Environment.MachineName : deviceName,
            DevicePlatform = "windows",
            SourceRecordId = sourceRecordId,
            UpdatedAt = now,
            DeletedAt = null
        };

        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            _records.Insert(0, record);
            _records.Sort(static (a, b) => b.CreatedAt.CompareTo(a.CreatedAt));
            _dirtyIds.Add(record.Id);
            ApplyRetentionUnlocked(preserveDirty: HasCloudOwner?.Invoke() == true);
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }

        LocalMutation?.Invoke();
        return record;
    }

    /// <summary>
    /// Retorna o caminho completo do WAV se existir no disco.
    /// </summary>
    public string? GetAudioPath(TranscriptionRecord record)
    {
        if (string.IsNullOrWhiteSpace(record.AudioFileName))
        {
            return null;
        }

        var path = Path.Combine(_audioDirectory, Path.GetFileName(record.AudioFileName));
        return File.Exists(path) ? path : null;
    }

    /// <summary>
    /// Re-transcreve um registro do histórico a partir do WAV salvo aplicando o vocabulário atual.
    /// </summary>
    public async Task<TranscriptionRecord> RetranscribeAsync(
        Guid recordId,
        ITranscriber transcriber,
        VocabularyStore vocabulary,
        IReadOnlySet<VocabularyEntryContext>? activeContexts = null,
        bool capitalizeSentences = true,
        CancellationToken cancellationToken = default)
    {
        TranscriptionRecord existing;
        string audioPath;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            existing = _records.FirstOrDefault(r => r.Id == recordId)
                ?? throw new InvalidOperationException("Registro de histórico não encontrado.");
            audioPath = GetAudioPath(existing)
                ?? throw new FileNotFoundException("Este registro não possui arquivo de áudio salvo para re-transcrição.");
        }
        finally
        {
            _gate.Release();
        }

        var asrResult = await Task.Run(() => transcriber.TranscribeWave(audioPath), cancellationToken).ConfigureAwait(false);
        var contexts = activeContexts ?? new HashSet<VocabularyEntryContext>
        {
            VocabularyEntryContext.Global,
            VocabularyEntryContext.Dev
        };
        var withVocab = vocabulary.ApplyReplacements(asrResult.Text, contexts);
        var finalText = PTBRTextNormalizer.Normalize(
            withVocab,
            capitalizeSentences: capitalizeSentences,
            protectedLowercaseTerms: vocabulary.GetProtectedLowercaseTerms(contexts));

        TranscriptionRecord updated;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var idx = _records.FindIndex(r => r.Id == recordId);
            if (idx < 0)
            {
                throw new InvalidOperationException("Registro removido durante a re-transcrição.");
            }

            updated = _records[idx] with
            {
                Text = finalText,
                AudioSeconds = asrResult.AudioDuration.TotalSeconds > 0 ? asrResult.AudioDuration.TotalSeconds : _records[idx].AudioSeconds,
                InferenceSeconds = asrResult.InferenceDuration.TotalSeconds,
                UpdatedAt = DateTimeOffset.UtcNow
            };
            _records[idx] = updated;
            _dirtyIds.Add(updated.Id);
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }

        LocalMutation?.Invoke();
        return updated;
    }

    /// <summary>
    /// Ação "Corrigir no Vocabulário": cadastra ou faz merge do alias incorreto no termo correto
    /// e reaplica a correção imediatamente ao registro de histórico (quando informado).
    /// </summary>
    public async Task<(VocabularyEntry? Entry, TranscriptionRecord? UpdatedRecord)> CorrectInVocabularyAsync(
        string wrongPhrase,
        string correctTerm,
        VocabularyStore vocabulary,
        VocabularyEntryContext context = VocabularyEntryContext.Global,
        Guid? recordId = null,
        CancellationToken cancellationToken = default)
    {
        var cleanWrong = wrongPhrase?.Trim() ?? string.Empty;
        var cleanCorrect = correctTerm?.Trim() ?? string.Empty;
        if (cleanCorrect.Length == 0)
        {
            return (null, null);
        }

        var aliases = cleanWrong.Length > 0 && !string.Equals(
            VocabularyReplacements.FoldKey(cleanWrong),
            VocabularyReplacements.FoldKey(cleanCorrect),
            StringComparison.Ordinal)
            ? new[] { cleanWrong }
            : Array.Empty<string>();

        var entry = await vocabulary.AddOrMergeEntryAsync(
            cleanCorrect,
            aliases: aliases,
            context: context,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        if (recordId is null)
        {
            return (entry, null);
        }

        TranscriptionRecord? updated = null;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var idx = _records.FindIndex(r => r.Id == recordId.Value);
            if (idx >= 0)
            {
                var current = _records[idx];
                var contexts = new HashSet<VocabularyEntryContext>
                {
                    VocabularyEntryContext.Global,
                    VocabularyEntryContext.Dev
                };
                var correctedText = vocabulary.ApplyReplacements(current.Text, contexts);
                if (!string.Equals(correctedText, current.Text, StringComparison.Ordinal))
                {
                    updated = current with
                    {
                        Text = correctedText,
                        UpdatedAt = DateTimeOffset.UtcNow
                    };
                    _records[idx] = updated;
                    _dirtyIds.Add(updated.Id);
                    await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
                }
                else
                {
                    updated = current;
                }
            }
        }
        finally
        {
            _gate.Release();
        }

        if (updated is not null)
        {
            LocalMutation?.Invoke();
        }

        return (entry, updated);
    }

    public async Task<bool> DeleteRecordAsync(Guid id, CancellationToken cancellationToken = default)
    {
        var removed = false;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var idx = _records.FindIndex(r => r.Id == id);
            if (idx >= 0)
            {
                var now = DateTimeOffset.UtcNow;
                var record = _records[idx];
                _records.RemoveAt(idx);
                _tombstones.RemoveAll(t => t.Id == id);
                _tombstones.Add(record with { AudioFileName = null, UpdatedAt = now, DeletedAt = now });
                _dirtyIds.Add(id);
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
                TryDeleteAudioFile(record.AudioFileName);
                removed = true;
            }
        }
        finally
        {
            _gate.Release();
        }

        if (removed)
        {
            LocalMutation?.Invoke();
        }

        return removed;
    }

    public async Task ClearAsync(bool deleteAudioFiles = true, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var now = DateTimeOffset.UtcNow;
            foreach (var record in _records)
            {
                _tombstones.RemoveAll(t => t.Id == record.Id);
                _tombstones.Add(record with { AudioFileName = null, UpdatedAt = now, DeletedAt = now });
                _dirtyIds.Add(record.Id);
                if (deleteAudioFiles)
                {
                    TryDeleteAudioFile(record.AudioFileName);
                }
            }

            _records.Clear();
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }

        LocalMutation?.Invoke();
    }

    /// <summary>
    /// Aplica os limites atuais de retenção de texto e WAVs de forma desacoplada.
    /// </summary>
    public async Task ApplyRetentionLimitsAsync(CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (ApplyRetentionUnlocked(preserveDirty: HasCloudOwner?.Invoke() == true))
            {
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Isola dados sincronizados ao trocar de conta ou fazer logout explícito.
    /// Por padrão, preserva TODOS os arquivos WAV locais em disco (nunca apaga áudio no logout).
    /// </summary>
    public async Task ResetForAccountSwitchAsync(bool preserveAudioFiles = true, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (!preserveAudioFiles)
            {
                foreach (var record in _records)
                {
                    TryDeleteAudioFile(record.AudioFileName);
                }
            }

            _records.Clear();
            _tombstones.Clear();
            _dirtyIds.Clear();
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }
    }

    public (IReadOnlyList<CloudTranscriptionDto> Items, IReadOnlyDictionary<Guid, DateTimeOffset> Watermarks) GetSyncableSnapshot(bool includeAll)
    {
        _gate.Wait();
        try
        {
            var combined = _records.Concat(_tombstones);
            var filtered = (includeAll
                ? combined
                : combined.Where(r => _dirtyIds.Contains(r.Id))).ToArray();
            var items = filtered.Select(ToDto).ToArray();
            var watermarks = new Dictionary<Guid, DateTimeOffset>(filtered.Length);
            foreach (var record in filtered)
            {
                watermarks[record.Id] = record.UpdatedAt;
            }
            return (items, watermarks);
        }
        finally
        {
            _gate.Release();
        }
    }

    public IReadOnlyList<CloudTranscriptionDto> GetSyncableRecords(bool includeAll) =>
        GetSyncableSnapshot(includeAll).Items;

    public async Task MarkSyncedAsync(IEnumerable<Guid> syncedIds, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var changed = false;
            foreach (var id in syncedIds)
            {
                if (_dirtyIds.Remove(id))
                {
                    changed = true;
                }
            }

            if (changed)
            {
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _gate.Release();
        }
    }

    internal Task RestorePendingAsync(IReadOnlyList<CloudTranscriptionDto> items,
        IReadOnlySet<Guid> audioIds, CancellationToken cancellationToken) =>
        MergeRecordsAsync(items, audioIds, cancellationToken);

    public Task<bool> ApplyRemoteRecordsAsync(
        IReadOnlyList<CloudTranscriptionDto> remoteItems,
        CancellationToken cancellationToken = default) =>
        MergeRecordsAsync(remoteItems, null, cancellationToken);

    private async Task<bool> MergeRecordsAsync(
        IReadOnlyList<CloudTranscriptionDto> remoteItems,
        IReadOnlySet<Guid>? restoredAudioIds,
        CancellationToken cancellationToken)
    {
        if (remoteItems.Count == 0)
        {
            return false;
        }

        var changed = false;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            foreach (var remote in remoteItems)
            {
                if (!Guid.TryParse(remote.Id, out var remoteId))
                {
                    continue;
                }

                if (CloudTimestamp.ParseOrNull(remote.RecordedAt) is not { } recordedAt ||
                    CloudTimestamp.ParseOrNull(remote.UpdatedAt) is not { } updatedAt) continue;
                var deletedAt = CloudTimestamp.ParseOrNull(remote.DeletedAt);
                if (remote.DeletedAt is not null && deletedAt is null) continue;
                if (deletedAt is null && _tombstones.Any(t => t.Id == remoteId && t.UpdatedAt >= updatedAt))
                    continue;
                var sourceRecordId = Guid.TryParse(remote.SourceRecordId, out var src) ? src : (Guid?)null;
                var inferenceSeconds = remote.ProcessingMs is { } ms ? ms / 1000d : 0d;

                if (deletedAt is not null)
                {
                    var existingIdx = _records.FindIndex(r => r.Id == remoteId);
                    if (existingIdx >= 0)
                    {
                        if (updatedAt >= _records[existingIdx].UpdatedAt)
                        {
                            var removed = _records[existingIdx];
                            _records.RemoveAt(existingIdx);
                            _dirtyIds.Remove(remoteId);
                            TryDeleteAudioFile(removed.AudioFileName);
                            changed = true;
                        }
                        else
                        {
                            continue;
                        }
                    }

                    var tomb = new TranscriptionRecord(remoteId, recordedAt, remote.Text ?? string.Empty, remote.DurationSeconds ?? 0d, inferenceSeconds)
                    {
                        ModelName = string.IsNullOrWhiteSpace(remote.ModelName) ? "Parakeet TDT 0.6B V3" : remote.ModelName,
                        TargetAppName = remote.TargetAppName,
                        Origin = string.IsNullOrWhiteSpace(remote.Origin) ? "local" : remote.Origin,
                        DeviceName = remote.DeviceName,
                        DevicePlatform = remote.DevicePlatform,
                        SourceRecordId = sourceRecordId,
                        UpdatedAt = updatedAt,
                        DeletedAt = deletedAt
                    };

                    var tombIdx = _tombstones.FindIndex(t => t.Id == remoteId);
                    if (tombIdx >= 0)
                    {
                        if (updatedAt >= _tombstones[tombIdx].UpdatedAt)
                        {
                            _tombstones[tombIdx] = tomb;
                            changed = true;
                        }
                    }
                    else
                    {
                        _tombstones.Add(tomb);
                        changed = true;
                    }

                    continue;
                }

                var idx = _records.FindIndex(r => r.Id == remoteId);
                if (idx >= 0)
                {
                    var existing = _records[idx];
                    if (updatedAt > existing.UpdatedAt)
                    {
                        _records[idx] = existing with
                        {
                            Text = remote.Text ?? existing.Text,
                            CreatedAt = recordedAt,
                            AudioSeconds = remote.DurationSeconds ?? existing.AudioSeconds,
                            InferenceSeconds = remote.ProcessingMs is { } pMs ? pMs / 1000d : existing.InferenceSeconds,
                            ModelName = string.IsNullOrWhiteSpace(remote.ModelName) ? existing.ModelName : remote.ModelName,
                            TargetAppName = remote.TargetAppName ?? existing.TargetAppName,
                            Origin = string.IsNullOrWhiteSpace(remote.Origin) ? existing.Origin : remote.Origin,
                            DeviceName = remote.DeviceName ?? existing.DeviceName,
                            DevicePlatform = remote.DevicePlatform ?? existing.DevicePlatform,
                            SourceRecordId = sourceRecordId ?? existing.SourceRecordId,
                            UpdatedAt = updatedAt,
                            DeletedAt = null
                        };
                        _dirtyIds.Remove(remoteId);
                        changed = true;
                    }
                }
                else
                {
                    var inserted = new TranscriptionRecord(remoteId, recordedAt, remote.Text ?? string.Empty, remote.DurationSeconds ?? 0d, inferenceSeconds)
                    {
                        AudioFileName = null,
                        ModelName = string.IsNullOrWhiteSpace(remote.ModelName) ? "Parakeet Ultra" : remote.ModelName,
                        TargetAppName = remote.TargetAppName,
                        Origin = string.IsNullOrWhiteSpace(remote.Origin) ? "mobile" : remote.Origin,
                        DeviceName = remote.DeviceName,
                        DevicePlatform = remote.DevicePlatform,
                        SourceRecordId = sourceRecordId,
                        UpdatedAt = updatedAt,
                        DeletedAt = null
                    };
                    _records.Add(inserted);
                    changed = true;
                }

                if (_tombstones.RemoveAll(t => t.Id == remoteId) > 0) _dirtyIds.Remove(remoteId);
            }

            // A restauração e o corte de histórico compartilham a mesma trava. Assim,
            // nem a primeira página remota pode apagar um ditado ainda não confirmado.
            if (restoredAudioIds is not null)
            {
                var restoredIds = new HashSet<Guid>();
                foreach (var item in remoteItems)
                {
                    if (!Guid.TryParse(item.Id, out var id)) throw new InvalidDataException("ID de ditado inválido.");
                    restoredIds.Add(id);
                }
                if (!restoredIds.IsSubsetOf(_records.Select(r => r.Id).Concat(_tombstones.Select(t => t.Id))))
                    throw new InvalidDataException("Não foi possível recuperar todos os ditados pendentes.");
                _dirtyIds.UnionWith(restoredIds);
                for (var index = 0; index < _records.Count; index++)
                {
                    var id = _records[index].Id;
                    if (!restoredIds.Contains(id) || !restoredAudioIds.Contains(id)) continue;
                    var file = $"{id:D}.wav";
                    if (File.Exists(Path.Combine(_audioDirectory, file)))
                        _records[index] = _records[index] with { AudioFileName = file };
                }
                changed = true;
            }

            if (changed)
            {
                _records.Sort(static (a, b) => b.CreatedAt.CompareTo(a.CreatedAt));
                ApplyRetentionUnlocked(preserveDirty: true);
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _gate.Release();
        }

        return changed;
    }

    public async Task<int> CompactTombstonesAsync(TimeSpan maxAge, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var before = _tombstones.Count;
            if (CompactTombstonesUnlocked(maxAge))
            {
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
            return before - _tombstones.Count;
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Aplica retenção desacoplada:
    /// 1) Limite de textos (padrão 1.000): remove registros mais antigos e seus WAVs.
    /// 2) Limite de WAVs (padrão 100): mantém os textos antigos, removendo apenas os WAVs excedentes.
    /// </summary>
    private bool ApplyRetentionUnlocked(bool preserveDirty = false)
    {
        var mutated = false;

        if (MaxTextRecords > 0 && _records.Count > MaxTextRecords)
        {
            var keep = MaxTextRecords;
            for (var i = MaxTextRecords; i < _records.Count; i++)
            {
                var record = _records[i];
                if (preserveDirty && _dirtyIds.Contains(record.Id))
                {
                    _records[keep++] = record;
                    continue;
                }
                TryDeleteAudioFile(record.AudioFileName);
                _dirtyIds.Remove(record.Id);
                mutated = true;
            }
            if (keep < _records.Count) _records.RemoveRange(keep, _records.Count - keep);
        }

        if (MaxAudioFiles > 0)
        {
            var keptAudioCount = 0;
            for (var i = 0; i < _records.Count; i++)
            {
                var record = _records[i];
                if (string.IsNullOrWhiteSpace(record.AudioFileName))
                {
                    continue;
                }

                keptAudioCount++;
                if (keptAudioCount > MaxAudioFiles && !(preserveDirty && _dirtyIds.Contains(record.Id)))
                {
                    TryDeleteAudioFile(record.AudioFileName);
                    _records[i] = record with { AudioFileName = null };
                    mutated = true;
                }
            }
        }

        return mutated;
    }

    private bool CompactTombstonesUnlocked(TimeSpan maxAge)
    {
        var cutoff = DateTimeOffset.UtcNow - maxAge;
        var removed = _tombstones.RemoveAll(t =>
            t.DeletedAt is { } deletedAt
            && deletedAt < cutoff
            && !_dirtyIds.Contains(t.Id));
        return removed > 0;
    }

    private void TryDeleteAudioFile(string? fileName)
    {
        if (string.IsNullOrWhiteSpace(fileName))
        {
            return;
        }

        try
        {
            var path = Path.Combine(_audioDirectory, Path.GetFileName(fileName));
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
            // Remoção de WAV nunca derruba o fluxo de persistência.
        }
    }

    private void PublishSnapshotsUnlocked()
    {
        _recordsSnapshot = _records.ToArray();
        _tombstonesSnapshot = _tombstones.ToArray();
        _dirtyIdsSnapshot = new HashSet<Guid>(_dirtyIds);
    }

    private async Task SaveUnlockedAsync(CancellationToken cancellationToken)
    {
        PublishSnapshotsUnlocked();
        Directory.CreateDirectory(_root);
        var temporary = _historyPath + ".tmp";
        var envelope = new HistoryEnvelope
        {
            SchemaVersion = CurrentSchemaVersion,
            Records = _records,
            Tombstones = _tombstones,
            DirtyIds = _dirtyIds.ToList()
        };

        try
        {
            await using (var stream = new FileStream(
                temporary, FileMode.Create, FileAccess.Write, FileShare.None, 64 * 1024, useAsync: true))
            {
                await JsonSerializer.SerializeAsync(stream, envelope, JsonOptions, cancellationToken).ConfigureAwait(false);
                await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
            }

            File.Move(temporary, _historyPath, overwrite: true);
        }
        finally
        {
            if (File.Exists(temporary))
            {
                File.Delete(temporary);
            }
        }
    }

    private static CloudTranscriptionDto ToDto(TranscriptionRecord record) => new()
    {
        Id = record.Id.ToString("D").ToLowerInvariant(),
        SourceRecordId = record.SourceRecordId?.ToString("D").ToLowerInvariant(),
        Text = record.Text,
        RecordedAt = CloudTimestamp.Format(record.CreatedAt),
        ModelName = string.IsNullOrWhiteSpace(record.ModelName) ? "Parakeet TDT 0.6B V3" : record.ModelName,
        DurationSeconds = record.AudioSeconds,
        ProcessingMs = record.InferenceSeconds > 0 ? (int)Math.Round(record.InferenceSeconds * 1000d) : null,
        TargetAppName = record.TargetAppName,
        Origin = string.IsNullOrWhiteSpace(record.Origin) ? "local" : record.Origin,
        DeviceName = record.DeviceName,
        DevicePlatform = string.IsNullOrWhiteSpace(record.DevicePlatform) ? "windows" : record.DevicePlatform,
        UpdatedAt = CloudTimestamp.Format(record.UpdatedAt),
        DeletedAt = record.DeletedAt is { } deleted ? CloudTimestamp.Format(deleted) : null
    };
}
