using ZSpeak.Core.Asr;
using ZSpeak.Core.Text;

namespace ZSpeak.Core.Tests;

public sealed class PR41WindowsTests
{
    private static float[] MakeSine(int sampleCount, float amplitude = 0.25f, double freqHz = 440.0, int sampleRate = 16_000)
    {
        var samples = new float[sampleCount];
        for (var i = 0; i < sampleCount; i++)
        {
            samples[i] = (float)(Math.Sin(2.0 * Math.PI * freqHz * i / sampleRate) * amplitude);
        }
        return samples;
    }

    [Fact]
    public void Normalizer_ProtegeLiteraisEmArtifactsEAliasesTecnicos()
    {
        const string input =
            "use `a PI`, https://exemplo.com/kubernetes/de de, /tmp/redis/pulo request e `olamundo` mas olamundo a PI em kubernetes via VMCP";

        var output = PTBRTextNormalizer.Normalize(input);

        Assert.Contains("`a PI`", output);
        Assert.Contains("https://exemplo.com/kubernetes/de", output);
        Assert.Contains("/tmp/redis/pulo", output);
        Assert.Contains("`olamundo`", output);
        Assert.Contains("mas Olá mundo a API em Kubernetes via MCP", output);
    }

    [Fact]
    public void AudioSpeechPreparation_TrimComPadding250msERetornaVazioEmSilencio()
    {
        var silence = new float[16_000 * 2];
        Assert.Empty(AudioSpeechPreparation.TrimWithPadding(silence));

        var lead = new float[16_000];       // 1.0s silêncio
        var speech = MakeSine(8_000);       // 0.5s fala
        var tail = new float[16_000];       // 1.0s silêncio
        var combined = new float[lead.Length + speech.Length + tail.Length];
        Array.Copy(lead, 0, combined, 0, lead.Length);
        Array.Copy(speech, 0, combined, lead.Length, speech.Length);
        Array.Copy(tail, 0, combined, lead.Length + speech.Length, tail.Length);

        var trimmed = AudioSpeechPreparation.TrimWithPadding(combined, 16_000, paddingMs: 250);
        // Espera ~0.5s fala + 0.25s lead + 0.25s tail (~16.000 amostras).
        Assert.InRange(trimmed.Length, 14_000, 18_000);
    }

    [Fact]
    public void AudioSpeechPreparation_DivideAudioLongoNoValeDeEnergia()
    {
        var samples = MakeSine(16_000 * 70, amplitude: 0.2f);
        // Cria um vale de silêncio claro entre 41.0s e 41.5s dentro da janela [40s, 45s].
        Array.Clear(samples, 16_000 * 41, 8_000);

        var chunks = AudioSpeechPreparation.SplitIntoChunks(samples, 16_000, maxChunkSeconds: 45.0, searchWindowSeconds: 5.0);

        Assert.Equal(2, chunks.Count);
        Assert.InRange(chunks[0].Length, 16_000 * 41, 16_000 * 42);
        Assert.Equal(samples.Length, chunks.Sum(c => c.Length));
    }
}
