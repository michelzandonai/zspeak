namespace ZSpeak.Core.Asr;

/// <summary>
/// Prepara amostras float32 para o Parakeet TDT removendo silêncio nas pontas com padding ±250 ms
/// e dividindo áudios longos em janelas seguras nos vales de energia (sem cortar palavras).
/// </summary>
public static class AudioSpeechPreparation
{
    public const int DefaultPaddingMs = 250;
    public const double DefaultMaxChunkSeconds = 45.0;
    public const double DefaultSearchWindowSeconds = 5.0;

    /// <summary>
    /// Remove silêncio nas extremidades preservando padding natural de ±<paramref name="paddingMs"/> ms.
    /// Retorna array vazio quando o áudio é silêncio contínuo ou não tem fala sustentada.
    /// </summary>
    public static float[] TrimWithPadding(
        float[] samples,
        int sampleRate = 16_000,
        int paddingMs = DefaultPaddingMs)
    {
        if (samples.Length == 0 || sampleRate <= 0)
        {
            return Array.Empty<float>();
        }

        var windowSize = Math.Max(1, (int)(sampleRate * 0.020));
        var hopSize = Math.Max(1, (int)(sampleRate * 0.010));
        if (samples.Length < windowSize)
        {
            return samples;
        }

        var frameCount = ((samples.Length - windowSize) / hopSize) + 1;
        var frameRms = new float[frameCount];
        var maxRms = 0f;
        var idx = 0;

        for (var start = 0; start + windowSize <= samples.Length; start += hopSize)
        {
            double sumSquares = 0;
            for (var i = start; i < start + windowSize; i++)
            {
                var s = samples[i];
                if (float.IsFinite(s))
                {
                    sumSquares += s * s;
                }
            }

            var rms = (float)Math.Sqrt(sumSquares / windowSize);
            frameRms[idx++] = rms;
            if (rms > maxRms)
            {
                maxRms = rms;
            }
        }

        if (maxRms < 0.002f || idx == 0)
        {
            return Array.Empty<float>();
        }

        var sorted = new float[idx];
        Array.Copy(frameRms, sorted, idx);
        Array.Sort(sorted);
        var noiseFloor = sorted[Math.Clamp((int)(idx * 0.20), 0, idx - 1)];
        var threshold = Math.Min(Math.Max(0.002f, noiseFloor * 3.5f), maxRms * 0.35f);

        var firstActive = -1;
        for (var i = 0; i < idx; i++)
        {
            var end = Math.Min(i + 3, idx);
            var active = 0;
            for (var j = i; j < end; j++)
            {
                if (frameRms[j] >= threshold) active++;
            }

            if (active >= 2)
            {
                firstActive = i;
                break;
            }
        }

        if (firstActive < 0)
        {
            return Array.Empty<float>();
        }

        var lastActive = firstActive;
        for (var i = idx - 1; i >= 0; i--)
        {
            var lower = Math.Max(0, i - 2);
            var active = 0;
            for (var j = lower; j <= i; j++)
            {
                if (frameRms[j] >= threshold) active++;
            }

            if (active >= 2)
            {
                lastActive = i;
                break;
            }
        }

        var paddingSamples = Math.Max(0, (int)(sampleRate * (paddingMs / 1000.0)));
        var trimStart = Math.Max(0, firstActive * hopSize - paddingSamples);
        var trimEnd = Math.Min(samples.Length, lastActive * hopSize + windowSize + paddingSamples);
        if (trimStart >= trimEnd)
        {
            return Array.Empty<float>();
        }

        if (trimStart == 0 && trimEnd == samples.Length)
        {
            return samples;
        }

        var result = new float[trimEnd - trimStart];
        Array.Copy(samples, trimStart, result, 0, result.Length);
        return result;
    }

    /// <summary>
    /// Divide áudios acima de <paramref name="maxChunkSeconds"/> segundos em trechos menores
    /// escolhendo o ponto de menor energia dentro da janela final de cada chunk.
    /// </summary>
    public static IReadOnlyList<float[]> SplitIntoChunks(
        float[] samples,
        int sampleRate = 16_000,
        double maxChunkSeconds = DefaultMaxChunkSeconds,
        double searchWindowSeconds = DefaultSearchWindowSeconds)
    {
        if (samples.Length == 0 || sampleRate <= 0)
        {
            return Array.Empty<float[]>();
        }

        var maxChunkSamples = Math.Max(sampleRate, (int)(sampleRate * maxChunkSeconds));
        if (samples.Length <= maxChunkSamples)
        {
            return [samples];
        }

        var searchWindowSamples = Math.Clamp(
            (int)(sampleRate * Math.Max(0.2, searchWindowSeconds)),
            1,
            maxChunkSamples / 2);
        var energyFrame = Math.Max(1, (int)(sampleRate * 0.050));
        var chunks = new List<float[]>();
        var cursor = 0;

        while (cursor < samples.Length)
        {
            var remaining = samples.Length - cursor;
            if (remaining <= maxChunkSamples)
            {
                var tail = new float[remaining];
                Array.Copy(samples, cursor, tail, 0, remaining);
                chunks.Add(tail);
                break;
            }

            var searchEnd = cursor + maxChunkSamples;
            var searchStart = Math.Max(cursor + energyFrame, searchEnd - searchWindowSamples);
            var splitIndex = FindQuietestSample(samples, searchStart, searchEnd, energyFrame);
            var chunkLength = splitIndex - cursor;
            var chunk = new float[chunkLength];
            Array.Copy(samples, cursor, chunk, 0, chunkLength);
            chunks.Add(chunk);
            cursor = splitIndex;
        }

        return chunks;
    }

    private static int FindQuietestSample(float[] samples, int searchStart, int searchEnd, int frameSize)
    {
        var bestIndex = searchEnd;
        var bestEnergy = double.MaxValue;

        for (var pos = searchStart; pos + frameSize <= searchEnd; pos += frameSize)
        {
            double energy = 0;
            for (var i = pos; i < pos + frameSize; i++)
            {
                var s = samples[i];
                if (float.IsFinite(s))
                {
                    energy += s * s;
                }
            }

            if (energy < bestEnergy)
            {
                bestEnergy = energy;
                bestIndex = pos + (frameSize / 2);
            }
        }

        return Math.Clamp(bestIndex, searchStart, searchEnd);
    }
}
