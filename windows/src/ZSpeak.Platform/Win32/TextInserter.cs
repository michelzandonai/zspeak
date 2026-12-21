using System.Runtime.InteropServices;
using System.Text;
using System.Windows;

namespace ZSpeak.Platform.Win32;

public sealed record PasteResult(bool FocusRestored, bool InputSent);

public static class TextInserter
{
    private const uint InputKeyboard = 1;
    private const uint KeyUp = 0x0002;
    private const ushort VkControl = 0x11;
    private const ushort VkV = 0x56;

    public static nint CaptureForegroundWindow() => GetForegroundWindow();

    public static string GetWindowTitle(nint window)
    {
        if (window == 0) return "Aplicativo em foco";
        var length = GetWindowTextLength(window);
        if (length <= 0) return "Aplicativo em foco";
        var builder = new StringBuilder(length + 1);
        return GetWindowText(window, builder, builder.Capacity) > 0 ? builder.ToString() : "Aplicativo em foco";
    }

    /// <summary>
    /// Retorna o nome do processo dono da janela em foco (sem .exe), usado para detectar contexto .dev.
    /// </summary>
    public static string? GetProcessName(nint window)
    {
        if (window == 0) return null;
        try
        {
            _ = GetWindowThreadProcessId(window, out var processId);
            if (processId == 0) return null;
            using var process = System.Diagnostics.Process.GetProcessById((int)processId);
            return process.ProcessName;
        }
        catch
        {
            return null;
        }
    }

    public static async Task<PasteResult> CopyAndPasteAsync(
        string text,
        nint targetWindow,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return new PasteResult(false, false);
        }

        var snapshot = await CaptureClipboardSnapshotAsync(cancellationToken);
        await SetClipboardAsync(text, cancellationToken);
        var focused = RestoreForeground(targetWindow);
        if (!focused)
        {
            return new PasteResult(false, false);
        }

        await Task.Delay(80, cancellationToken);
        var inputs = new[]
        {
            Key(VkControl, 0),
            Key(VkV, 0),
            Key(VkV, KeyUp),
            Key(VkControl, KeyUp)
        };
        var sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<Input>()) == inputs.Length;
        if (sent && snapshot is not null)
        {
            // Aguarda o aplicativo em foco consumir o Ctrl+V antes de restaurar o conteúdo anterior.
            try
            {
                await Task.Delay(150, cancellationToken);
                await RestoreClipboardSnapshotAsync(snapshot, cancellationToken);
            }
            catch (OperationCanceledException)
            {
                // Não interrompe o fluxo de entrega caso o app seja encerrado após o Ctrl+V.
            }
        }
        return new PasteResult(focused, sent);
    }

    public static async Task CopyAsync(string text, CancellationToken cancellationToken = default)
    {
        if (!string.IsNullOrWhiteSpace(text))
        {
            await SetClipboardAsync(text, cancellationToken);
        }
    }

    private static async Task<DataObject?> CaptureClipboardSnapshotAsync(CancellationToken cancellationToken)
    {
        for (var attempt = 1; attempt <= 3; attempt++)
        {
            try
            {
                var current = Clipboard.GetDataObject();
                if (current is null) return null;
                var clone = new DataObject();
                var capturedAny = false;
                foreach (var format in current.GetFormats(autoConvert: false))
                {
                    try
                    {
                        var data = current.GetData(format, autoConvert: false);
                        if (data is not null)
                        {
                            clone.SetData(format, data, autoConvert: false);
                            capturedAny = true;
                        }
                    }
                    catch
                    {
                        // Ignora formatos proprietários ou bloqueados individualmente pelo processo origem.
                    }
                }
                return capturedAny ? clone : null;
            }
            catch (ExternalException) when (attempt < 3)
            {
                await Task.Delay(25 * attempt, cancellationToken);
            }
            catch
            {
                return null;
            }
        }
        return null;
    }

    private static async Task RestoreClipboardSnapshotAsync(DataObject snapshot, CancellationToken cancellationToken)
    {
        for (var attempt = 1; attempt <= 3; attempt++)
        {
            try
            {
                Clipboard.SetDataObject(snapshot, copy: true);
                return;
            }
            catch (ExternalException) when (attempt < 3)
            {
                await Task.Delay(40 * attempt, cancellationToken);
            }
            catch
            {
                // Tolerante a lock/falha Win32 para nunca derrubar uma transcrição já entregue.
                return;
            }
        }
    }

    private static async Task SetClipboardAsync(string text, CancellationToken cancellationToken)
    {
        for (var attempt = 1; ; attempt++)
        {
            try
            {
                Clipboard.SetText(text, TextDataFormat.UnicodeText);
                return;
            }
            catch (ExternalException) when (attempt < 6)
            {
                await Task.Delay(40 * attempt, cancellationToken);
            }
        }
    }

    private static Input Key(ushort key, uint flags) => new()
    {
        Type = InputKeyboard,
        Union = new InputUnion { Keyboard = new KeyboardInput { VirtualKey = key, Flags = flags } }
    };

    private static bool RestoreForeground(nint targetWindow)
    {
        if (targetWindow == 0 || !IsWindow(targetWindow))
        {
            return false;
        }

        var targetThread = GetWindowThreadProcessId(targetWindow, out _);
        var foreground = GetForegroundWindow();
        var foregroundThread = foreground == 0 ? 0 : GetWindowThreadProcessId(foreground, out _);
        var currentThread = GetCurrentThreadId();
        try
        {
            if (foregroundThread != 0 && foregroundThread != currentThread)
            {
                AttachThreadInput(currentThread, foregroundThread, true);
            }
            if (targetThread != 0 && targetThread != currentThread && targetThread != foregroundThread)
            {
                AttachThreadInput(currentThread, targetThread, true);
            }

            ShowWindowAsync(targetWindow, 9); // SW_RESTORE
            BringWindowToTop(targetWindow);
            SetForegroundWindow(targetWindow);
            return GetForegroundWindow() == targetWindow;
        }
        finally
        {
            if (targetThread != 0 && targetThread != currentThread && targetThread != foregroundThread)
            {
                AttachThreadInput(currentThread, targetThread, false);
            }
            if (foregroundThread != 0 && foregroundThread != currentThread)
            {
                AttachThreadInput(currentThread, foregroundThread, false);
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint Type;
        public InputUnion Union;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public KeyboardInput Keyboard;
        [FieldOffset(0)] public MouseInput Mouse;
        [FieldOffset(0)] public HardwareInput Hardware;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardInput
    {
        public ushort VirtualKey;
        public ushort ScanCode;
        public uint Flags;
        public uint Time;
        public nint ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int X, Y;
        public uint MouseData, Flags, Time;
        public nint ExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct HardwareInput
    {
        public uint Message;
        public ushort ParamLow, ParamHigh;
    }

    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(nint hwnd, StringBuilder text, int maximum);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowTextLength(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindow(nint hwnd);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(nint hwnd, out uint processId);

    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    private static extern bool AttachThreadInput(uint attach, uint attachTo, bool value);

    [DllImport("user32.dll")]
    private static extern bool BringWindowToTop(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool ShowWindowAsync(nint hwnd, int command);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint count, Input[] inputs, int size);
}
