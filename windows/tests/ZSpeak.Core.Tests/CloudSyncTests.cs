using System.Net;
using System.Text;
using System.Text.Json;
using ZSpeak.Core.Cloud;
using ZSpeak.Core.Models;
using ZSpeak.Core.Persistence;

namespace ZSpeak.Core.Tests;

public sealed class CloudSyncTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "zspeak-cloud-tests-" + Guid.NewGuid());
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true
    };

    [Fact]
    public async Task SyncNow_PaginacaoComCursorOpacoEHasMoreConsomeTodasAsPaginas()
    {
        var (manager, account, vocab, history, _, client) = await CreateHarnessAsync();
        account.SaveAuthSession("tok-123", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        account.LastSyncedUserId = "user-1";
        account.LastSyncCursor = "v1.initial";

        var t1 = Guid.NewGuid();
        var t2 = Guid.NewGuid();
        var v1 = Guid.NewGuid();

        client.PullHandler = (cursor, limit) => cursor switch
        {
            "v1.initial" => Task.FromResult(new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T01:00:00.000Z",
                NextCursor = "v1.page2",
                HasMore = true,
                Transcriptions =
                [
                    new CloudTranscriptionDto { Id = t1.ToString("D"), Text = "pagina 1", RecordedAt = "2026-12-09T00:50:00.000Z", UpdatedAt = "2026-12-09T00:50:00.000Z" }
                ]
            }),
            "v1.page2" => Task.FromResult(new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T01:00:01.000Z",
                NextCursor = "v1.page3",
                HasMore = true,
                Vocabulary =
                [
                    new CloudVocabularyDto { Id = v1.ToString("D"), Term = "Raylib", Aliases = ["rai lib"], Context = "dev", IsEnabled = true, UpdatedAt = "2026-12-09T00:51:00.000Z" }
                ]
            }),
            "v1.page3" => Task.FromResult(new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T01:00:02.000Z",
                NextCursor = "v1.final",
                HasMore = false,
                Transcriptions =
                [
                    new CloudTranscriptionDto { Id = t2.ToString("D"), Text = "pagina 3", RecordedAt = "2026-12-09T00:52:00.000Z", UpdatedAt = "2026-12-09T00:52:00.000Z" }
                ]
            }),
            _ => throw new InvalidOperationException($"Cursor inesperado: {cursor}")
        };

        var ok = await manager.SyncNowAsync(userInitiated: true);

        Assert.True(ok);
        Assert.Equal(["v1.initial", "v1.page2", "v1.page3"], client.PulledCursors);
        Assert.Equal("v1.final", account.LastSyncCursor);
        Assert.Contains(history.Records, r => r.Id == t1 && r.Text == "pagina 1");
        Assert.Contains(history.Records, r => r.Id == t2 && r.Text == "pagina 3");
        Assert.Contains(vocab.Entries, v => v.Id == v1 && v.Term == "Raylib");
    }

    [Fact]
    public async Task SyncNow_DirtyFlagEnviaRegistroOfflineComClockAtrasadoENaoForcaPreferencias()
    {
        var (manager, account, _, history, _, client) = await CreateHarnessAsync();
        account.SaveAuthSession("tok-123", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        account.LastSyncedUserId = "user-1";
        account.LastSyncCursor = "v1.cursor1";
        account.LastSyncAt = "2026-12-09T12:00:00.000Z";

        // Ditado offline gravado com relógio atrasado (1 hora antes do último sync!)
        var offlineRecord = await history.AddRecordAsync(
            text: "ditado offline com clock skew",
            audioSeconds: 2.0,
            inferenceSeconds: 0.2,
            samples: null,
            saveAudio: false,
            createdAt: DateTimeOffset.Parse("2026-12-09T11:00:00.000Z"));

        Assert.Contains(offlineRecord.Id, history.DirtyIds);

        var ok = await manager.SyncNowAsync(userInitiated: true);

        Assert.True(ok);
        var push = Assert.Single(client.PushedPayloads);
        Assert.Contains(push.Transcriptions, t => t.Id == offlineRecord.Id.ToString("D"));
        Assert.Null(push.Preferences); // Preferências não foram tocadas, não faz push no boot
        Assert.DoesNotContain(offlineRecord.Id, history.DirtyIds);

        // Agora altera preferência -> deve ser enviada uma única vez
        manager.MarkPreferencesDirty();
        var ok2 = await manager.SyncNowAsync(userInitiated: true);
        Assert.True(ok2);
        Assert.Equal(2, client.PushedPayloads.Count);
        Assert.NotNull(client.PushedPayloads[1].Preferences);
        Assert.False(account.PreferencesDirty);
    }

    [Fact]
    public async Task SyncNow_PendingResyncDisparaNovoCicloQuandoMutacaoOcorreDuranteSync()
    {
        var (manager, account, _, history, _, client) = await CreateHarnessAsync();
        account.SaveAuthSession("tok-123", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        account.LastSyncedUserId = "user-1";
        account.LastSyncCursor = "v1.c1";

        var firstPullStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirstPull = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var pullCount = 0;

        client.PullHandler = async (cursor, limit) =>
        {
            var current = Interlocked.Increment(ref pullCount);
            if (current == 1)
            {
                firstPullStarted.TrySetResult();
                await releaseFirstPull.Task;
            }

            return new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = $"2026-12-09T01:00:0{current}.000Z",
                NextCursor = $"v1.c{current + 1}",
                HasMore = false
            };
        };

        var syncTask = manager.SyncNowAsync(userInitiated: true);
        await firstPullStarted.Task;

        // Mutação local ocorre no meio do sync em andamento -> deve marcar pendingResync
        var concurrentRecord = await history.AddRecordAsync(
            text: "mutacao durante sync",
            audioSeconds: 1.0,
            inferenceSeconds: 0.1,
            saveAudio: false);
        Assert.True(manager.HasPendingResync);

        releaseFirstPull.TrySetResult();
        var ok = await syncTask;

        Assert.True(ok);
        Assert.Equal(2, pullCount);
        Assert.Contains(client.PushedPayloads, p => p.Transcriptions.Any(t => t.Id == concurrentRecord.Id.ToString("D")));
        Assert.DoesNotContain(concurrentRecord.Id, history.DirtyIds);
    }

    [Fact]
    public async Task SyncNow_Http401PreservaDadosEWavsLocaisEPedeReLogin()
    {
        var (manager, account, vocab, history, _, client) = await CreateHarnessAsync();
        account.SaveAuthSession("tok-expirado", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        account.LastSyncedUserId = "user-1";
        account.LastSyncCursor = "v1.c1";

        var localRecord = await history.AddRecordAsync(
            text: "ditado offline precioso",
            audioSeconds: 1.0,
            inferenceSeconds: 0.1,
            samples: new float[320],
            saveAudio: true);
        var wavPath = history.GetAudioPath(localRecord)!;
        await vocab.AddOrMergeEntryAsync("MeuTermoOffline", ["meu termo"]);

        client.PullHandler = (_, _) => throw new CloudApiException(
            CloudApiErrorKind.Unauthenticated,
            "Sessão expirada",
            statusCode: 401);

        var ok = await manager.SyncNowAsync(userInitiated: true);

        Assert.False(ok);
        Assert.True(manager.SessionExpired);
        Assert.False(manager.IsAuthenticated);
        Assert.Null(account.Token);

        // CRÍTICO: nenhum dado local, dirty-flag ou WAV pode ser apagado em 401!
        Assert.Contains(history.Records, r => r.Id == localRecord.Id);
        Assert.Contains(localRecord.Id, history.DirtyIds);
        Assert.Contains(vocab.Entries, e => e.Term == "MeuTermoOffline");
        Assert.True(File.Exists(wavPath));

        // Após re-login na mesma conta, o ditado preservado é sincronizado com sucesso
        client.PullHandler = null;
        client.LoginResponse = new CloudAuthResponse
        {
            Ok = true,
            Token = "tok-novo",
            ExpiresAt = "2027-01-01T00:00:00.000Z",
            User = new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" }
        };

        await manager.LoginAsync("dev@zspeak.local", "SenhaSegura123");

        Assert.True(manager.IsAuthenticated);
        Assert.False(manager.SessionExpired);
        Assert.Contains(client.PushedPayloads, p => p.Transcriptions.Any(t => t.Id == localRecord.Id.ToString("D")));
        Assert.True(File.Exists(wavPath));
    }

    [Fact]
    public async Task Logout_IsolaTextosMasPreservaArquivosWavLocais()
    {
        var (manager, account, vocab, history, _, _) = await CreateHarnessAsync();
        account.SaveAuthSession("tok-123", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        var record = await history.AddRecordAsync(
            text: "registro sincronizado",
            audioSeconds: 1.0,
            inferenceSeconds: 0.1,
            samples: new float[320],
            saveAudio: true);
        var wavPath = history.GetAudioPath(record)!;

        await manager.LogoutAsync();

        Assert.False(manager.IsAuthenticated);
        Assert.Empty(history.Records);
        Assert.Empty(vocab.Entries);
        Assert.True(File.Exists(wavPath));
    }

    [Fact]
    public async Task ChangePassword_Http400NaoEncerraSessaoNemApagaDadosLocais()
    {
        var capturedRequests = new List<(HttpMethod Method, string PathAndQuery, string? Body)>();
        var handler = new StubHttpMessageHandler((req, body) =>
        {
            capturedRequests.Add((req.Method, req.RequestUri!.PathAndQuery, body));
            if (req.RequestUri.AbsolutePath == "/api/auth/change-password")
            {
                return JsonResponse(HttpStatusCode.BadRequest, new
                {
                    error = "Senha atual incorreta",
                    message = "Senha atual incorreta",
                    code = "INVALID_CURRENT_PASSWORD"
                });
            }

            return JsonResponse(HttpStatusCode.OK, new { ok = true });
        });

        using var http = new HttpClient(handler);
        using var realClient = new CloudSyncClient(http, deviceName: "WinTest", appVersion: "1.0.103");
        var account = new CloudAccountStore(_directory, new InMemoryCloudTokenStorage("tok-valido"));
        account.BaseUrl = "https://cloud.zspeak.test";
        account.CurrentUser = new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" };

        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: false);
        var history = new HistoryStore(_directory);
        await history.LoadAsync();
        await history.AddRecordAsync("manter intacto", 1.0, 0.1, saveAudio: false);

        using var manager = new CloudSyncManager(
            account,
            realClient,
            vocab,
            history,
            () => new AppSettings(),
            _ => Task.CompletedTask);

        var ex = await Assert.ThrowsAsync<CloudApiException>(() =>
            manager.ChangePasswordAsync("errada", "NovaSenha123", revokeOtherSessions: false));

        Assert.Equal(CloudApiErrorKind.InvalidCurrentPassword, ex.Kind);
        Assert.Equal(400, ex.StatusCode);
        Assert.Equal("INVALID_CURRENT_PASSWORD", ex.ErrorCode);
        Assert.True(manager.IsAuthenticated);
        Assert.False(manager.SessionExpired);
        Assert.Equal("tok-valido", account.Token);
        Assert.Single(history.Records);
    }

    [Fact]
    public async Task Register_EnviaInviteCodeETrataCadastroFechado403()
    {
        string? capturedRegisterBody = null;
        var mode = "closed";
        var handler = new StubHttpMessageHandler((req, body) =>
        {
            if (req.RequestUri!.AbsolutePath == "/api/auth/register")
            {
                capturedRegisterBody = body;
                if (mode == "closed")
                {
                    return JsonResponse(HttpStatusCode.Forbidden, new
                    {
                        error = "Cadastro fechado",
                        code = "REGISTRATION_CLOSED"
                    });
                }

                if (mode == "invalid_invite")
                {
                    return JsonResponse(HttpStatusCode.Forbidden, new
                    {
                        error = "Convite inválido",
                        code = "INVALID_INVITE_CODE"
                    });
                }

                return JsonResponse(HttpStatusCode.Created, new
                {
                    ok = true,
                    token = "tok-created",
                    expiresAt = "2027-01-01T00:00:00.000Z",
                    user = new { id = "u-new", email = "novo@zspeak.local", name = "Novo", entitlements = new[] { "zspeak-desktop" }, createdAt = "2026-12-09T00:00:00Z" }
                });
            }

            return JsonResponse(HttpStatusCode.OK, new { ok = true });
        });

        using var http = new HttpClient(handler);
        using var client = new CloudSyncClient(http, deviceName: "WinPC", appVersion: "1.0.103");

        var closedEx = await Assert.ThrowsAsync<CloudApiException>(() =>
            client.RegisterAsync("https://cloud.zspeak.test", "Novo", "novo@zspeak.local", "Senha1234", inviteCode: null));
        Assert.Equal(CloudApiErrorKind.RegistrationClosed, closedEx.Kind);

        mode = "invalid_invite";
        var invalidInviteEx = await Assert.ThrowsAsync<CloudApiException>(() =>
            client.RegisterAsync("https://cloud.zspeak.test", "Novo", "novo@zspeak.local", "Senha1234", inviteCode: "ERRADO"));
        Assert.Equal(CloudApiErrorKind.InvalidInviteCode, invalidInviteEx.Kind);

        mode = "ok";
        var auth = await client.RegisterAsync("https://cloud.zspeak.test", "Novo", "novo@zspeak.local", "Senha1234", inviteCode: "VIP-2026");
        Assert.Equal("tok-created", auth.Token);
        Assert.NotNull(capturedRegisterBody);
        using var doc = JsonDocument.Parse(capturedRegisterBody!);
        Assert.Equal("VIP-2026", doc.RootElement.GetProperty("inviteCode").GetString());
        Assert.Equal("windows", doc.RootElement.GetProperty("devicePlatform").GetString());
        Assert.Equal("1.0.103", doc.RootElement.GetProperty("appVersion").GetString());
    }

    [Fact]
    public async Task InitialPull_MesclaAliasesLocaisEmTermoExistenteEAplicaRekey()
    {
        var (manager, account, vocab, _, _, client) = await CreateHarnessAsync();
        var localEntry = await vocab.AddOrMergeEntryAsync("Claude Code", ["meu alias local"]);
        var remoteCanonicalId = Guid.NewGuid();

        client.PullHandler = (_, _) => Task.FromResult(new CloudSyncPullResponse
        {
            Ok = true,
            ServerTime = "2026-12-09T01:00:00.000Z",
            NextCursor = "v1.init",
            HasMore = false,
            Vocabulary =
            [
                new CloudVocabularyDto
                {
                    Id = remoteCanonicalId.ToString("D"),
                    Term = "Claude Code",
                    Aliases = ["cloud code"],
                    Context = "global",
                    IsEnabled = true,
                    UpdatedAt = "2026-12-09T00:55:00.000Z"
                }
            ]
        });

        account.SaveAuthSession("tok-1", new CloudUserProfile { Id = "user-1", Email = "dev@zspeak.local", Name = "Dev" });
        var ok = await manager.SyncNowAsync(userInitiated: true);

        Assert.True(ok);
        var entry = Assert.Single(vocab.Entries, e => e.Term == "Claude Code");
        Assert.Equal(remoteCanonicalId, entry.Id);
        Assert.Contains("cloud code", entry.Aliases);
        Assert.Contains("meu alias local", entry.Aliases);
        // O alias local mesclado também deve ter sido enviado de volta no push
        Assert.Contains(client.PushedPayloads, p =>
            p.Vocabulary.Any(v => v.Id == remoteCanonicalId.ToString("D") && v.Aliases.Contains("meu alias local")));
        Assert.DoesNotContain(remoteCanonicalId, vocab.DirtyIds);
        Assert.DoesNotContain(localEntry!.Id, vocab.DirtyIds);
    }

    [Fact]
    public async Task CloudSyncClient_EnviaQueryCursorELimit200EAplicaRekeyViaHttpReal()
    {
        var capturedUris = new List<string>();
        var capturedAuth = new List<string?>();
        var canonicalId = Guid.NewGuid();
        var localVocabId = Guid.Empty;

        var handler = new StubHttpMessageHandler((req, _) =>
        {
            capturedUris.Add(req.RequestUri!.PathAndQuery);
            capturedAuth.Add(req.Headers.Authorization?.ToString());

            if (req.RequestUri.AbsolutePath == "/api/sync")
            {
                if (!req.RequestUri.Query.Contains("cursor=", StringComparison.Ordinal))
                {
                    return JsonResponse(HttpStatusCode.OK, new
                    {
                        ok = true,
                        serverTime = "2026-12-09T01:00:00.000Z",
                        nextCursor = "v1.abc123",
                        hasMore = true,
                        vocabulary = Array.Empty<object>(),
                        transcriptions = Array.Empty<object>(),
                        correctionPrompts = Array.Empty<object>()
                    });
                }

                return JsonResponse(HttpStatusCode.OK, new
                {
                    ok = true,
                    serverTime = "2026-12-09T01:00:01.000Z",
                    nextCursor = "v1.def456",
                    hasMore = false,
                    vocabulary = Array.Empty<object>(),
                    transcriptions = Array.Empty<object>(),
                    correctionPrompts = Array.Empty<object>()
                });
            }

            if (req.RequestUri.AbsolutePath == "/api/sync/push")
            {
                return JsonResponse(HttpStatusCode.OK, new
                {
                    ok = true,
                    serverTime = "2026-12-09T01:00:02.000Z",
                    applied = new { vocabulary = 1, transcriptions = 0, correctionPrompts = 0, preferences = false },
                    rekeyedVocabularyIds = new Dictionary<string, string>
                    {
                        [localVocabId.ToString("D").ToLowerInvariant()] = canonicalId.ToString("D").ToLowerInvariant()
                    }
                });
            }

            if (req.RequestUri.AbsolutePath == "/api/auth/change-password")
            {
                return JsonResponse((HttpStatusCode)422, new
                {
                    error = "A senha deve conter letras e números",
                    fields = new Dictionary<string, string> { ["newPassword"] = "A senha deve conter letras e números" }
                });
            }

            return JsonResponse(HttpStatusCode.OK, new { ok = true });
        });

        using var http = new HttpClient(handler);
        using var realClient = new CloudSyncClient(http, deviceName: "WinWire", appVersion: "1.0.103");
        var account = new CloudAccountStore(_directory, new InMemoryCloudTokenStorage("tok-wire"));
        account.BaseUrl = "https://cloud.zspeak.test";
        account.CurrentUser = new CloudUserProfile { Id = "u-wire", Email = "w@zspeak.local", Name = "Wire" };

        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: false);
        var added = await vocab.AddOrMergeEntryAsync("MCP", ["m c p"]);
        localVocabId = added!.Id;

        var history = new HistoryStore(_directory);
        await history.LoadAsync();

        using var manager = new CloudSyncManager(
            account,
            realClient,
            vocab,
            history,
            () => new AppSettings(),
            _ => Task.CompletedTask);

        var ok = await manager.SyncNowAsync(userInitiated: true);

        Assert.True(ok);
        Assert.Equal("/api/sync?limit=200", capturedUris[0]);
        Assert.Equal("/api/sync?cursor=v1.abc123&limit=200", capturedUris[1]);
        Assert.Equal("/api/sync/push", capturedUris[2]);
        Assert.All(capturedAuth, auth => Assert.Equal("Bearer tok-wire", auth));
        Assert.Equal("v1.def456", account.LastSyncCursor);

        // Rekey aplicado e dirty-flag do ID canônico limpo
        var rekeyed = Assert.Single(vocab.Entries);
        Assert.Equal(canonicalId, rekeyed.Id);
        Assert.Empty(vocab.DirtyIds);

        // 422 em change-password retorna ValidationError sem derrubar sessão
        var pwEx = await Assert.ThrowsAsync<CloudApiException>(() =>
            manager.ChangePasswordAsync("atual123", "fraca", revokeOtherSessions: false));
        Assert.Equal(CloudApiErrorKind.ValidationError, pwEx.Kind);
        Assert.Equal(422, pwEx.StatusCode);
        Assert.True(manager.IsAuthenticated);
    }

    [Fact]
    public async Task Preferencias_PasteModeUsaContratoMacOsInstantEClipboardComRetrocompatibilidade()
    {
        var now = DateTimeOffset.UtcNow;

        // Emissão alinhada ao macOS: "instant" / "clipboard"
        var instantDto = CloudSyncManager.BuildPreferencesDto(new AppSettings { AutoPaste = true }, now);
        var clipboardDto = CloudSyncManager.BuildPreferencesDto(new AppSettings { AutoPaste = false }, now);
        Assert.Equal("instant", instantDto.Values["pasteMode"].GetString());
        Assert.Equal("clipboard", clipboardDto.Values["pasteMode"].GetString());

        // Merge aceita "clipboard"/"instant" (macOS) e também "copy"/"paste" (legado)
        var fromMacClipboard = CloudSyncManager.MergeRemotePreferences(
            new AppSettings { AutoPaste = true },
            new Dictionary<string, JsonElement> { ["pasteMode"] = JsonSerializer.SerializeToElement("clipboard") });
        Assert.False(fromMacClipboard.AutoPaste);

        var fromMacInstant = CloudSyncManager.MergeRemotePreferences(
            new AppSettings { AutoPaste = false },
            new Dictionary<string, JsonElement> { ["pasteMode"] = JsonSerializer.SerializeToElement("instant") });
        Assert.True(fromMacInstant.AutoPaste);

        var fromLegacyCopy = CloudSyncManager.MergeRemotePreferences(
            new AppSettings { AutoPaste = true },
            new Dictionary<string, JsonElement> { ["pasteMode"] = JsonSerializer.SerializeToElement("copy") });
        Assert.False(fromLegacyCopy.AutoPaste);

        var fromLegacyPaste = CloudSyncManager.MergeRemotePreferences(
            new AppSettings { AutoPaste = false },
            new Dictionary<string, JsonElement> { ["pasteMode"] = JsonSerializer.SerializeToElement("paste") });
        Assert.True(fromLegacyPaste.AutoPaste);

        // Fluxo completo pull remoto "clipboard" -> atualiza AutoPaste para false no Windows
        var account = new CloudAccountStore(_directory, new InMemoryCloudTokenStorage("tok-pref"));
        account.CurrentUser = new CloudUserProfile { Id = "u-pref", Email = "p@zspeak.local", Name = "Pref" };
        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: false);
        var history = new HistoryStore(_directory);
        await history.LoadAsync();
        var currentSettings = new AppSettings { AutoPaste = true };
        var client = new FakeCloudSyncClient
        {
            PullHandler = (_, _) => Task.FromResult(new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T02:00:00.000Z",
                NextCursor = "v1.pref",
                HasMore = false,
                Preferences = new CloudPreferencesDto
                {
                    Values = new Dictionary<string, JsonElement>
                    {
                        ["pasteMode"] = JsonSerializer.SerializeToElement("clipboard"),
                        ["playRecordingSounds"] = JsonSerializer.SerializeToElement(true)
                    },
                    UpdatedAt = "2026-12-09T01:59:00.000Z"
                }
            })
        };

        using var manager = new CloudSyncManager(
            account,
            client,
            vocab,
            history,
            () => currentSettings,
            updated =>
            {
                currentSettings = updated;
                return Task.CompletedTask;
            });

        Assert.True(await manager.SyncNowAsync(userInitiated: true));
        Assert.False(currentSettings.AutoPaste);
        Assert.True(currentSettings.SoundFeedback);
    }

    private async Task<(CloudSyncManager Manager, CloudAccountStore Account, VocabularyStore Vocab, HistoryStore History, AppSettings Settings, FakeCloudSyncClient Client)> CreateHarnessAsync()
    {
        var account = new CloudAccountStore(_directory, new InMemoryCloudTokenStorage());
        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: false);
        var history = new HistoryStore(_directory);
        await history.LoadAsync();
        var settings = new AppSettings();
        var client = new FakeCloudSyncClient();
        var manager = new CloudSyncManager(
            account,
            client,
            vocab,
            history,
            () => settings,
            updated =>
            {
                settings = updated;
                return Task.CompletedTask;
            },
            debounceDelay: TimeSpan.FromMilliseconds(20));

        return (manager, account, vocab, history, settings, client);
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, object payload) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload, JsonOptions), Encoding.UTF8, "application/json")
        };

    public void Dispose()
    {
        if (Directory.Exists(_directory)) Directory.Delete(_directory, recursive: true);
    }

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, string?, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content is null
                ? null
                : await request.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
            return responder(request, body);
        }
    }

    private sealed class FakeCloudSyncClient : ICloudSyncClient
    {
        public List<string?> PulledCursors { get; } = new();
        public List<CloudSyncPushRequest> PushedPayloads { get; } = new();
        public Func<string?, int, Task<CloudSyncPullResponse>>? PullHandler { get; set; }
        public CloudAuthResponse? LoginResponse { get; set; }

        public Task<CloudAuthConfigResponse> GetAuthConfigAsync(string baseUrl, CancellationToken cancellationToken = default) =>
            Task.FromResult(new CloudAuthConfigResponse { Ok = true, RegistrationMode = "invite_only" });

        public Task<CloudAuthResponse> RegisterAsync(string baseUrl, string name, string email, string password, string? inviteCode = null, CancellationToken cancellationToken = default) =>
            Task.FromResult(LoginResponse ?? new CloudAuthResponse { Ok = true, Token = "tok", User = new CloudUserProfile { Id = "u1", Email = email, Name = name } });

        public Task<CloudAuthResponse> LoginAsync(string baseUrl, string email, string password, CancellationToken cancellationToken = default) =>
            Task.FromResult(LoginResponse ?? new CloudAuthResponse { Ok = true, Token = "tok", User = new CloudUserProfile { Id = "u1", Email = email, Name = "Dev" } });

        public Task LogoutAsync(string baseUrl, string token, CancellationToken cancellationToken = default) => Task.CompletedTask;

        public Task<CloudMeResponse> MeAsync(string baseUrl, string token, CancellationToken cancellationToken = default) =>
            Task.FromResult(new CloudMeResponse { Ok = true, User = new CloudUserProfile { Id = "u1", Email = "dev@zspeak.local", Name = "Dev" } });

        public Task ChangePasswordAsync(string baseUrl, string token, string currentPassword, string newPassword, bool revokeOtherSessions, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task<IReadOnlyList<CloudSessionInfo>> ListSessionsAsync(string baseUrl, string token, CancellationToken cancellationToken = default) =>
            Task.FromResult<IReadOnlyList<CloudSessionInfo>>(Array.Empty<CloudSessionInfo>());

        public Task RevokeSessionAsync(string baseUrl, string token, string sessionId, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task<CloudSyncPullResponse> PullSyncAsync(string baseUrl, string token, string? cursor = null, int limit = 200, CancellationToken cancellationToken = default)
        {
            PulledCursors.Add(cursor);
            if (PullHandler is not null)
            {
                return PullHandler(cursor, limit);
            }

            return Task.FromResult(new CloudSyncPullResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T01:00:00.000Z",
                NextCursor = "v1.default",
                HasMore = false
            });
        }

        public Task<CloudSyncPushResponse> PushSyncAsync(string baseUrl, string token, CloudSyncPushRequest payload, CancellationToken cancellationToken = default)
        {
            PushedPayloads.Add(payload);
            return Task.FromResult(new CloudSyncPushResponse
            {
                Ok = true,
                ServerTime = "2026-12-09T01:00:05.000Z",
                Applied = new CloudSyncPushApplied
                {
                    Vocabulary = payload.Vocabulary.Count,
                    Transcriptions = payload.Transcriptions.Count,
                    Preferences = payload.Preferences is not null
                }
            });
        }
    }
}
