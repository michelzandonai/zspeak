using System.Text.Json;
using ZSpeak.Core.Cloud;
using ZSpeak.Core.Models;
using ZSpeak.Core.Text;

namespace ZSpeak.Core.Persistence;

/// <summary>
/// Armazenamento local de vocabulário com seeds limpos (alinhados ao macOS v8),
/// suporte a aliases, contexto (.global / .dev), merge automático de aliases,
/// migração transparente do formato legado (string[]) e rastreamento dirty-flag para Cloud Sync.
/// </summary>
public sealed class VocabularyStore
{
    public const int CurrentSchemaVersion = 2;
    public const int CurrentSeedVersion = 8;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    // Termos tóxicos em .global que causavam falsos positivos em PT-BR no vocabulário legado.
    private static readonly HashSet<string> ToxicGlobalTerms = new(StringComparer.OrdinalIgnoreCase)
    {
        "paste",
        "main",
        "microphone",
        "remote",
        "wespeaker",
        "prompt",
        "prompts",
        "notarizacao",
        "notarização",
        "diarizacao",
        "diarização",
        "latencia",
        "latência",
        "ane",
        "pyannote",
        "vadmanager",
        "menubarextra",
        "nspasteboard",
        "rtfx",
        "wer",
        "cer",
        "head",
        "opus",
        "wav",
        "speaker",
        "speakers"
    };

    // Stopwords comuns de PT-BR que nunca devem colidir com termos globais sem alias explícito.
    private static readonly HashSet<string> PtBrCollisionStopwords = new(StringComparer.OrdinalIgnoreCase)
    {
        "mais",
        "parte",
        "pasta",
        "pronto",
        "remover",
        "microfone",
        "notificacao",
        "inadimplencia"
    };

    private static readonly (string Term, string[] Aliases, VocabularyEntryContext Context, double Weight)[] DefaultSeeds =
    {
        // Produto e termos de IA/dev prioritários (alinhados ao macOS v8)
        ("zspeak", ["Zpeak", "Z Peak", "Ze Speak", "WeSpeaker", "z-speak"], VocabularyEntryContext.Global, 12.0),
        ("Antigravity", ["anti-gravity", "antibrary"], VocabularyEntryContext.Global, 12.0),
        ("Swarm", ["suarme", "warmes"], VocabularyEntryContext.Global, 12.0),
        ("Claude Code", ["Clot Code", "cloud code"], VocabularyEntryContext.Global, 12.0),
        ("MCP", ["m c p"], VocabularyEntryContext.Global, 12.0),
        ("cache", ["cash"], VocabularyEntryContext.Global, 10.0),
        ("Design System", ["design City", "design sistem"], VocabularyEntryContext.Global, 12.0),
        ("Parakeet Ultra", ["parakeet ultra", "parakeet tdt"], VocabularyEntryContext.Global, 12.0),
        ("Nano Banana", ["nono banana", "nano banano"], VocabularyEntryContext.Global, 10.0),
        ("Codex", ["códex"], VocabularyEntryContext.Global, 12.0),
        ("ChatGPT", ["chat gpt", "chat g p t"], VocabularyEntryContext.Global, 12.0),
        ("OpenAI", ["open ai", "open a i"], VocabularyEntryContext.Global, 10.0),
        ("GitHub", ["git hub"], VocabularyEntryContext.Global, 12.0),
        ("PostgreSQL", ["postgre sql"], VocabularyEntryContext.Global, 12.0),
        ("Kubernetes", ["cubernetes"], VocabularyEntryContext.Global, 12.0),
        ("Redis", [], VocabularyEntryContext.Global, 10.0),
        ("TypeScript", ["type script"], VocabularyEntryContext.Global, 12.0),
        ("Docker", [], VocabularyEntryContext.Global, 10.0),
        ("CI/CD", ["ci cd", "c i c d", "ci/cd"], VocabularyEntryContext.Global, 12.0),
        ("API", ["a p i"], VocabularyEntryContext.Global, 12.0),
        ("LLM", ["l l m"], VocabularyEntryContext.Global, 12.0),
        ("macOS", ["mac os"], VocabularyEntryContext.Global, 10.0),
        ("iPhone", [], VocabularyEntryContext.Global, 10.0),
        ("sherpa-onnx", ["sherpa onnx"], VocabularyEntryContext.Global, 10.0),
        ("WASAPI", [], VocabularyEntryContext.Global, 10.0),

        // Comandos e jargões restritos ao contexto .dev
        ("git pull", ["git pool", "gitpool", "get pull", "get pool"], VocabularyEntryContext.Dev, 12.0),
        ("git push", ["get push"], VocabularyEntryContext.Dev, 12.0),
        ("git status", ["get status"], VocabularyEntryContext.Dev, 12.0),
        ("git diff", ["get diff"], VocabularyEntryContext.Dev, 12.0),
        ("git checkout", ["get checkout"], VocabularyEntryContext.Dev, 12.0),
        ("git rebase", ["get rebase"], VocabularyEntryContext.Dev, 12.0),
        ("git merge", ["get merge"], VocabularyEntryContext.Dev, 12.0),
        ("git stash", ["get stash"], VocabularyEntryContext.Dev, 12.0),
        ("git commit", ["get commit"], VocabularyEntryContext.Dev, 12.0),
        ("pull request", ["pulo request", "pool request", "purequest"], VocabularyEntryContext.Dev, 12.0),
        ("origin/main", ["origin main"], VocabularyEntryContext.Dev, 10.0),
        ("xcodebuild", ["x code build", "ex code build"], VocabularyEntryContext.Dev, 12.0),
        ("dotnet", ["dot net"], VocabularyEntryContext.Dev, 10.0)
    };

    private sealed class VocabularyEnvelope
    {
        public int SchemaVersion { get; set; } = CurrentSchemaVersion;
        public int SeedVersion { get; set; }
        public List<VocabularyEntry> Entries { get; set; } = new();
        public List<VocabularyEntry> Tombstones { get; set; } = new();
        public List<Guid> DirtyIds { get; set; } = new();
    }

    private readonly string _root;
    private readonly string _filePath;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly List<VocabularyEntry> _entries = new();
    private readonly List<VocabularyEntry> _tombstones = new();
    private readonly HashSet<Guid> _dirtyIds = new();
    private volatile VocabularyEntry[] _entriesSnapshot = Array.Empty<VocabularyEntry>();
    private volatile VocabularyEntry[] _tombstonesSnapshot = Array.Empty<VocabularyEntry>();
    private volatile HashSet<Guid> _dirtyIdsSnapshot = new();
    private readonly Dictionary<string, VocabularyReplacements> _replacementCache = new(StringComparer.Ordinal);
    private int _seedVersion;

    public event Action? LocalMutation;

    public VocabularyStore(string? root = null)
    {
        _root = root ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "zspeak");
        _filePath = Path.Combine(_root, "vocabulary.json");
    }

    // Snapshots imutáveis publicados atomicamente sob _gate: leitura/enumeração segura
    // pela UI WPF e por threads de Cloud Sync sem risco de "Collection was modified".
    public IReadOnlyList<VocabularyEntry> Entries => _entriesSnapshot;
    public IReadOnlyList<VocabularyEntry> Tombstones => _tombstonesSnapshot;
    public IReadOnlySet<Guid> DirtyIds => _dirtyIdsSnapshot;

    /// <summary>
    /// Verifica se um termo global pode colidir com palavras comuns de PT-BR.
    /// </summary>
    public static bool IsPotentialPtBrCollision(string term, VocabularyEntryContext context)
    {
        if (context != VocabularyEntryContext.Global)
        {
            return false;
        }

        var key = VocabularyReplacements.FoldKey(term);
        return ToxicGlobalTerms.Contains(key) || PtBrCollisionStopwords.Contains(key);
    }

    /// <summary>
    /// Converte entrada livre de aliases ("Zpeak, Z Peak\nz-speak") em lista limpa e deduplicada.
    /// </summary>
    public static IReadOnlyList<string> ParseAliasesInput(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return Array.Empty<string>();
        }

        return DeduplicateAliases(raw.Split(new[] { ',', ';', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries));
    }

    /// <summary>
    /// Carrega o vocabulário do disco (suportando formato legado string[] e envelope v2)
    /// e aplica a migração de limpeza/seeds v8 quando necessário.
    /// </summary>
    public async Task LoadAsync(bool seedDefaults = true, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            _entries.Clear();
            _tombstones.Clear();
            _dirtyIds.Clear();
            _replacementCache.Clear();
            _seedVersion = 0;

            var needsSave = false;

            if (File.Exists(_filePath))
            {
                try
                {
                    var rawJson = await File.ReadAllTextAsync(_filePath, cancellationToken).ConfigureAwait(false);
                    using var doc = JsonDocument.Parse(rawJson);
                    if (doc.RootElement.ValueKind == JsonValueKind.Array)
                    {
                        // Migração transparente do formato legado do Windows (lista de strings).
                        var now = DateTimeOffset.UtcNow;
                        var legacyTerms = JsonSerializer.Deserialize<List<string>>(rawJson, JsonOptions) ?? new();
                        foreach (var raw in legacyTerms)
                        {
                            var clean = raw?.Trim() ?? string.Empty;
                            if (clean.Length == 0) continue;
                            MergeEntryUnlocked(clean, Array.Empty<string>(), VocabularyEntryContext.Global, 10.0, now, markDirty: false);
                        }
                        needsSave = true;
                    }
                    else if (doc.RootElement.ValueKind == JsonValueKind.Object)
                    {
                        var envelope = JsonSerializer.Deserialize<VocabularyEnvelope>(rawJson, JsonOptions);
                        if (envelope is not null)
                        {
                            _seedVersion = envelope.SeedVersion;
                            foreach (var entry in envelope.Entries.Where(e => e.DeletedAt is null && !string.IsNullOrWhiteSpace(e.Term)))
                            {
                                _entries.Add(entry with
                                {
                                    Term = entry.Term.Trim(),
                                    Aliases = DeduplicateAliases(entry.Aliases)
                                });
                            }

                            foreach (var tomb in envelope.Tombstones)
                            {
                                _tombstones.Add(tomb);
                            }

                            foreach (var dirty in envelope.DirtyIds)
                            {
                                _dirtyIds.Add(dirty);
                            }
                        }
                    }
                }
                catch (JsonException)
                {
                    var backup = _filePath + ".corrupt-" + DateTime.UtcNow.ToString("yyyyMMddHHmmss");
                    File.Move(_filePath, backup, overwrite: true);
                    needsSave = true;
                }
            }

            if (seedDefaults && _seedVersion < CurrentSeedVersion)
            {
                ApplyHygieneMigrationV8Unlocked();
                _seedVersion = CurrentSeedVersion;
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
    /// Adiciona um novo termo ou faz merge de aliases (insensível a caixa e acentos)
    /// quando o termo já existir no vocabulário.
    /// </summary>
    public async Task<VocabularyEntry?> AddOrMergeEntryAsync(
        string term,
        IEnumerable<string>? aliases = null,
        VocabularyEntryContext? context = null,
        double weight = 10.0,
        bool prepend = true,
        CancellationToken cancellationToken = default)
    {
        var cleanTerm = term?.Trim() ?? string.Empty;
        if (cleanTerm.Length == 0)
        {
            return null;
        }

        VocabularyEntry result;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            result = MergeEntryUnlocked(
                cleanTerm,
                aliases ?? Array.Empty<string>(),
                context,
                weight,
                DateTimeOffset.UtcNow,
                markDirty: true,
                prepend: prepend);
            _replacementCache.Clear();
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }

        LocalMutation?.Invoke();
        return result;
    }

    public async Task<VocabularyEntry?> UpdateEntryAsync(
        Guid id,
        string term,
        IEnumerable<string> aliases,
        VocabularyEntryContext context,
        bool isEnabled,
        double weight = 10.0,
        CancellationToken cancellationToken = default)
    {
        var cleanTerm = term?.Trim() ?? string.Empty;
        if (cleanTerm.Length == 0)
        {
            return null;
        }

        VocabularyEntry? updated = null;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var idx = _entries.FindIndex(e => e.Id == id);
            if (idx < 0)
            {
                return null;
            }

            var existing = _entries[idx];
            updated = existing with
            {
                Term = cleanTerm,
                Aliases = DeduplicateAliases(aliases),
                Context = context,
                IsEnabled = isEnabled,
                Weight = Math.Clamp(weight, 0.1, 50.0),
                UpdatedAt = DateTimeOffset.UtcNow
            };
            _entries[idx] = updated;
            _dirtyIds.Add(updated.Id);
            _replacementCache.Clear();
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }

        LocalMutation?.Invoke();
        return updated;
    }

    public async Task<bool> DeleteEntryAsync(Guid id, CancellationToken cancellationToken = default)
    {
        var removed = false;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            var idx = _entries.FindIndex(e => e.Id == id);
            if (idx >= 0)
            {
                var now = DateTimeOffset.UtcNow;
                var entry = _entries[idx];
                _entries.RemoveAt(idx);
                _tombstones.RemoveAll(t => t.Id == id);
                _tombstones.Add(entry with { UpdatedAt = now, DeletedAt = now });
                _dirtyIds.Add(id);
                _replacementCache.Clear();
                removed = true;
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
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

    public async Task<bool> DeleteByTermAsync(string term, CancellationToken cancellationToken = default)
    {
        var key = VocabularyReplacements.FoldKey(term);
        Guid? targetId = null;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            targetId = _entries.FirstOrDefault(e => VocabularyReplacements.FoldKey(e.Term) == key)?.Id;
        }
        finally
        {
            _gate.Release();
        }

        return targetId is { } id && await DeleteEntryAsync(id, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Aplica as substituições de vocabulário usando plano compilado em cache por conjunto de contextos.
    /// </summary>
    public string ApplyReplacements(string text, IReadOnlySet<VocabularyEntryContext>? contexts = null)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text;
        }

        var plan = GetOrBuildPlan(contexts);
        return plan.Apply(text);
    }

    /// <summary>
    /// Retorna os termos lowercase ativos protegidos contra capitalização automática.
    /// </summary>
    public IReadOnlySet<string> GetProtectedLowercaseTerms(IReadOnlySet<VocabularyEntryContext>? contexts = null) =>
        GetOrBuildPlan(contexts).ProtectedLowercaseTerms;

    /// <summary>
    /// Retorna os DTOs pendentes de envio ao Cloud Sync junto com o timestamp exato de cada item
    /// para limpar dirty-flags sem risco de perda por arredondamento de milissegundos ou edição concorrente.
    /// </summary>
    public (IReadOnlyList<CloudVocabularyDto> Items, IReadOnlyDictionary<Guid, DateTimeOffset> Watermarks) GetSyncableSnapshot(bool includeAll)
    {
        _gate.Wait();
        try
        {
            var combined = _entries.Concat(_tombstones);
            var filtered = (includeAll
                ? combined
                : combined.Where(e => _dirtyIds.Contains(e.Id))).ToArray();
            var items = filtered.Select(ToDto).ToArray();
            var watermarks = new Dictionary<Guid, DateTimeOffset>(filtered.Length);
            foreach (var entry in filtered)
            {
                watermarks[entry.Id] = entry.UpdatedAt;
            }
            return (items, watermarks);
        }
        finally
        {
            _gate.Release();
        }
    }

    public IReadOnlyList<CloudVocabularyDto> GetSyncableItems(bool includeAll) =>
        GetSyncableSnapshot(includeAll).Items;

    /// <summary>
    /// Marca os IDs sincronizados como limpos após push confirmado pelo servidor.
    /// </summary>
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

    /// <summary>
    /// Aplica delta remoto do Cloud Sync com merge de aliases (inclusive no initial pull
    /// e em colisões de termo com IDs distintos) e suporte a rekeying de UUIDs.
    /// </summary>
    public async Task<bool> ApplyRemoteDeltaAsync(
        IReadOnlyList<CloudVocabularyDto> remoteItems,
        IReadOnlyDictionary<string, string>? rekeyedIds = null,
        bool isInitialAccountPull = false,
        CancellationToken cancellationToken = default)
    {
        var changed = false;
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (rekeyedIds is { Count: > 0 })
            {
                for (var i = 0; i < _entries.Count; i++)
                {
                    var oldKey = _entries[i].Id.ToString("D").ToLowerInvariant();
                    if (rekeyedIds.TryGetValue(oldKey, out var canonicalStr)
                        && Guid.TryParse(canonicalStr, out var canonicalId)
                        && _entries[i].Id != canonicalId)
                    {
                        var oldId = _entries[i].Id;
                        _entries[i] = _entries[i] with { Id = canonicalId };
                        if (_dirtyIds.Remove(oldId))
                        {
                            _dirtyIds.Add(canonicalId);
                        }
                        changed = true;
                    }
                }
            }

            foreach (var remote in remoteItems)
            {
                if (!Guid.TryParse(remote.Id, out var remoteId))
                {
                    continue;
                }

                var remoteUpdated = CloudTimestamp.ParseOrDefault(remote.UpdatedAt, DateTimeOffset.UtcNow);
                var remoteCreated = CloudTimestamp.ParseOrNull(remote.CreatedAt) ?? remoteUpdated;
                var remoteDeleted = CloudTimestamp.ParseOrNull(remote.DeletedAt);
                var remoteContext = string.Equals(remote.Context, "dev", StringComparison.OrdinalIgnoreCase)
                    ? VocabularyEntryContext.Dev
                    : VocabularyEntryContext.Global;
                var remoteAliases = DeduplicateAliases(remote.Aliases ?? Array.Empty<string>());

                var mapped = new VocabularyEntry
                {
                    Id = remoteId,
                    Term = remote.Term?.Trim() ?? string.Empty,
                    Aliases = remoteAliases,
                    Weight = remote.Weight ?? 10.0,
                    IsEnabled = remote.IsEnabled,
                    Context = remoteContext,
                    CreatedAt = remoteCreated,
                    UpdatedAt = remoteUpdated,
                    DeletedAt = remoteDeleted
                };

                if (remoteDeleted is not null)
                {
                    var activeIdx = _entries.FindIndex(e => e.Id == remoteId);
                    if (activeIdx >= 0)
                    {
                        if (remoteUpdated >= _entries[activeIdx].UpdatedAt)
                        {
                            _entries.RemoveAt(activeIdx);
                            _dirtyIds.Remove(remoteId);
                            changed = true;
                        }
                        else
                        {
                            continue;
                        }
                    }

                    var tombIdx = _tombstones.FindIndex(t => t.Id == remoteId);
                    if (tombIdx >= 0)
                    {
                        if (remoteUpdated >= _tombstones[tombIdx].UpdatedAt)
                        {
                            _tombstones[tombIdx] = mapped;
                            changed = true;
                        }
                    }
                    else
                    {
                        _tombstones.Add(mapped);
                        changed = true;
                    }

                    continue;
                }

                if (string.IsNullOrWhiteSpace(mapped.Term))
                {
                    continue;
                }

                var byIdIdx = _entries.FindIndex(e => e.Id == remoteId);
                if (byIdIdx >= 0)
                {
                    var local = _entries[byIdIdx];
                    if (remoteUpdated >= local.UpdatedAt)
                    {
                        // Se o registro local ainda tinha alterações pendentes (dirty), preserva seus aliases no merge.
                        if (_dirtyIds.Contains(remoteId))
                        {
                            var mergedAliases = MergeAliasLists(mapped.Aliases, local.Aliases);
                            var addedLocalAliases = mergedAliases.Count > mapped.Aliases.Count;
                            _entries[byIdIdx] = mapped with
                            {
                                Aliases = mergedAliases,
                                UpdatedAt = addedLocalAliases ? DateTimeOffset.UtcNow : mapped.UpdatedAt
                            };
                            if (!addedLocalAliases)
                            {
                                _dirtyIds.Remove(remoteId);
                            }
                            changed = true;
                        }
                        else
                        {
                            if (!EntriesEqual(local, mapped))
                            {
                                changed = true;
                            }
                            _entries[byIdIdx] = mapped;
                        }
                    }
                }
                else
                {
                    var foldedTerm = VocabularyReplacements.FoldKey(mapped.Term);
                    var sameTermIdx = _entries.FindIndex(e => VocabularyReplacements.FoldKey(e.Term) == foldedTerm);
                    if (sameTermIdx >= 0)
                    {
                        // Faz merge de aliases locais em vez de descartá-los no initial pull ou colisão!
                        var local = _entries[sameTermIdx];
                        var mergedAliases = MergeAliasLists(mapped.Aliases, local.Aliases);
                        var hasNewLocalAliases = mergedAliases.Count > mapped.Aliases.Count;
                        var takeLocalMeta = !isInitialAccountPull && local.UpdatedAt > mapped.UpdatedAt;

                        _dirtyIds.Remove(local.Id);
                        _entries[sameTermIdx] = (takeLocalMeta ? local : mapped) with
                        {
                            Id = remoteId,
                            Aliases = mergedAliases,
                            UpdatedAt = hasNewLocalAliases
                                ? Max(local.UpdatedAt, mapped.UpdatedAt, DateTimeOffset.UtcNow)
                                : Max(local.UpdatedAt, mapped.UpdatedAt)
                        };

                        if (hasNewLocalAliases || takeLocalMeta)
                        {
                            _dirtyIds.Add(remoteId);
                        }

                        changed = true;
                    }
                    else
                    {
                        _entries.Insert(0, mapped);
                        changed = true;
                    }
                }

                _tombstones.RemoveAll(t => t.Id == remoteId);
            }

            if (changed)
            {
                _seedVersion = CurrentSeedVersion;
                _replacementCache.Clear();
                await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
            }
        }
        finally
        {
            _gate.Release();
        }

        return changed;
    }

    internal async Task RestorePendingAsync(IReadOnlyList<CloudVocabularyDto> items, CancellationToken cancellationToken)
    {
        await ApplyRemoteDeltaAsync(items, cancellationToken: cancellationToken).ConfigureAwait(false);
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            foreach (var item in items)
                if (Guid.TryParse(item.Id, out var id)) _dirtyIds.Add(id);
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally { _gate.Release(); }
    }

    public async Task ResetForAccountSwitchAsync(CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            _entries.Clear();
            _tombstones.Clear();
            _dirtyIds.Clear();
            _replacementCache.Clear();
            _seedVersion = CurrentSeedVersion;
            await SaveUnlockedAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _gate.Release();
        }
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

    private VocabularyReplacements GetOrBuildPlan(IReadOnlySet<VocabularyEntryContext>? contexts)
    {
        var effective = contexts ?? new HashSet<VocabularyEntryContext>
        {
            VocabularyEntryContext.Global,
            VocabularyEntryContext.Dev
        };
        var key = $"{effective.Contains(VocabularyEntryContext.Global)}:{effective.Contains(VocabularyEntryContext.Dev)}";

        _gate.Wait();
        try
        {
            if (!_replacementCache.TryGetValue(key, out var plan))
            {
                plan = new VocabularyReplacements(_entries, effective);
                _replacementCache[key] = plan;
            }
            return plan;
        }
        finally
        {
            _gate.Release();
        }
    }

    private void ApplyHygieneMigrationV8Unlocked()
    {
        // 1. Remove termos tóxicos legados em .global (preservando entradas explicitamente editadas em .dev).
        _entries.RemoveAll(e =>
            e.Context == VocabularyEntryContext.Global
            && ToxicGlobalTerms.Contains(VocabularyReplacements.FoldKey(e.Term)));

        // 2. Migra "Parakeet TDT" antigo para "Parakeet Ultra" preservando eventuais aliases do usuário.
        var parakeetTdtIdx = _entries.FindIndex(e =>
            string.Equals(e.Term, "Parakeet TDT", StringComparison.OrdinalIgnoreCase));
        if (parakeetTdtIdx >= 0)
        {
            var old = _entries[parakeetTdtIdx];
            _entries[parakeetTdtIdx] = old with
            {
                Term = "Parakeet Ultra",
                Aliases = MergeAliasLists(old.Aliases, ["parakeet ultra", "parakeet tdt"]),
                UpdatedAt = DateTimeOffset.UtcNow
            };
        }

        // 3. Semeia termos limpos (sem duplicar entradas já existentes; mesclando aliases dos seeds).
        var now = DateTimeOffset.UtcNow;
        foreach (var (term, aliases, context, weight) in DefaultSeeds)
        {
            MergeEntryUnlocked(term, aliases, context, weight, now, markDirty: false, prepend: false, preserveExistingContext: true);
        }
    }

    private VocabularyEntry MergeEntryUnlocked(
        string cleanTerm,
        IEnumerable<string> incomingAliases,
        VocabularyEntryContext? context,
        double weight,
        DateTimeOffset now,
        bool markDirty,
        bool prepend = true,
        bool preserveExistingContext = false)
    {
        var foldedTerm = VocabularyReplacements.FoldKey(cleanTerm);
        var cleanIncoming = DeduplicateAliases(incomingAliases);
        var existingIdx = _entries.FindIndex(e => VocabularyReplacements.FoldKey(e.Term) == foldedTerm);

        if (existingIdx >= 0)
        {
            var existing = _entries[existingIdx];
            var mergedAliases = MergeAliasLists(existing.Aliases, cleanIncoming);
            var targetContext = preserveExistingContext ? existing.Context : (context ?? existing.Context);
            var updated = existing with
            {
                Aliases = mergedAliases,
                Context = targetContext,
                IsEnabled = true,
                UpdatedAt = now
            };
            _entries[existingIdx] = updated;
            if (markDirty)
            {
                _dirtyIds.Add(updated.Id);
            }
            return updated;
        }

        var created = new VocabularyEntry
        {
            Id = Guid.NewGuid(),
            Term = cleanTerm,
            Aliases = cleanIncoming,
            Weight = Math.Clamp(weight, 0.1, 50.0),
            IsEnabled = true,
            Context = context ?? VocabularyEntryContext.Global,
            CreatedAt = now,
            UpdatedAt = now,
            DeletedAt = null
        };

        if (prepend)
        {
            _entries.Insert(0, created);
        }
        else
        {
            _entries.Add(created);
        }

        if (markDirty)
        {
            _dirtyIds.Add(created.Id);
        }

        return created;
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

    private void PublishSnapshotsUnlocked()
    {
        _entriesSnapshot = _entries.ToArray();
        _tombstonesSnapshot = _tombstones.ToArray();
        _dirtyIdsSnapshot = new HashSet<Guid>(_dirtyIds);
    }

    private async Task SaveUnlockedAsync(CancellationToken cancellationToken)
    {
        PublishSnapshotsUnlocked();
        Directory.CreateDirectory(_root);
        var temporary = _filePath + ".tmp";
        var envelope = new VocabularyEnvelope
        {
            SchemaVersion = CurrentSchemaVersion,
            SeedVersion = _seedVersion,
            Entries = _entries,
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

            File.Move(temporary, _filePath, overwrite: true);
        }
        finally
        {
            if (File.Exists(temporary))
            {
                File.Delete(temporary);
            }
        }
    }

    private static IReadOnlyList<string> MergeAliasLists(IEnumerable<string> first, IEnumerable<string> second) =>
        DeduplicateAliases(first.Concat(second));

    private static IReadOnlyList<string> DeduplicateAliases(IEnumerable<string> aliases)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var result = new List<string>();
        foreach (var raw in aliases)
        {
            var trimmed = raw?.Trim() ?? string.Empty;
            if (trimmed.Length == 0) continue;
            var key = VocabularyReplacements.FoldKey(trimmed);
            if (key.Length == 0 || !seen.Add(key)) continue;
            result.Add(trimmed);
        }
        return result;
    }

    private static CloudVocabularyDto ToDto(VocabularyEntry entry) => new()
    {
        Id = entry.Id.ToString("D").ToLowerInvariant(),
        Term = entry.Term,
        Aliases = entry.Aliases.ToArray(),
        Weight = entry.Weight,
        Context = entry.Context == VocabularyEntryContext.Dev ? "dev" : "global",
        IsEnabled = entry.IsEnabled,
        CreatedAt = CloudTimestamp.Format(entry.CreatedAt),
        UpdatedAt = CloudTimestamp.Format(entry.UpdatedAt),
        DeletedAt = entry.DeletedAt is { } deleted ? CloudTimestamp.Format(deleted) : null
    };

    private static bool EntriesEqual(VocabularyEntry a, VocabularyEntry b) =>
        a.Id == b.Id
        && string.Equals(a.Term, b.Term, StringComparison.Ordinal)
        && a.Context == b.Context
        && a.IsEnabled == b.IsEnabled
        && Math.Abs(a.Weight - b.Weight) < 0.0001
        && a.Aliases.SequenceEqual(b.Aliases, StringComparer.Ordinal);

    private static DateTimeOffset Max(DateTimeOffset a, DateTimeOffset b) => a >= b ? a : b;
    private static DateTimeOffset Max(DateTimeOffset a, DateTimeOffset b, DateTimeOffset c) => Max(Max(a, b), c);
}
