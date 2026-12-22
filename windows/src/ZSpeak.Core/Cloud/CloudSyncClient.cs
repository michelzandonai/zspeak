using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ZSpeak.Core.Cloud;

public interface ICloudSyncClient
{
    Task<CloudAuthConfigResponse> GetAuthConfigAsync(string baseUrl, CancellationToken cancellationToken = default);

    Task<CloudAuthResponse> RegisterAsync(
        string baseUrl,
        string name,
        string email,
        string password,
        string? inviteCode = null,
        CancellationToken cancellationToken = default);

    Task<CloudAuthResponse> LoginAsync(
        string baseUrl,
        string email,
        string password,
        CancellationToken cancellationToken = default);

    Task LogoutAsync(string baseUrl, string token, CancellationToken cancellationToken = default);
    Task<CloudMeResponse> MeAsync(string baseUrl, string token, CancellationToken cancellationToken = default);

    Task ChangePasswordAsync(
        string baseUrl,
        string token,
        string currentPassword,
        string newPassword,
        bool revokeOtherSessions,
        CancellationToken cancellationToken = default);

    Task<IReadOnlyList<CloudSessionInfo>> ListSessionsAsync(string baseUrl, string token, CancellationToken cancellationToken = default);
    Task RevokeSessionAsync(string baseUrl, string token, string sessionId, CancellationToken cancellationToken = default);

    Task<CloudSyncPullResponse> PullSyncAsync(
        string baseUrl,
        string token,
        string? cursor = null,
        int limit = 200,
        CancellationToken cancellationToken = default);

    Task<CloudSyncPushResponse> PushSyncAsync(
        string baseUrl,
        string token,
        CloudSyncPushRequest payload,
        CancellationToken cancellationToken = default);
}

/// <summary>
/// Cliente HTTP oficial do Cloud Sync para Windows, alinhado ao contrato do backend:
/// paginação com cursor opaco (`cursor`/`nextCursor`/`hasMore`), `inviteCode` opcional no cadastro
/// e diferenciação entre HTTP 400/422 em `change-password` e HTTP 401 de sessão expirada.
/// </summary>
public sealed class CloudSyncClient : ICloudSyncClient, IDisposable
{
    internal static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private sealed class ErrorPayload
    {
        public string? Error { get; set; }
        public string? Message { get; set; }
        public string? Code { get; set; }
        public Dictionary<string, string>? Fields { get; set; }
    }

    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private readonly string _deviceName;
    private readonly string _appVersion;

    public CloudSyncClient(
        HttpClient? httpClient = null,
        string? deviceName = null,
        string? appVersion = null)
    {
        if (httpClient is not null)
        {
            _http = httpClient;
            _ownsHttpClient = false;
        }
        else
        {
            _http = new HttpClient
            {
                Timeout = TimeSpan.FromSeconds(30)
            };
            _ownsHttpClient = true;
        }

        _deviceName = string.IsNullOrWhiteSpace(deviceName) ? Environment.MachineName : deviceName;
        _appVersion = string.IsNullOrWhiteSpace(appVersion) ? "1.0.113" : appVersion;
    }

    public Task<CloudAuthConfigResponse> GetAuthConfigAsync(string baseUrl, CancellationToken cancellationToken = default)
    {
        var request = CreateRequest(baseUrl, "/api/auth/config", HttpMethod.Get);
        return SendAndDecodeAsync<CloudAuthConfigResponse>(request, isChangePassword: false, cancellationToken);
    }

    public Task<CloudAuthResponse> RegisterAsync(
        string baseUrl,
        string name,
        string email,
        string password,
        string? inviteCode = null,
        CancellationToken cancellationToken = default)
    {
        var cleanInvite = string.IsNullOrWhiteSpace(inviteCode) ? null : inviteCode.Trim();
        var body = new
        {
            name = name.Trim(),
            email = email.Trim(),
            password,
            inviteCode = cleanInvite,
            deviceName = _deviceName,
            devicePlatform = "windows",
            appVersion = _appVersion
        };
        var request = CreateJsonRequest(baseUrl, "/api/auth/register", HttpMethod.Post, body);
        return SendAndDecodeAsync<CloudAuthResponse>(request, isChangePassword: false, cancellationToken);
    }

    public Task<CloudAuthResponse> LoginAsync(
        string baseUrl,
        string email,
        string password,
        CancellationToken cancellationToken = default)
    {
        var body = new
        {
            email = email.Trim(),
            password,
            deviceName = _deviceName,
            devicePlatform = "windows",
            appVersion = _appVersion
        };
        var request = CreateJsonRequest(baseUrl, "/api/auth/login", HttpMethod.Post, body);
        return SendAndDecodeAsync<CloudAuthResponse>(request, isChangePassword: false, cancellationToken);
    }

    public async Task LogoutAsync(string baseUrl, string token, CancellationToken cancellationToken = default)
    {
        var request = CreateRequest(baseUrl, "/api/auth/logout", HttpMethod.Post, token);
        _ = await SendRawAsync(request, isChangePassword: false, cancellationToken).ConfigureAwait(false);
    }

    public Task<CloudMeResponse> MeAsync(string baseUrl, string token, CancellationToken cancellationToken = default)
    {
        var request = CreateRequest(baseUrl, "/api/auth/me", HttpMethod.Get, token);
        return SendAndDecodeAsync<CloudMeResponse>(request, isChangePassword: false, cancellationToken);
    }

    public async Task ChangePasswordAsync(
        string baseUrl,
        string token,
        string currentPassword,
        string newPassword,
        bool revokeOtherSessions,
        CancellationToken cancellationToken = default)
    {
        var body = new
        {
            currentPassword,
            newPassword,
            revokeOtherSessions
        };
        var request = CreateJsonRequest(baseUrl, "/api/auth/change-password", HttpMethod.Post, body, token);
        _ = await SendRawAsync(request, isChangePassword: true, cancellationToken).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<CloudSessionInfo>> ListSessionsAsync(
        string baseUrl,
        string token,
        CancellationToken cancellationToken = default)
    {
        var request = CreateRequest(baseUrl, "/api/auth/sessions", HttpMethod.Get, token);
        var response = await SendAndDecodeAsync<CloudSessionsResponse>(request, isChangePassword: false, cancellationToken)
            .ConfigureAwait(false);
        return response.Sessions;
    }

    public async Task RevokeSessionAsync(
        string baseUrl,
        string token,
        string sessionId,
        CancellationToken cancellationToken = default)
    {
        var request = CreateRequest(
            baseUrl,
            $"/api/auth/sessions/{Uri.EscapeDataString(sessionId)}",
            HttpMethod.Delete,
            token);
        _ = await SendRawAsync(request, isChangePassword: false, cancellationToken).ConfigureAwait(false);
    }

    public Task<CloudSyncPullResponse> PullSyncAsync(
        string baseUrl,
        string token,
        string? cursor = null,
        int limit = 200,
        CancellationToken cancellationToken = default)
    {
        var clampedLimit = Math.Clamp(limit, 1, 500);
        var query = new List<string> { $"limit={clampedLimit}" };
        if (!string.IsNullOrWhiteSpace(cursor))
        {
            query.Insert(0, $"cursor={Uri.EscapeDataString(cursor.Trim())}");
        }

        var path = "/api/sync?" + string.Join('&', query);
        var request = CreateRequest(baseUrl, path, HttpMethod.Get, token);
        return SendAndDecodeAsync<CloudSyncPullResponse>(request, isChangePassword: false, cancellationToken);
    }

    public Task<CloudSyncPushResponse> PushSyncAsync(
        string baseUrl,
        string token,
        CloudSyncPushRequest payload,
        CancellationToken cancellationToken = default)
    {
        var request = CreateJsonRequest(baseUrl, "/api/sync/push", HttpMethod.Post, payload, token);
        return SendAndDecodeAsync<CloudSyncPushResponse>(request, isChangePassword: false, cancellationToken);
    }

    private HttpRequestMessage CreateJsonRequest<T>(
        string baseUrl,
        string pathAndQuery,
        HttpMethod method,
        T body,
        string? token = null)
    {
        var request = CreateRequest(baseUrl, pathAndQuery, method, token);
        var json = JsonSerializer.Serialize(body, JsonOptions);
        request.Content = new StringContent(json, Encoding.UTF8, "application/json");
        return request;
    }

    private static HttpRequestMessage CreateRequest(
        string baseUrl,
        string pathAndQuery,
        HttpMethod method,
        string? token = null)
    {
        var normalized = CloudAccountStore.NormalizeBaseUrl(baseUrl);
        if (!Uri.TryCreate(normalized, UriKind.Absolute, out var baseUri)
            || (baseUri.Scheme != Uri.UriSchemeHttps && baseUri.Scheme != Uri.UriSchemeHttp))
        {
            throw new CloudApiException(CloudApiErrorKind.InvalidUrl, "URL do servidor na nuvem inválida.");
        }

        if (baseUri.Scheme == Uri.UriSchemeHttp && !IsLoopbackHost(baseUri))
        {
            throw new CloudApiException(
                CloudApiErrorKind.InvalidUrl,
                "URL do servidor na nuvem deve usar HTTPS (HTTP permitido apenas para localhost, 127.0.0.1 ou ::1).");
        }

        var fullUri = new Uri(baseUri, pathAndQuery);
        var request = new HttpRequestMessage(method, fullUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (!string.IsNullOrWhiteSpace(token))
        {
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token.Trim());
        }

        return request;
    }

    private static bool IsLoopbackHost(Uri uri)
    {
        var host = uri.DnsSafeHost;
        if (IPAddress.TryParse(host, out var ip))
        {
            return ip.Equals(IPAddress.Loopback) || ip.Equals(IPAddress.IPv6Loopback);
        }

        return string.Equals(host, "localhost", StringComparison.OrdinalIgnoreCase);
    }

    private async Task<T> SendAndDecodeAsync<T>(
        HttpRequestMessage request,
        bool isChangePassword,
        CancellationToken cancellationToken)
    {
        var body = await SendRawAsync(request, isChangePassword, cancellationToken).ConfigureAwait(false);
        try
        {
            return JsonSerializer.Deserialize<T>(body, JsonOptions)
                ?? throw new CloudApiException(CloudApiErrorKind.ServerError, "Resposta vazia do servidor na nuvem.");
        }
        catch (JsonException ex)
        {
            throw new CloudApiException(CloudApiErrorKind.ServerError, "Resposta inválida do servidor na nuvem.", innerException: ex);
        }
    }

    private async Task<string> SendRawAsync(
        HttpRequestMessage request,
        bool isChangePassword,
        CancellationToken cancellationToken)
    {
        using (request)
        {
            HttpResponseMessage response;
            try
            {
                response = await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                throw new CloudApiException(
                    CloudApiErrorKind.NetworkError,
                    $"Sem conexão com a nuvem: {ex.Message}",
                    innerException: ex);
            }

            using (response)
            {
                var raw = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
                if (response.IsSuccessStatusCode)
                {
                    return raw;
                }

                var status = (int)response.StatusCode;
                ErrorPayload? payload = null;
                if (!string.IsNullOrWhiteSpace(raw))
                {
                    try
                    {
                        payload = JsonSerializer.Deserialize<ErrorPayload>(raw, JsonOptions);
                    }
                    catch
                    {
                        // Mantém mensagem HTTP genérica se o erro não for JSON.
                    }
                }

                var code = payload?.Code?.Trim();
                var serverMessage = ExtractMessage(payload) ?? $"Erro HTTP {status}";

                if (status == (int)HttpStatusCode.Unauthorized)
                {
                    throw new CloudApiException(
                        CloudApiErrorKind.Unauthenticated,
                        "Sessão expirada ou inválida. Entre novamente na sua conta.",
                        statusCode: status,
                        errorCode: code);
                }

                if (status == (int)HttpStatusCode.TooManyRequests)
                {
                    int? retryAfter = null;
                    if (response.Headers.RetryAfter?.Delta is { } delta)
                    {
                        retryAfter = Math.Max(1, (int)Math.Ceiling(delta.TotalSeconds));
                    }
                    else if (response.Headers.TryGetValues("Retry-After", out var values)
                        && int.TryParse(values.FirstOrDefault()?.Trim(), out var seconds))
                    {
                        retryAfter = seconds;
                    }

                    var message = retryAfter is { } secs
                        ? $"Muitas tentativas. Aguarde {secs}s."
                        : "Muitas tentativas. Aguarde antes de tentar novamente.";
                    throw new CloudApiException(
                        CloudApiErrorKind.RateLimited,
                        message,
                        statusCode: status,
                        errorCode: code,
                        retryAfterSeconds: retryAfter);
                }

                // HTTP 400/422 em change-password indica senha atual incorreta ou nova senha fraca,
                // NUNCA sessão expirada.
                if (string.Equals(code, "INVALID_CURRENT_PASSWORD", StringComparison.OrdinalIgnoreCase)
                    || (isChangePassword && status == (int)HttpStatusCode.BadRequest))
                {
                    throw new CloudApiException(
                        CloudApiErrorKind.InvalidCurrentPassword,
                        serverMessage,
                        statusCode: status,
                        errorCode: code ?? "INVALID_CURRENT_PASSWORD");
                }

                if (status == (int)HttpStatusCode.Forbidden)
                {
                    if (string.Equals(code, "REGISTRATION_CLOSED", StringComparison.OrdinalIgnoreCase))
                    {
                        throw new CloudApiException(
                            CloudApiErrorKind.RegistrationClosed,
                            serverMessage,
                            statusCode: status,
                            errorCode: code);
                    }

                    if (string.Equals(code, "INVALID_INVITE_CODE", StringComparison.OrdinalIgnoreCase))
                    {
                        throw new CloudApiException(
                            CloudApiErrorKind.InvalidInviteCode,
                            serverMessage,
                            statusCode: status,
                            errorCode: code);
                    }
                }

                if (status is (int)HttpStatusCode.BadRequest or 422)
                {
                    throw new CloudApiException(
                        CloudApiErrorKind.ValidationError,
                        serverMessage,
                        statusCode: status,
                        errorCode: code);
                }

                throw new CloudApiException(
                    CloudApiErrorKind.ServerError,
                    serverMessage,
                    statusCode: status,
                    errorCode: code);
            }
        }
    }

    private static string? ExtractMessage(ErrorPayload? payload)
    {
        if (payload is null)
        {
            return null;
        }

        if (payload.Fields is { Count: > 0 })
        {
            var firstField = payload.Fields.Values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
            if (!string.IsNullOrWhiteSpace(firstField))
            {
                return firstField;
            }
        }

        if (!string.IsNullOrWhiteSpace(payload.Message))
        {
            return payload.Message;
        }

        return string.IsNullOrWhiteSpace(payload.Error) ? null : payload.Error;
    }

    public void Dispose()
    {
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
    }
}
