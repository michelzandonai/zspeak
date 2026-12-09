using System.Text.Json;
using ZSpeak.Core.Models;
using ZSpeak.Core.Persistence;
using ZSpeak.Core.Text;

namespace ZSpeak.Core.Tests;

public sealed class VocabularyTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "zspeak-vocab-tests-" + Guid.NewGuid());

    [Fact]
    public void Replacements_AplicaAliasesComAcentosPluralEHifenBarraPonto()
    {
        var entries = new[]
        {
            new VocabularyEntry { Term = "Codex", Aliases = ["códex"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "Swarm", Aliases = ["suarme", "warmes"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "Antigravity", Aliases = ["anti-gravity", "antibrary"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "zspeak", Aliases = ["z-speak", "WeSpeaker"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "CI/CD", Aliases = ["ci/cd", "ci cd"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "Node.js", Aliases = ["node.js"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "pull request", Aliases = ["pool request"], Context = VocabularyEntryContext.Dev }
        };

        var plan = new VocabularyReplacements(entries);

        // Matching insensível a acentos (incluindo forma NFD decomposta)
        Assert.Equal("usando Codex no fluxo", plan.Apply("usando codex no fluxo"));
        Assert.Equal("usando Codex no fluxo", plan.Apply("usando co\u0301dex no fluxo"));

        // Plural opcional "-s" preservando flexão vs alias já terminado em "s"
        Assert.Equal("rodando dois Swarms hoje", plan.Apply("rodando dois suarmes hoje"));
        Assert.Equal("rodando Swarm hoje", plan.Apply("rodando warmes hoje"));
        Assert.Equal("abro dois pull requests", plan.Apply("abro dois pool requests"));

        // Aliases explícitos com hífen, barra e ponto
        Assert.Equal("usando Antigravity e zspeak com CI/CD em Node.js",
            plan.Apply("usando anti-gravity e z-speak com ci/cd em node.js"));
    }

    [Fact]
    public void Replacements_ProtegeLiteraisRigidosMasLiberaAliasExplicitoForaDeLiteral()
    {
        var entries = new[]
        {
            new VocabularyEntry { Term = "Antigravity", Aliases = ["anti-gravity"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "zspeak", Aliases = ["z-speak"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "CI/CD", Aliases = ["ci/cd"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "API", Aliases = ["api"], Context = VocabularyEntryContext.Global }
        };

        var plan = new VocabularyReplacements(entries);

        // Inline code, URL, path, flag, snake_case e slice parcial em path permanecem protegidos
        const string protectedText =
            "Use `anti-gravity`, https://z-speak.dev/ci/cd, /usr/bin/z-speak, C:\\repo\\z-speak, --anti-gravity, meu_z-speak_var, foo/ci/cd/bar e my-api";
        Assert.Equal(protectedText, plan.Apply(protectedText));

        // Fora de literais rígidos, aliases explícitos com hífen/barra funcionam
        Assert.Equal("Abra o Antigravity com zspeak e CI/CD.", plan.Apply("Abra o anti-gravity com z-speak e ci/cd."));
    }

    [Fact]
    public void Replacements_RespeitaContextoGlobalVsDev()
    {
        var entries = new[]
        {
            new VocabularyEntry { Term = "Antigravity", Aliases = ["anti-gravity"], Context = VocabularyEntryContext.Global },
            new VocabularyEntry { Term = "git pull", Aliases = ["git pool"], Context = VocabularyEntryContext.Dev }
        };

        var globalOnly = new VocabularyReplacements(entries, new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global });
        var devActive = new VocabularyReplacements(entries, new HashSet<VocabularyEntryContext> { VocabularyEntryContext.Global, VocabularyEntryContext.Dev });

        Assert.Equal("rode git pool no Antigravity", globalOnly.Apply("rode git pool no anti-gravity"));
        Assert.Equal("rode git pull no Antigravity", devActive.Apply("rode git pool no anti-gravity"));
    }

    [Fact]
    public void FocusedAppContext_DetectaAppsDeDevEIa()
    {
        Assert.True(FocusedAppContext.IsDevApp("Code"));
        Assert.True(FocusedAppContext.IsDevApp("antigravity.exe"));
        Assert.True(FocusedAppContext.IsDevApp("WindowsTerminal"));
        Assert.True(FocusedAppContext.IsDevApp("Cursor"));
        Assert.True(FocusedAppContext.IsDevApp("Claude"));
        Assert.True(FocusedAppContext.IsDevApp("unknown", "projeto - Visual Studio Code"));
        Assert.True(FocusedAppContext.IsDevApp("meu-editor", customDevProcesses: ["meu-editor.exe"]));
        Assert.False(FocusedAppContext.IsDevApp("notepad", "Notas.txt"));
        Assert.False(FocusedAppContext.IsDevApp("outlook", "Caixa de entrada"));
    }

    [Fact]
    public async Task VocabularyStore_LimpaSeedsToxicosSemeiaIaDevEMesclaAliases()
    {
        Directory.CreateDirectory(_directory);
        // Simula vocabulary.json legado com termos tóxicos e um termo customizado legítimo do usuário
        var legacy = new[] { "paste", "main", "Microphone", "remote", "WeSpeaker", "Parakeet TDT", "MeuProjetoCustom" };
        await File.WriteAllTextAsync(Path.Combine(_directory, "vocabulary.json"), JsonSerializer.Serialize(legacy));

        var store = new VocabularyStore(_directory);
        await store.LoadAsync(seedDefaults: true);

        // Termos tóxicos em .global devem ter sido removidos
        Assert.DoesNotContain(store.Entries, e => e.Context == VocabularyEntryContext.Global && e.Term.Equals("paste", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(store.Entries, e => e.Context == VocabularyEntryContext.Global && e.Term.Equals("main", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(store.Entries, e => e.Context == VocabularyEntryContext.Global && e.Term.Equals("Microphone", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(store.Entries, e => e.Context == VocabularyEntryContext.Global && e.Term.Equals("remote", StringComparison.OrdinalIgnoreCase));
        Assert.DoesNotContain(store.Entries, e => e.Context == VocabularyEntryContext.Global && e.Term.Equals("WeSpeaker", StringComparison.OrdinalIgnoreCase));

        // Termo customizado do usuário é preservado
        Assert.Contains(store.Entries, e => e.Term == "MeuProjetoCustom");

        // Seeds obrigatórios de produto + IA/dev presentes (e Parakeet TDT migrado para Parakeet Ultra)
        foreach (var expected in new[] { "zspeak", "Antigravity", "Swarm", "Claude Code", "MCP", "cache", "Design System", "Parakeet Ultra" })
        {
            Assert.Contains(store.Entries, e => e.Term == expected);
        }
        Assert.DoesNotContain(store.Entries, e => e.Term.Equals("Parakeet TDT", StringComparison.OrdinalIgnoreCase));

        // WeSpeaker agora corrige para zspeak
        Assert.Equal("usando zspeak no Antigravity", store.ApplyReplacements("usando WeSpeaker no anti-gravity"));

        // Merge de aliases ao cadastrar termo existente (sem duplicar entrada)
        var countBefore = store.Entries.Count;
        var merged = await store.AddOrMergeEntryAsync("Antigravity", ["anti gravity", "ANTI-GRAVITY", "antigrav"]);
        Assert.NotNull(merged);
        Assert.Equal(countBefore, store.Entries.Count);
        Assert.Contains("anti-gravity", merged!.Aliases);
        Assert.Contains("anti gravity", merged.Aliases);
        Assert.Contains("antigrav", merged.Aliases);
        Assert.Equal(1, merged.Aliases.Count(a => a.Equals("anti-gravity", StringComparison.OrdinalIgnoreCase)));
    }

    [Fact]
    public void Normalizer_ProtegeMixedCaseELowercaseNaCapitalizacao()
    {
        var protectedTerms = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "zspeak", "xcodebuild", "mytool" };

        Assert.Equal("zspeak funciona bem. macOS e iPhone também. Frase normal.",
            PTBRTextNormalizer.CapitalizeSentenceStarts("zspeak funciona bem. macOS e iPhone também. frase normal.", protectedTerms));
        Assert.Equal("xcodebuild rodou. topP ajustado. mytool ok.",
            PTBRTextNormalizer.CapitalizeSentenceStarts("xcodebuild rodou. topP ajustado. mytool ok.", protectedTerms));
        Assert.Equal("Olá mundo. Como vai?",
            PTBRTextNormalizer.Normalize("olamundo. como vai.?", capitalizeSentences: true));
    }

    [Fact]
    public async Task VocabularyStore_EnumeracaoConcorrenteDuranteMutacoesNaoLancaExcecao()
    {
        var store = new VocabularyStore(_directory);
        await store.LoadAsync(seedDefaults: false);

        using var cts = new CancellationTokenSource();
        var readerTask = Task.Run(() =>
        {
            while (!cts.IsCancellationRequested)
            {
                var count = 0;
                foreach (var e in store.Entries) count += e.Term.Length;
                foreach (var t in store.Tombstones) count += t.Term.Length;
                foreach (var id in store.DirtyIds) count += id == Guid.Empty ? 0 : 1;
                _ = count;
            }
        });

        var ids = new List<Guid>();
        for (var i = 0; i < 40; i++)
        {
            var entry = await store.AddOrMergeEntryAsync($"Termo{i}", [$"alias{i}"]);
            ids.Add(entry!.Id);
            if (i % 4 == 0 && ids.Count > 2)
            {
                await store.DeleteEntryAsync(ids[0]);
                ids.RemoveAt(0);
            }
        }

        cts.Cancel();
        await readerTask;
        Assert.NotEmpty(store.Entries);
    }

    public void Dispose()
    {
        if (Directory.Exists(_directory)) Directory.Delete(_directory, recursive: true);
    }
}
