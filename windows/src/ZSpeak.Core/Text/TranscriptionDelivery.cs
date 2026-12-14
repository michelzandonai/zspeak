namespace ZSpeak.Core.Text;

public enum ClipboardDelivery
{
    Failed,
    Copied,
    PasteRequested,
    PasteUnavailable,
}

public readonly record struct TranscriptionDeliveryResult(ClipboardDelivery Clipboard, bool HistorySaved)
{
    public bool NeedsRecovery => Clipboard == ClipboardDelivery.Failed && !HistorySaved;
    public bool HasWarning => !HistorySaved || Clipboard is ClipboardDelivery.Failed or ClipboardDelivery.PasteUnavailable;
}

public static class TranscriptionDelivery
{
    // Entrega antes de gravar o WAV para não atrasar o app de destino. Uma
    // falha em uma saída não deve impedir a tentativa de usar a outra.
    public static async Task<TranscriptionDeliveryResult> RunAsync(
        Func<Task<ClipboardDelivery>> deliver,
        Func<Task> saveHistory)
    {
        ClipboardDelivery clipboard;
        try
        {
            clipboard = await deliver();
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            clipboard = ClipboardDelivery.Failed;
        }

        try
        {
            await saveHistory();
            return new TranscriptionDeliveryResult(clipboard, HistorySaved: true);
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            return new TranscriptionDeliveryResult(clipboard, HistorySaved: false);
        }
    }
}
