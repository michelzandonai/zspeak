using System.Runtime.InteropServices;
using ZSpeak.Core.Text;

namespace ZSpeak.Core.Tests;

public sealed class TranscriptionDeliveryTests
{
    [Theory]
    [InlineData(true, true)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(false, false)]
    public async Task EntregaEHistoricoSaoIndependentes(bool clipboardOk, bool diskOk)
    {
        var steps = new List<string>();
        var result = await TranscriptionDelivery.RunAsync(
            () =>
            {
                steps.Add("copiar");
                if (!clipboardOk) throw new ExternalException("Área ocupada");
                return Task.FromResult(ClipboardDelivery.Copied);
            },
            () =>
            {
                steps.Add("salvar");
                return diskOk ? Task.CompletedTask : Task.FromException(new IOException("Disco cheio"));
            });

        Assert.Equal(new[] { "copiar", "salvar" }, steps);
        Assert.Equal(clipboardOk ? ClipboardDelivery.Copied : ClipboardDelivery.Failed, result.Clipboard);
        Assert.Equal(diskOk, result.HistorySaved);
        Assert.Equal(!clipboardOk && !diskOk, result.NeedsRecovery);
        Assert.Equal(!clipboardOk || !diskOk, result.HasWarning);
    }

    [Theory]
    [InlineData(ClipboardDelivery.PasteRequested, false)]
    [InlineData(ClipboardDelivery.PasteUnavailable, true)]
    public async Task DiferenciaAtalhoEnviadoDeColagemManual(ClipboardDelivery state, bool warning)
    {
        var result = await TranscriptionDelivery.RunAsync(() => Task.FromResult(state), () => Task.CompletedTask);
        Assert.Equal(state, result.Clipboard);
        Assert.Equal(warning, result.HasWarning);
        Assert.False(result.NeedsRecovery);
    }
}
