using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using ZSpeak.Core.Cloud;

namespace ZSpeak.Platform.Security;

/// <summary>
/// Armazena o token Bearer do Cloud Sync criptografado via DPAPI nativo do Windows
/// (CryptProtectData/CryptUnprotectData vinculado à conta do usuário atual), sem dependências externas.
/// </summary>
public sealed class DpapiCloudTokenStorage : ICloudTokenStorage
{
    private const uint CryptProtectUiForbidden = 0x01;
    private readonly string _path;
    private readonly object _lock = new();

    public DpapiCloudTokenStorage(string? rootDirectory = null)
    {
        var root = rootDirectory ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "zspeak");
        _path = Path.Combine(root, "cloud-token.dpapi");
    }

    public string? ReadToken()
    {
        lock (_lock)
        {
            if (!File.Exists(_path))
            {
                return null;
            }

            try
            {
                var protectedBytes = File.ReadAllBytes(_path);
                if (protectedBytes.Length == 0)
                {
                    return null;
                }

                var plain = Unprotect(protectedBytes);
                var token = Encoding.UTF8.GetString(plain).Trim();
                return token.Length == 0 ? null : token;
            }
            catch
            {
                return null;
            }
        }
    }

    public void SaveToken(string token)
    {
        lock (_lock)
        {
            var dir = Path.GetDirectoryName(_path);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            var protectedBytes = Protect(Encoding.UTF8.GetBytes(token));
            var tmp = _path + ".tmp";
            File.WriteAllBytes(tmp, protectedBytes);
            File.Move(tmp, _path, overwrite: true);
        }
    }

    public void ClearToken()
    {
        lock (_lock)
        {
            if (File.Exists(_path))
            {
                File.Delete(_path);
            }
        }
    }

    private static byte[] Protect(byte[] plain)
    {
        var inputHandle = GCHandle.Alloc(plain, GCHandleType.Pinned);
        var outputBlob = default(DataBlob);
        try
        {
            var inputBlob = new DataBlob
            {
                Size = plain.Length,
                Data = inputHandle.AddrOfPinnedObject()
            };

            if (!CryptProtectData(ref inputBlob, "zspeak-cloud-token", nint.Zero, nint.Zero, nint.Zero, CryptProtectUiForbidden, out outputBlob))
            {
                throw new InvalidOperationException($"Falha ao proteger token com DPAPI (erro {Marshal.GetLastWin32Error()}).");
            }

            var result = new byte[outputBlob.Size];
            Marshal.Copy(outputBlob.Data, result, 0, outputBlob.Size);
            return result;
        }
        finally
        {
            if (outputBlob.Data != nint.Zero)
            {
                LocalFree(outputBlob.Data);
            }
            if (inputHandle.IsAllocated)
            {
                inputHandle.Free();
            }
        }
    }

    private static byte[] Unprotect(byte[] encrypted)
    {
        var inputHandle = GCHandle.Alloc(encrypted, GCHandleType.Pinned);
        var outputBlob = default(DataBlob);
        try
        {
            var inputBlob = new DataBlob
            {
                Size = encrypted.Length,
                Data = inputHandle.AddrOfPinnedObject()
            };

            if (!CryptUnprotectData(ref inputBlob, nint.Zero, nint.Zero, nint.Zero, nint.Zero, CryptProtectUiForbidden, out outputBlob))
            {
                throw new InvalidOperationException($"Falha ao descriptografar token com DPAPI (erro {Marshal.GetLastWin32Error()}).");
            }

            var result = new byte[outputBlob.Size];
            Marshal.Copy(outputBlob.Data, result, 0, outputBlob.Size);
            return result;
        }
        finally
        {
            if (outputBlob.Data != nint.Zero)
            {
                LocalFree(outputBlob.Data);
            }
            if (inputHandle.IsAllocated)
            {
                inputHandle.Free();
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public int Size;
        public nint Data;
    }

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptProtectData(
        ref DataBlob dataIn,
        string? dataDescription,
        nint optionalEntropy,
        nint reserved,
        nint promptStruct,
        uint flags,
        out DataBlob dataOut);

    [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CryptUnprotectData(
        ref DataBlob dataIn,
        nint descriptionOut,
        nint optionalEntropy,
        nint reserved,
        nint promptStruct,
        uint flags,
        out DataBlob dataOut);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern nint LocalFree(nint handle);
}
