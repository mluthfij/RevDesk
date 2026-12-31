using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TabMon.Core;

/// <summary>
/// A fixed <c>wss://</c> address (the RevDesk relay Worker on workers.dev, see <c>cloudflare-relay/</c>)
/// in front of the Quick Tunnel, whose trycloudflare.com hostname changes every time the host starts.
/// The host registers each new hostname with the relay and shows the relay's address instead, so the
/// tablet's saved URL keeps working across host restarts and on/off toggles.
///
/// Read from <c>%APPDATA%\RevDesk\tunnel-relay.json</c> (or legacy <c>%APPDATA%\TabMon\tunnel-relay.json</c>).
/// </summary>
public sealed record TunnelRelayConfig(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token)
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    public static string DefaultPath() => CandidatePaths()[0];

    public static IReadOnlyList<string> CandidatePaths()
    {
        var baseDir = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (string.IsNullOrEmpty(baseDir))
        {
            baseDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config");
        }
        return
        [
            Path.Combine(baseDir, "RevDesk", "tunnel-relay.json"),
            Path.Combine(baseDir, "TabMon", "tunnel-relay.json"),
        ];
    }

    /// <summary>Loads the first valid relay config from the specified path or default candidate paths.</summary>
    public static TunnelRelayConfig? Load(string? path = null)
    {
        if (path is not null)
        {
            return File.Exists(path) ? Decode(File.ReadAllText(path)) : null;
        }
        foreach (var candidate in CandidatePaths())
        {
            try
            {
                if (File.Exists(candidate) && Decode(File.ReadAllText(candidate)) is { } config)
                {
                    return config;
                }
            }
            catch (IOException)
            {
            }
            catch (UnauthorizedAccessException)
            {
            }
        }
        return null;
    }

    /// <summary>Returns null when JSON is invalid, URL is not wss://, or token is shorter than 32 chars.</summary>
    public static TunnelRelayConfig? Decode(string json)
    {
        try
        {
            var config = JsonSerializer.Deserialize<TunnelRelayConfig>(json, JsonOptions);
            if (config is null || string.IsNullOrWhiteSpace(config.Url) || string.IsNullOrWhiteSpace(config.Token))
            {
                return null;
            }
            var endpoint = TunnelConfig.ParseTunnelUrl(config.Url);
            if (endpoint is null || !endpoint.Secure || config.Token.Length < 32) return null;
            return new TunnelRelayConfig(endpoint.UrlString, config.Token);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>The hostname of a Quick Tunnel <c>wss://&lt;name&gt;.trycloudflare.com</c> URL; null otherwise.</summary>
    public static string? QuickTunnelHost(string url)
    {
        var endpoint = TunnelConfig.ParseTunnelUrl(url);
        if (endpoint is null || !endpoint.Secure) return null;
        var host = endpoint.Host.ToLowerInvariant();
        if (!host.EndsWith(".trycloudflare.com", StringComparison.Ordinal) || host == "api.trycloudflare.com")
        {
            return null;
        }
        return TunnelConfig.ParseQuickTunnelUrl($"https://{host}") == $"wss://{host}" ? host : null;
    }

    /// <summary>Builds <c>POST https://&lt;relay&gt;/_revdesk/register</c> with <c>{"host": "&lt;name&gt;.trycloudflare.com"}</c>.</summary>
    public HttpRequestMessage? BuildRegisterRequest(string quickTunnelUrl)
    {
        var host = QuickTunnelHost(quickTunnelUrl);
        var endpoint = TunnelConfig.ParseTunnelUrl(Url);
        if (host is null || endpoint is null || !endpoint.Secure) return null;

        var builder = new UriBuilder("https", endpoint.Host, endpoint.Port == 443 ? -1 : endpoint.Port, "/_revdesk/register");
        var body = JsonSerializer.Serialize(new RegisterPayload(host));
        var request = new HttpRequestMessage(HttpMethod.Post, builder.Uri)
        {
            Content = new StringContent(body, Encoding.UTF8, "application/json"),
        };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
        return request;
    }

    private sealed record RegisterPayload([property: JsonPropertyName("host")] string Host);
}
