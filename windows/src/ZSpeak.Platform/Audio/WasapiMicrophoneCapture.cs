using System.IO;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace ZSpeak.Platform.Audio;

public sealed record MicrophoneDevice(string Id, string Name, bool IsDefault);

public sealed class WasapiMicrophoneCapture : IDisposable
{
    private readonly object _sync = new();
    private readonly MemoryStream _rawAudio = new();
    private WasapiCapture? _capture;
    private MMDevice? _device;
    private bool _disposed;
    private TaskCompletionSource<Exception?>? _stopped;
    private WaveFormat? _sourceFormat;
    public event EventHandler<float>? LevelChanged;

    public static IReadOnlyList<MicrophoneDevice> EnumerateDevices()
    {
        using var enumerator = new MMDeviceEnumerator();
        string? defaultId = null;
        try
        {
            using var defaultDevice = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications);
            defaultId = defaultDevice.ID;
        }
        catch
        {
            // Um computador sem microfone continua podendo abrir o app.
        }

        var list = new List<MicrophoneDevice>();
        foreach (var device in enumerator.EnumerateAudioEndPoints(DataFlow.Capture, DeviceState.Active))
        {
            using (device)
            {
                list.Add(new MicrophoneDevice(device.ID, device.FriendlyName, device.ID == defaultId));
            }
        }

        return list
            .OrderByDescending(device => device.IsDefault)
            .ThenBy(device => device.Name, StringComparer.CurrentCultureIgnoreCase)
            .ToArray();
    }

    public void Start(string? deviceId = null)
    {
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_capture is not null)
            {
                throw new InvalidOperationException("A captura já está ativa.");
            }
        }

        using var enumerator = new MMDeviceEnumerator();
        var device = deviceId is null
            ? enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications)
            : enumerator.GetDevice(deviceId);
        WasapiCapture? capture = null;
        try
        {
            capture = new WasapiCapture(device);
            var sourceFormat = capture.WaveFormat;
            lock (_sync)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                _device = device;
                _capture = capture;
                _sourceFormat = sourceFormat;
                _rawAudio.SetLength(0);
                _stopped = new TaskCompletionSource<Exception?>(TaskCreationOptions.RunContinuationsAsynchronously);
            }
            capture.DataAvailable += OnDataAvailable;
            capture.RecordingStopped += OnRecordingStopped;
            capture.StartRecording();
        }
        catch
        {
            if (capture is not null)
            {
                capture.DataAvailable -= OnDataAvailable;
                capture.RecordingStopped -= OnRecordingStopped;
                capture.Dispose();
            }
            device.Dispose();
            lock (_sync)
            {
                if (ReferenceEquals(_capture, capture)) _capture = null;
                if (ReferenceEquals(_device, device)) _device = null;
            }
            throw;
        }
    }

    public async Task<float[]> StopAsync(CancellationToken cancellationToken = default)
    {
        var capture = _capture ?? throw new InvalidOperationException("A captura não está ativa.");
        capture.StopRecording();
        var error = await _stopped!.Task.WaitAsync(cancellationToken).ConfigureAwait(false);
        var samples = ConvertToMono16Khz();
        CleanupCapture();
        if (error is not null && samples.Length == 0)
        {
            throw new InvalidOperationException("O microfone foi desconectado durante a gravação.", error);
        }

        return samples;
    }

    private void OnDataAvailable(object? sender, WaveInEventArgs args)
    {
        WaveFormat? format;
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }
            _rawAudio.Write(args.Buffer, 0, args.BytesRecorded);
            format = _sourceFormat;
        }

        if (format is not null && args.BytesRecorded > 0)
        {
            LevelChanged?.Invoke(this, EstimateLevel(args.Buffer, args.BytesRecorded, format));
        }
    }

    private static float EstimateLevel(byte[] buffer, int bytesRecorded, WaveFormat format)
    {
        double sum = 0;
        var count = 0;
        if (format.Encoding == WaveFormatEncoding.IeeeFloat && format.BitsPerSample == 32)
        {
            for (var index = 0; index + 3 < bytesRecorded; index += 4)
            {
                var sample = BitConverter.ToSingle(buffer, index);
                sum += sample * sample;
                count++;
            }
        }
        else if (format.BitsPerSample == 16)
        {
            for (var index = 0; index + 1 < bytesRecorded; index += 2)
            {
                var sample = BitConverter.ToInt16(buffer, index) / 32768f;
                sum += sample * sample;
                count++;
            }
        }

        return count == 0 ? 0 : Math.Clamp((float)Math.Sqrt(sum / count) * 4f, 0f, 1f);
    }

    private void OnRecordingStopped(object? sender, StoppedEventArgs args) => _stopped?.TrySetResult(args.Exception);

    private float[] ConvertToMono16Khz()
    {
        byte[] bytes;
        WaveFormat? sourceFormat;
        lock (_sync)
        {
            if (_disposed)
            {
                return Array.Empty<float>();
            }
            bytes = _rawAudio.ToArray();
            sourceFormat = _sourceFormat;
        }

        if (bytes.Length == 0 || sourceFormat is null)
        {
            return Array.Empty<float>();
        }

        using var raw = new RawSourceWaveStream(new MemoryStream(bytes, writable: false), sourceFormat);
        ISampleProvider provider = raw.ToSampleProvider();
        if (provider.WaveFormat.Channels > 1)
        {
            provider = new AverageChannelsSampleProvider(provider);
        }

        if (provider.WaveFormat.SampleRate != 16_000)
        {
            provider = new WdlResamplingSampleProvider(provider, 16_000);
        }

        var output = new List<float>(Math.Max(16_000, bytes.Length / Math.Max(1, sourceFormat.BlockAlign)));
        var buffer = new float[16_000];
        int read;
        while ((read = provider.Read(buffer, 0, buffer.Length)) > 0)
        {
            for (var index = 0; index < read; index++)
            {
                output.Add(buffer[index]);
            }
        }

        return output.ToArray();
    }

    private void CleanupCapture()
    {
        WasapiCapture? capture;
        MMDevice? device;
        lock (_sync)
        {
            capture = _capture;
            device = _device;
            _capture = null;
            _device = null;
        }

        if (capture is not null)
        {
            capture.DataAvailable -= OnDataAvailable;
            capture.RecordingStopped -= OnRecordingStopped;
            capture.Dispose();
        }

        device?.Dispose();
    }

    public void Dispose()
    {
        WasapiCapture? captureToStop;
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            captureToStop = _capture;
        }

        try
        {
            captureToStop?.StopRecording();
        }
        catch
        {
            // Dispose nunca derruba o processo durante remoção de dispositivo.
        }

        CleanupCapture();
        lock (_sync)
        {
            _rawAudio.Dispose();
        }
    }

    private sealed class AverageChannelsSampleProvider(ISampleProvider source) : ISampleProvider
    {
        private readonly float[] _sourceBuffer = new float[16_000 * source.WaveFormat.Channels];
        public WaveFormat WaveFormat { get; } = WaveFormat.CreateIeeeFloatWaveFormat(source.WaveFormat.SampleRate, 1);

        public int Read(float[] buffer, int offset, int count)
        {
            var channels = source.WaveFormat.Channels;
            var frames = source.Read(_sourceBuffer, 0, Math.Min(_sourceBuffer.Length, count * channels)) / channels;
            for (var frame = 0; frame < frames; frame++)
            {
                double sum = 0;
                for (var channel = 0; channel < channels; channel++)
                {
                    sum += _sourceBuffer[frame * channels + channel];
                }

                buffer[offset + frame] = (float)(sum / channels);
            }

            return frames;
        }
    }
}
