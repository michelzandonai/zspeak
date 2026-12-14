using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ZSpeak.Core.Cloud;

public sealed record CloudUserProfile
{
    public string Id { get; init; } = string.Empty;
    public string Email { get; init; } = string.Empty;
    public string Name { get; init; } = string.Empty;
    public IReadOnlyList<string> Entitlements { get; init; } = Array.Empty<string>();
    public string CreatedAt { get; init; } = string.Empty;
}

public sealed record CloudSessionInfo
{
    public string Id { get; init; } = string.Empty;
    public string? DeviceName { get; init; }
    public string DevicePlatform { get; init; } = string.Empty;
    public string? AppVersion { get; init; }
    public string LastSeenAt { get; init; } = string.Empty;
    public string ExpiresAt { get; init; } = string.Empty;
    public string CreatedAt { get; init; } = string.Empty;
    public bool? IsCurrent { get; init; }

    [JsonIgnore]
    public string DisplayTitle => string.IsNullOrWhiteSpace(DeviceName)
        ? DevicePlatform.ToUpperInvariant()
        : DeviceName;

    [JsonIgnore]
    public string Subtitle => $"{DevicePlatform.ToUpperInvariant()} · {(IsCurrent == true ? "Este PC" : "Outro dispositivo")}";
}

public sealed record CloudVocabularyDto
{
    public string Id { get; init; } = string.Empty;
    public string Term { get; init; } = string.Empty;
    public IReadOnlyList<string> Aliases { get; init; } = Array.Empty<string>();
    public double? Weight { get; init; }
    public string? Context { get; init; }
    public bool IsEnabled { get; init; } = true;
    public string? CreatedAt { get; init; }
    public string UpdatedAt { get; init; } = string.Empty;
    public string? DeletedAt { get; init; }
}

public sealed record CloudTranscriptionDto
{
    public string Id { get; init; } = string.Empty;
    public string? SourceRecordId { get; init; }
    public string Text { get; init; } = string.Empty;
    public string RecordedAt { get; init; } = string.Empty;
    public string ModelName { get; init; } = "Parakeet TDT 0.6B V3";
    public double? DurationSeconds { get; init; }
    public int? ProcessingMs { get; init; }
    public string? TargetAppName { get; init; }
    public string Origin { get; init; } = "local";
    public string? DeviceName { get; init; }
    public string? DevicePlatform { get; init; }
    public Dictionary<string, string>? SpeakerNames { get; init; }
    public string UpdatedAt { get; init; } = string.Empty;
    public string? DeletedAt { get; init; }
}

public sealed record CloudPromptDto
{
    public string Id { get; init; } = string.Empty;
    public string Name { get; init; } = string.Empty;
    public string SystemPrompt { get; init; } = string.Empty;
    public bool IsActive { get; init; }
    public string UpdatedAt { get; init; } = string.Empty;
    public string? DeletedAt { get; init; }
}

public sealed record CloudPreferencesDto
{
    public Dictionary<string, JsonElement> Values { get; init; } = new();
    public string UpdatedAt { get; init; } = string.Empty;
}

public sealed record CloudPasswordPolicy
{
    public int MinLength { get; init; } = 8;
    public int MaxLength { get; init; } = 128;
    public bool RequireLetterAndNumber { get; init; } = true;
}

public sealed record CloudAuthConfigResponse
{
    public bool Ok { get; init; }
    public string RegistrationMode { get; init; } = "closed";
    public CloudPasswordPolicy? PasswordPolicy { get; init; }
}

public sealed record CloudAuthResponse
{
    public bool Ok { get; init; }
    public string Token { get; init; } = string.Empty;
    public string ExpiresAt { get; init; } = string.Empty;
    public CloudUserProfile User { get; init; } = new();
    public CloudSessionInfo? Session { get; init; }
}

public sealed record CloudMeResponse
{
    public bool Ok { get; init; }
    public CloudUserProfile User { get; init; } = new();
    public CloudSessionInfo? Session { get; init; }
}

public sealed record CloudSessionsResponse
{
    public bool Ok { get; init; }
    public string? CurrentSessionId { get; init; }
    public IReadOnlyList<CloudSessionInfo> Sessions { get; init; } = Array.Empty<CloudSessionInfo>();
}

public sealed record CloudSyncPullResponse
{
    public bool Ok { get; init; }
    public string ServerTime { get; init; } = string.Empty;
    public string? NextCursor { get; init; }
    public bool HasMore { get; init; }
    public IReadOnlyList<CloudVocabularyDto> Vocabulary { get; init; } = Array.Empty<CloudVocabularyDto>();
    public IReadOnlyList<CloudTranscriptionDto> Transcriptions { get; init; } = Array.Empty<CloudTranscriptionDto>();
    public IReadOnlyList<CloudPromptDto> CorrectionPrompts { get; init; } = Array.Empty<CloudPromptDto>();
    public CloudPreferencesDto? Preferences { get; init; }
}

public sealed record CloudSyncPushRequest
{
    public IReadOnlyList<CloudVocabularyDto> Vocabulary { get; init; } = Array.Empty<CloudVocabularyDto>();
    public IReadOnlyList<CloudTranscriptionDto> Transcriptions { get; init; } = Array.Empty<CloudTranscriptionDto>();
    public IReadOnlyList<CloudPromptDto> CorrectionPrompts { get; init; } = Array.Empty<CloudPromptDto>();
    public CloudPreferencesDto? Preferences { get; init; }

    public bool ConfirmedBy(CloudSyncPushResponse response) =>
        response.Ok && response.Applied is { } applied && (applied.SkippedCrossTenant ?? 0) == 0;

    public IReadOnlyList<CloudSyncPushRequest> Batches(int limit = 3 * 1024 * 1024)
    {
        var options = CloudSyncClient.JsonOptions;
        var minSize = JsonSerializer.SerializeToUtf8Bytes(new CloudSyncPushRequest(), options).Length;
        var used = minSize;
        var result = new List<CloudSyncPushRequest>();
        var words = new List<CloudVocabularyDto>();
        var texts = new List<CloudTranscriptionDto>();
        var prompts = new List<CloudPromptDto>();
        void Flush(CloudPreferencesDto? prefs = null)
        {
            if (words.Count + texts.Count + prompts.Count == 0 && prefs is null) return;
            result.Add(new CloudSyncPushRequest
            {
                Vocabulary = words, Transcriptions = texts, CorrectionPrompts = prompts, Preferences = prefs
            });
            words = new();
            texts = new();
            prompts = new();
            used = minSize;
        }
        void Reserve<T>(T item, int overhead = 1)
        {
            var size = JsonSerializer.SerializeToUtf8Bytes(item, options).Length + overhead;
            if (size + minSize > limit)
                throw new CloudApiException(CloudApiErrorKind.ValidationError,
                    "Um registro excede o limite de envio. O conteúdo permanece neste computador.");
            if (used + size > limit) Flush();
            used += size;
        }
        foreach (var word in Vocabulary) { Reserve(word); words.Add(word); }
        foreach (var text in Transcriptions.OrderBy(t => t.SourceRecordId is not null)) { Reserve(text); texts.Add(text); }
        foreach (var prompt in CorrectionPrompts) { Reserve(prompt); prompts.Add(prompt); }
        if (Preferences is not null) Reserve(Preferences, 15);
        Flush(Preferences);
        return result;
    }
}

public sealed record CloudSyncPushApplied
{
    public int Vocabulary { get; init; }
    public int Transcriptions { get; init; }
    public int CorrectionPrompts { get; init; }
    public bool Preferences { get; init; }
    public int? SkippedCrossTenant { get; init; }
}

public sealed record CloudSyncPushResponse
{
    public bool Ok { get; init; }
    public string ServerTime { get; init; } = string.Empty;
    public CloudSyncPushApplied Applied { get; init; } = new();
    public Dictionary<string, string>? RekeyedVocabularyIds { get; init; }
}

public enum CloudApiErrorKind
{
    Unauthenticated,
    InvalidCurrentPassword,
    RegistrationClosed,
    InvalidInviteCode,
    ValidationError,
    RateLimited,
    InvalidUrl,
    ServerError,
    NetworkError
}

public sealed class CloudApiException : Exception
{
    public CloudApiErrorKind Kind { get; }
    public int? StatusCode { get; }
    public string? ErrorCode { get; }
    public int? RetryAfterSeconds { get; }

    public CloudApiException(
        CloudApiErrorKind kind,
        string message,
        int? statusCode = null,
        string? errorCode = null,
        int? retryAfterSeconds = null,
        Exception? innerException = null)
        : base(message, innerException)
    {
        Kind = kind;
        StatusCode = statusCode;
        ErrorCode = errorCode;
        RetryAfterSeconds = retryAfterSeconds;
    }
}

public static class CloudTimestamp
{
    public static string Format(DateTimeOffset value) =>
        value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);

    public static DateTimeOffset? ParseOrNull(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        return DateTimeOffset.TryParse(
            raw,
            CultureInfo.InvariantCulture,
            DateTimeStyles.RoundtripKind | DateTimeStyles.AssumeUniversal,
            out var parsed)
            ? parsed
            : null;
    }

    public static DateTimeOffset ParseOrDefault(string? raw, DateTimeOffset fallback) =>
        ParseOrNull(raw) ?? fallback;
}
