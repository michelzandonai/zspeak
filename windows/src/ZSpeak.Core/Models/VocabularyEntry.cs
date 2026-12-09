using System.Text.Json;
using System.Text.Json.Serialization;

namespace ZSpeak.Core.Models;

/// <summary>
/// Contexto em que uma entrada de vocabulário participa das substituições.
/// </summary>
[JsonConverter(typeof(VocabularyEntryContextJsonConverter))]
public enum VocabularyEntryContext
{
    /// <summary>
    /// Participa em qualquer aplicativo.
    /// </summary>
    Global,

    /// <summary>
    /// Participa apenas quando o aplicativo em foco é de desenvolvimento (IDE/terminal/IA).
    /// </summary>
    Dev
}

public sealed class VocabularyEntryContextJsonConverter : JsonConverter<VocabularyEntryContext>
{
    public override VocabularyEntryContext Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String)
        {
            var raw = reader.GetString()?.Trim();
            if (string.Equals(raw, "dev", StringComparison.OrdinalIgnoreCase))
            {
                return VocabularyEntryContext.Dev;
            }
        }
        else if (reader.TokenType == JsonTokenType.Number && reader.TryGetInt32(out var numeric) && numeric == 1)
        {
            return VocabularyEntryContext.Dev;
        }

        return VocabularyEntryContext.Global;
    }

    public override void Write(Utf8JsonWriter writer, VocabularyEntryContext value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value == VocabularyEntryContext.Dev ? "dev" : "global");
}

/// <summary>
/// Entrada de vocabulário com suporte a aliases, contexto e metadados de sincronização.
/// </summary>
public sealed record VocabularyEntry
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public string Term { get; init; } = string.Empty;
    public IReadOnlyList<string> Aliases { get; init; } = Array.Empty<string>();
    public double Weight { get; init; } = 10.0;
    public bool IsEnabled { get; init; } = true;
    public VocabularyEntryContext Context { get; init; } = VocabularyEntryContext.Global;
    public DateTimeOffset CreatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset UpdatedAt { get; init; } = DateTimeOffset.UtcNow;
    public DateTimeOffset? DeletedAt { get; init; }

    [JsonIgnore]
    public string ContextLabel => Context == VocabularyEntryContext.Dev ? "Apps de dev" : "Global";

    [JsonIgnore]
    public string AliasesSummary => Aliases.Count == 0
        ? "Sem aliases"
        : $"Aliases: {string.Join(", ", Aliases)}";

    [JsonIgnore]
    public string SummaryLine => Aliases.Count == 0
        ? $"{ContextLabel} · {(IsEnabled ? "Ativo" : "Desativado")}"
        : $"{ContextLabel} · {(IsEnabled ? "Ativo" : "Desativado")} · {AliasesSummary}";
}
