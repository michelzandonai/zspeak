using System.Text;

namespace ZSpeak.Core.Audio;

public sealed record PcmAudio(float[] Samples, int SampleRate);

public static class PcmWaveFile
{
    public static PcmAudio Read(string path)
    {
        using var stream = File.OpenRead(path);
        using var reader = new BinaryReader(stream, Encoding.ASCII, leaveOpen: false);
        if (ReadFourCc(reader) != "RIFF" || reader.ReadUInt32() < 4 || ReadFourCc(reader) != "WAVE")
        {
            throw new InvalidDataException("Arquivo WAV inválido.");
        }

        ushort format = 0;
        ushort channels = 0;
        ushort bitsPerSample = 0;
        int sampleRate = 0;
        byte[]? data = null;
        while (stream.Position + 8 <= stream.Length)
        {
            var chunk = ReadFourCc(reader);
            var size = reader.ReadUInt32();
            var next = stream.Position + size + (size & 1);
            if (next > stream.Length + 1)
            {
                throw new InvalidDataException("Chunk WAV truncado.");
            }

            if (chunk == "fmt ")
            {
                format = reader.ReadUInt16();
                channels = reader.ReadUInt16();
                sampleRate = reader.ReadInt32();
                _ = reader.ReadInt32();
                _ = reader.ReadUInt16();
                bitsPerSample = reader.ReadUInt16();
            }
            else if (chunk == "data")
            {
                data = reader.ReadBytes(checked((int)size));
            }

            stream.Position = Math.Min(next, stream.Length);
        }

        if (data is null || channels == 0 || sampleRate <= 0)
        {
            throw new InvalidDataException("WAV sem formato ou áudio.");
        }

        var bytesPerSample = bitsPerSample / 8;
        if (!((format == 1 && bitsPerSample == 16) || (format == 3 && bitsPerSample == 32)))
        {
            throw new NotSupportedException($"Formato WAV não suportado: {format}, {bitsPerSample} bits.");
        }

        var frames = data.Length / bytesPerSample / channels;
        var samples = new float[frames];
        for (var frame = 0; frame < frames; frame++)
        {
            double sum = 0;
            for (var channel = 0; channel < channels; channel++)
            {
                var offset = (frame * channels + channel) * bytesPerSample;
                sum += format == 1
                    ? BitConverter.ToInt16(data, offset) / 32768f
                    : BitConverter.ToSingle(data, offset);
            }

            samples[frame] = (float)(sum / channels);
        }

        return new PcmAudio(samples, sampleRate);
    }

    /// <summary>
    /// Codifica amostras float32 mono como WAV PCM 16-bit e grava atomicamente em disco.
    /// </summary>
    public static void Write(string path, ReadOnlySpan<float> samples, int sampleRate = 16_000)
    {
        if (sampleRate <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(sampleRate), "Taxa de amostragem inválida.");
        }

        var directory = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        const ushort numChannels = 1;
        const ushort bitsPerSample = 16;
        const ushort bytesPerSample = bitsPerSample / 8;
        var dataSize = checked((uint)(samples.Length * bytesPerSample));
        var fileSize = checked(36u + dataSize);
        var temporary = path + ".tmp";

        try
        {
            using (var stream = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None, 64 * 1024))
            using (var writer = new BinaryWriter(stream, Encoding.ASCII, leaveOpen: false))
            {
                writer.Write(Encoding.ASCII.GetBytes("RIFF"));
                writer.Write(fileSize);
                writer.Write(Encoding.ASCII.GetBytes("WAVE"));

                writer.Write(Encoding.ASCII.GetBytes("fmt "));
                writer.Write(16u);
                writer.Write((ushort)1); // PCM linear
                writer.Write(numChannels);
                writer.Write((uint)sampleRate);
                writer.Write((uint)(sampleRate * numChannels * bytesPerSample));
                writer.Write((ushort)(numChannels * bytesPerSample));
                writer.Write(bitsPerSample);

                writer.Write(Encoding.ASCII.GetBytes("data"));
                writer.Write(dataSize);

                for (var i = 0; i < samples.Length; i++)
                {
                    var clamped = Math.Clamp(samples[i], -1f, 1f);
                    var pcm16 = (short)Math.Round(clamped * 32767f);
                    writer.Write(pcm16);
                }

                writer.Flush();
            }

            File.Move(temporary, path, overwrite: true);
        }
        finally
        {
            if (File.Exists(temporary))
            {
                File.Delete(temporary);
            }
        }
    }

    private static string ReadFourCc(BinaryReader reader) => new(reader.ReadChars(4));
}
