using System.Text;
using System.Text.Json;

namespace ZSpeak.Core.Cloud;

/// <summary>
/// Abstração para persistência segura do token Bearer de Cloud Sync.
/// No Windows desktop, a implementação de plataforma usa DPAPI (CryptProtectData).
/// </summary>
public interface ICloudTokenStorage
{
    string? ReadToken();
    void SaveToken(string token);
    void ClearToken();
}

public sealed class InMemoryCloudTokenStorage : ICloudTokenStorage
{
    private readonly object _lock = new();
    private string? _token;

    public InMemoryCloudTokenStorage(string? initialToken = null)
    {
        _token = initialToken;
    }

    public string? ReadToken()
    {
        lock (_lock) return _token;
    }

    public void SaveToken(string token)
    {
        lock (_lock) _token = token;
    }

    public void ClearToken()
    {
        lock (_lock) _token = null;
    }
}

/// <summary>
/// Fallback cross-platform (testes/CLI) que grava o token no diretório local do usuário.
/// </summary>
public sealed class FileCloudTokenStorage : ICloudTokenStorage
{
    private readonly string _path;
    private readonly object _lock = new();

    public FileCloudTokenStorage(string rootDirectory)
    {
        _path = Path.Combine(rootDirectory, "cloud-token.dat");
    }

    public string? ReadToken()
    {
        lock (_lock)
        {
            if (!File.Exists(_path)) return null;
            try
            {
                var bytes = Convert.FromBase64String(File.ReadAllText(_path, Encoding.UTF8).Trim());
                var token = Encoding.UTF8.GetString(bytes).Trim();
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
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var encoded = Convert.ToBase64String(Encoding.UTF8.GetBytes(token));
            var tmp = _path + ".tmp";
            File.WriteAllText(tmp, encoded, Encoding.UTF8);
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
}

public sealed class CloudAccountState
{
    public string BaseUrl { get; set; } = CloudAccountStore.DefaultBaseUrl;
    public CloudUserProfile? User { get; set; }
    public string? LastSyncCursor { get; set; }
    public string? LastSyncAt { get; set; }
    public string? LastSyncedUserId { get; set; }
    public bool SessionExpired { get; set; }
    public bool PreferencesDirty { get; set; }
    public DateTimeOffset? PreferencesUpdatedAt { get; set; }
}

/// <summary>
/// Persiste metadados de conta, cursor paginado de sincronização e flags locais em disco.
/// </summary>
public sealed class CloudAccountStore
{
    public const string DefaultBaseUrl = "https://zspeak.barberon.zandonais.com:8444";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private readonly string _root;
    private readonly string _statePath;
    private readonly ICloudTokenStorage _tokenStorage;
    private readonly object _lock = new();
    private CloudAccountState _state;

    public CloudAccountStore(string? root = null, ICloudTokenStorage? tokenStorage = null)
    {
        _root = root ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "zspeak");
        _statePath = Path.Combine(_root, "cloud-account.json");
        _tokenStorage = tokenStorage ?? new FileCloudTokenStorage(_root);
        _state = LoadState();
    }

    public string RootDirectory => _root;

    public string BaseUrl
    {
        get { lock (_lock) return string.IsNullOrWhiteSpace(_state.BaseUrl) ? DefaultBaseUrl : _state.BaseUrl; }
        set
        {
            lock (_lock)
            {
                var cleaned = NormalizeBaseUrl(value);
                _state.BaseUrl = cleaned.Length == 0 ? DefaultBaseUrl : cleaned;
                SaveStateUnlocked();
            }
        }
    }

    public string? Token => _tokenStorage.ReadToken();

    public CloudUserProfile? CurrentUser
    {
        get { lock (_lock) return _state.User; }
        set
        {
            lock (_lock)
            {
                _state.User = value;
                SaveStateUnlocked();
            }
        }
    }

    public string? LastSyncCursor
    {
        get { lock (_lock) return _state.LastSyncCursor; }
        set
        {
            lock (_lock)
            {
                _state.LastSyncCursor = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
                SaveStateUnlocked();
            }
        }
    }

    public string? LastSyncAt
    {
        get { lock (_lock) return _state.LastSyncAt; }
        set
        {
            lock (_lock)
            {
                _state.LastSyncAt = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
                SaveStateUnlocked();
            }
        }
    }

    public string? LastSyncedUserId
    {
        get { lock (_lock) return _state.LastSyncedUserId; }
        set
        {
            lock (_lock)
            {
                _state.LastSyncedUserId = string.IsNullOrWhiteSpace(value) ? null : value.Trim();
                SaveStateUnlocked();
            }
        }
    }

    public bool SessionExpired
    {
        get { lock (_lock) return _state.SessionExpired; }
        set
        {
            lock (_lock)
            {
                _state.SessionExpired = value;
                SaveStateUnlocked();
            }
        }
    }

    public bool PreferencesDirty
    {
        get { lock (_lock) return _state.PreferencesDirty; }
    }

    public DateTimeOffset? PreferencesUpdatedAt
    {
        get { lock (_lock) return _state.PreferencesUpdatedAt; }
    }

    public void MarkPreferencesDirty(DateTimeOffset? timestamp = null)
    {
        lock (_lock)
        {
            _state.PreferencesDirty = true;
            _state.PreferencesUpdatedAt = timestamp ?? DateTimeOffset.UtcNow;
            SaveStateUnlocked();
        }
    }

    public void ClearPreferencesDirty(DateTimeOffset? syncedUpTo = null)
    {
        lock (_lock)
        {
            if (syncedUpTo is null
                || _state.PreferencesUpdatedAt is null
                || _state.PreferencesUpdatedAt <= syncedUpTo)
            {
                _state.PreferencesDirty = false;
                SaveStateUnlocked();
            }
        }
    }

    public void SaveAuthSession(string token, CloudUserProfile user)
    {
        _tokenStorage.SaveToken(token);
        lock (_lock)
        {
            _state.User = user;
            _state.SessionExpired = false;
            SaveStateUnlocked();
        }
    }

    /// <summary>
    /// Marca sessão como expirada (HTTP 401): remove apenas o token inválido,
    /// preservando perfil/cursor/dados locais para retomada após re-login.
    /// </summary>
    public void MarkSessionExpired()
    {
        _tokenStorage.ClearToken();
        lock (_lock)
        {
            _state.SessionExpired = true;
            SaveStateUnlocked();
        }
    }

    /// <summary>
    /// Limpa completamente a sessão (usado apenas em logout explícito).
    /// </summary>
    public void ClearSession()
    {
        _tokenStorage.ClearToken();
        lock (_lock)
        {
            _state.User = null;
            _state.LastSyncCursor = null;
            _state.LastSyncAt = null;
            _state.LastSyncedUserId = null;
            _state.SessionExpired = false;
            _state.PreferencesDirty = false;
            _state.PreferencesUpdatedAt = null;
            SaveStateUnlocked();
        }
    }

    public static string NormalizeBaseUrl(string? raw)
    {
        var cleaned = raw?.Trim() ?? string.Empty;
        while (cleaned.EndsWith('/'))
        {
            cleaned = cleaned[..^1];
        }
        return cleaned;
    }

    private CloudAccountState LoadState()
    {
        if (!File.Exists(_statePath))
        {
            return new CloudAccountState();
        }

        try
        {
            var json = File.ReadAllText(_statePath, Encoding.UTF8);
            return JsonSerializer.Deserialize<CloudAccountState>(json, JsonOptions) ?? new CloudAccountState();
        }
        catch
        {
            return new CloudAccountState();
        }
    }

    private void SaveStateUnlocked()
    {
        Directory.CreateDirectory(_root);
        var tmp = _statePath + ".tmp";
        var json = JsonSerializer.Serialize(_state, JsonOptions);
        File.WriteAllText(tmp, json, Encoding.UTF8);
        File.Move(tmp, _statePath, overwrite: true);
    }
}
