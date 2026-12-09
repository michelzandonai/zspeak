namespace ZSpeak.Core.Asr;

/// <summary>
/// Abstração de transcrição local usada por fluxos de gravação e re-transcrição.
/// </summary>
public interface ITranscriber
{
    TranscriptionResult Transcribe(float[] samples, int sampleRate = 16_000);
    TranscriptionResult TranscribeWave(string path);
}
