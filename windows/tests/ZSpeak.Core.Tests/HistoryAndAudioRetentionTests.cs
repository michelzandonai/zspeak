using System.Text.Json;
using ZSpeak.Core.Asr;
using ZSpeak.Core.Audio;
using ZSpeak.Core.Models;
using ZSpeak.Core.Persistence;

namespace ZSpeak.Core.Tests;

public sealed class HistoryAndAudioRetentionTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "zspeak-history-tests-" + Guid.NewGuid());

    [Fact]
    public void PcmWaveFile_WriteERead_FazRoundTripFiel()
    {
        Directory.CreateDirectory(_directory);
        var path = Path.Combine(_directory, "roundtrip.wav");
        var samples = new float[1600];
        for (var i = 0; i < samples.Length; i++)
        {
            samples[i] = MathF.Sin(2f * MathF.PI * 440f * i / 16_000f) * 0.5f;
        }

        PcmWaveFile.Write(path, samples, 16_000);
        var loaded = PcmWaveFile.Read(path);

        Assert.Equal(16_000, loaded.SampleRate);
        Assert.Equal(samples.Length, loaded.Samples.Length);
        for (var i = 0; i < samples.Length; i++)
        {
            Assert.InRange(MathF.Abs(samples[i] - loaded.Samples[i]), 0f, 0.001f);
        }
    }

    [Fact]
    public async Task HistoryStore_DesacoplaRetencaoDeTextosEWavs()
    {
        // Defaults oficiais: 1.000 textos e 100 WAVs
        var defaultStore = new HistoryStore(_directory);
        Assert.Equal(1000, defaultStore.MaxTextRecords);
        Assert.Equal(100, defaultStore.MaxAudioFiles);

        // Exercita desacoplamento com 12 gravações (limite 10 textos e apenas 3 WAVs)
        var store = new HistoryStore(_directory, maxTextRecords: 10, maxAudioFiles: 3);
        await store.LoadAsync();
        var samples = new float[320];
        var baseTime = DateTimeOffset.UtcNow.AddMinutes(-20);

        for (var i = 1; i <= 12; i++)
        {
            await store.AddRecordAsync(
                text: $"ditado #{i}",
                audioSeconds: 1.0,
                inferenceSeconds: 0.1,
                samples: samples,
                saveAudio: true,
                createdAt: baseTime.AddMinutes(i));
        }

        Assert.Equal(10, store.Records.Count);
        Assert.Equal("ditado #12", store.Records[0].Text);
        Assert.Equal("ditado #3", store.Records[^1].Text);

        // Apenas os 3 mais recentes mantêm WAV; os 7 textos mais antigos continuam preservados sem WAV
        Assert.Equal(3, store.Records.Count(r => r.HasAudio));
        Assert.All(store.Records.Take(3), r => Assert.NotNull(store.GetAudioPath(r)));
        Assert.All(store.Records.Skip(3), r => Assert.Null(r.AudioFileName));
        Assert.Equal(3, Directory.GetFiles(store.AudioDirectory, "*.wav").Length);
    }

    [Fact]
    public async Task HistoryStore_WavOpcionalDesligadoNaoGravaAudio()
    {
        var store = new HistoryStore(_directory);
        await store.LoadAsync();

        var record = await store.AddRecordAsync(
            text: "sem wav",
            audioSeconds: 2.0,
            inferenceSeconds: 0.2,
            samples: new float[320],
            saveAudio: false);

        Assert.False(record.HasAudio);
        Assert.Null(store.GetAudioPath(record));
        Assert.Empty(Directory.GetFiles(store.AudioDirectory, "*.wav"));
    }

    [Fact]
    public async Task HistoryStore_RetranscribeECorrigirNoVocabularioAtualizamRegistro()
    {
        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: true);

        var history = new HistoryStore(_directory);
        await history.LoadAsync();

        var record = await history.AddRecordAsync(
            text: "texto antigo com clote code",
            audioSeconds: 1.5,
            inferenceSeconds: 0.2,
            samples: new float[400],
            saveAudio: true);

        // 1) "Corrigir no Vocabulário" faz merge do alias no termo existente "Claude Code" e corrige o registro
        var (entry, corrected) = await history.CorrectInVocabularyAsync(
            wrongPhrase: "clote code",
            correctTerm: "Claude Code",
            vocabulary: vocab,
            context: VocabularyEntryContext.Global,
            recordId: record.Id);

        Assert.NotNull(entry);
        Assert.Contains("clote code", entry!.Aliases);
        Assert.NotNull(corrected);
        Assert.Equal("texto antigo com Claude Code", corrected!.Text);

        // 2) Re-transcrição lê o WAV salvo no disco e aplica o vocabulário atual
        var fakeAsr = new FakeTranscriber("usando z-speak com clote code e anti-gravity");
        var retranscribed = await history.RetranscribeAsync(record.Id, fakeAsr, vocab);

        Assert.True(fakeAsr.WaveCalled);
        Assert.Equal("zspeak", retranscribed.Text.Split(' ')[1]);
        Assert.Equal("Usando zspeak com Claude Code e Antigravity", retranscribed.Text);
        Assert.Contains(record.Id, history.DirtyIds);
    }

    [Fact]
    public async Task HistoryStore_RetranscribeAplicaVocabularioAntesDeNormalizacaoUnicaEmContextoDev()
    {
        var vocab = new VocabularyStore(_directory);
        await vocab.LoadAsync(seedDefaults: false);
        await vocab.AddOrMergeEntryAsync("PR-custom", ["pulo request"], VocabularyEntryContext.Dev);

        var history = new HistoryStore(_directory);
        await history.LoadAsync();
        var record = await history.AddRecordAsync(
            text: "antigo",
            audioSeconds: 1.0,
            inferenceSeconds: 0.1,
            samples: new float[320],
            saveAudio: true);

        // Texto bruto (como retornado pelo ParakeetAsrService sem normalização prévia):
        // se o Normalizer rodasse antes, "pulo request" viraria "pull request" e quebraria o alias.
        var fakeAsr = new FakeTranscriber("  rode pulo request com postgre sql e olamundo  ");
        var devContexts = new HashSet<VocabularyEntryContext>
        {
            VocabularyEntryContext.Global,
            VocabularyEntryContext.Dev
        };
        var updated = await history.RetranscribeAsync(
            record.Id,
            fakeAsr,
            vocab,
            activeContexts: devContexts,
            capitalizeSentences: false);

        Assert.Equal("rode PR-custom com PostgreSQL e Olá mundo", updated.Text);
    }

    [Fact]
    public async Task HistoryStore_ResetForAccountSwitchPreservaWavsMesmoAposReload()
    {
        var store = new HistoryStore(_directory);
        await store.LoadAsync();
        var record = await store.AddRecordAsync(
            text: "ditado salvo com wav",
            audioSeconds: 1.0,
            inferenceSeconds: 0.1,
            samples: new float[320],
            saveAudio: true);

        var wavPath = store.GetAudioPath(record)!;
        Assert.True(File.Exists(wavPath));

        await store.ResetForAccountSwitchAsync(preserveAudioFiles: true);
        Assert.Empty(store.Records);
        Assert.True(File.Exists(wavPath));

        // Simula reinício do app: LoadAsync NÃO pode apagar os WAVs preservados no logout
        var reloaded = new HistoryStore(_directory);
        await reloaded.LoadAsync();
        Assert.Empty(reloaded.Records);
        Assert.True(File.Exists(wavPath));
    }

    [Fact]
    public async Task HistoryStore_LeFormatoLegadoArrayDe5Campos()
    {
        Directory.CreateDirectory(_directory);
        var id = Guid.NewGuid();
        var createdAt = DateTimeOffset.Parse("2026-01-15T10:30:00Z");
        var legacyJson = JsonSerializer.Serialize(new[]
        {
            new { id, createdAt, text = "legado ok", audioSeconds = 2.5, inferenceSeconds = 0.25 }
        });
        await File.WriteAllTextAsync(Path.Combine(_directory, "history.json"), legacyJson);

        var store = new HistoryStore(_directory);
        await store.LoadAsync();

        var loaded = Assert.Single(store.Records);
        Assert.Equal(id, loaded.Id);
        Assert.Equal("legado ok", loaded.Text);
        Assert.Equal(createdAt, loaded.UpdatedAt);
    }

    [Fact]
    public async Task HistoryStore_EnumeracaoConcorrenteDuranteMutacoesNaoLancaExcecao()
    {
        var store = new HistoryStore(_directory);
        await store.LoadAsync();

        using var cts = new CancellationTokenSource();
        var readerTask = Task.Run(() =>
        {
            while (!cts.IsCancellationRequested)
            {
                var count = 0;
                foreach (var r in store.Records) count += r.Text.Length;
                foreach (var t in store.Tombstones) count += t.Text.Length;
                foreach (var id in store.DirtyIds) count += id == Guid.Empty ? 0 : 1;
                _ = count;
            }
        });

        var ids = new List<Guid>();
        for (var i = 0; i < 40; i++)
        {
            var added = await store.AddRecordAsync($"item {i}", 1.0, 0.1, saveAudio: false);
            ids.Add(added.Id);
            if (i % 4 == 0 && ids.Count > 2)
            {
                await store.DeleteRecordAsync(ids[0]);
                ids.RemoveAt(0);
            }
        }

        cts.Cancel();
        await readerTask;
        Assert.NotEmpty(store.Records);
    }

    public void Dispose()
    {
        if (Directory.Exists(_directory)) Directory.Delete(_directory, recursive: true);
    }

    private sealed class FakeTranscriber(string outputText) : ITranscriber
    {
        public bool WaveCalled { get; private set; }

        public TranscriptionResult Transcribe(float[] samples, int sampleRate = 16_000) =>
            new(outputText, TimeSpan.FromSeconds(samples.Length / (double)sampleRate), TimeSpan.FromMilliseconds(120), 0.1, 0, 0);

        public TranscriptionResult TranscribeWave(string path)
        {
            WaveCalled = true;
            var audio = PcmWaveFile.Read(path);
            return Transcribe(audio.Samples, audio.SampleRate);
        }
    }
}
