using System.Text.Json.Serialization;

namespace ZSpeak.Core.Models;

public sealed record AppSettings
{
    public int SchemaVersion { get; init; } = 2;
    public string? MicrophoneId { get; init; }
    public uint HotkeyModifiers { get; init; } = 0x0002 | 0x0001; // Ctrl + Alt
    public uint HotkeyVirtualKey { get; init; } = 0x20; // Espaço
    public bool UseSystemMicrophone { get; init; } = true;
    public bool AutoPaste { get; init; } = true;
    public bool ShowOverlay { get; init; } = true;
    public bool SoundFeedback { get; init; }
    public bool ShowLatency { get; init; }
    public bool EscapeCancelsRecording { get; init; } = true;
    public bool LaunchAtStartup { get; init; }

    // Retenção desacoplada: 1.000 textos no histórico e últimos 100 WAVs locais.
    public int HistoryRetentionLimit { get; init; } = 1000;
    public int AudioRetentionLimit { get; init; } = 100;
    public bool SaveHistoryAudio { get; init; } = true;
    public string[] CustomDevProcesses { get; init; } = Array.Empty<string>();
}

public sealed record TranscriptionRecord(
    Guid Id,
    DateTimeOffset CreatedAt,
    string Text,
    double AudioSeconds,
    double InferenceSeconds)
{
    public string? AudioFileName { get; init; }
    public string ModelName { get; init; } = "Parakeet TDT 0.6B V3";
    public string? TargetAppName { get; init; }
    public string Origin { get; init; } = "local";
    public string? DeviceName { get; init; }
    public string? DevicePlatform { get; init; } = "windows";
    public Guid? SourceRecordId { get; init; }
    public DateTimeOffset UpdatedAt { get; init; } = CreatedAt;
    public DateTimeOffset? DeletedAt { get; init; }

    [JsonIgnore]
    public double RealTimeFactor => AudioSeconds <= 0 ? 0 : InferenceSeconds / AudioSeconds;

    [JsonIgnore]
    public bool HasAudio => !string.IsNullOrWhiteSpace(AudioFileName);

    [JsonIgnore]
    public string SourceSummary => string.IsNullOrWhiteSpace(TargetAppName)
        ? (string.IsNullOrWhiteSpace(DeviceName) ? Origin : DeviceName)
        : TargetAppName;
}

public enum AppStatus
{
    Loading,
    Ready,
    Recording,
    Transcribing,
    Error
}
