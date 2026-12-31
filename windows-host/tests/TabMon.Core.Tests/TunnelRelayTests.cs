using System.Net.Http;
using TabMon.Core;
using Xunit;

namespace TabMon.Core.Tests;

public sealed class TunnelRelayTests
{
    private static readonly string Token = new('a', 64);

    [Fact]
    public void DecodeRequiresWssAndLongToken()
    {
        var good = TunnelRelayConfig.Decode($$"""{"url":"wss://revdesk-relay-1a2b.me.workers.dev","token":"{{Token}}","worker":"x"}""");
        Assert.NotNull(good);
        Assert.Equal("wss://revdesk-relay-1a2b.me.workers.dev/", good.Url);
        Assert.Equal(Token, good.Token);

        Assert.Null(TunnelRelayConfig.Decode($$"""{"url":"ws://example.com","token":"{{Token}}"}"""));
        Assert.Null(TunnelRelayConfig.Decode($$"""{"url":"ws://127.0.0.1:9","token":"{{Token}}"}"""));
        Assert.Null(TunnelRelayConfig.Decode("""{"url":"wss://r.workers.dev","token":"short"}"""));
        Assert.Null(TunnelRelayConfig.Decode("not json"));
    }

    [Fact]
    public void QuickTunnelHostAcceptsOnlyTryCloudflareSubdomains()
    {
        Assert.Equal("brave-cat-12.trycloudflare.com", TunnelRelayConfig.QuickTunnelHost("wss://Brave-Cat-12.trycloudflare.com"));
        Assert.Null(TunnelRelayConfig.QuickTunnelHost("wss://api.trycloudflare.com"));
        Assert.Null(TunnelRelayConfig.QuickTunnelHost("wss://revdesk.example.com"));
        Assert.Null(TunnelRelayConfig.QuickTunnelHost("wss://evil.trycloudflare.com.example.com"));
        Assert.Null(TunnelRelayConfig.QuickTunnelHost("Named Tunnel active"));
    }

    [Fact]
    public async Task BuildRegisterRequestTargetsRevDeskEndpoint()
    {
        var relay = new TunnelRelayConfig("wss://revdesk-relay-1a2b.me.workers.dev/", Token);
        using var request = relay.BuildRegisterRequest("wss://brave-cat-12.trycloudflare.com");
        Assert.NotNull(request);
        Assert.Equal(HttpMethod.Post, request.Method);
        Assert.Equal("https://revdesk-relay-1a2b.me.workers.dev/_revdesk/register", request.RequestUri?.ToString());
        Assert.Equal("Bearer", request.Headers.Authorization?.Scheme);
        Assert.Equal(Token, request.Headers.Authorization?.Parameter);
        var body = await request.Content!.ReadAsStringAsync(TestContext.Current.CancellationToken);
        Assert.Contains("\"host\":\"brave-cat-12.trycloudflare.com\"", body, StringComparison.Ordinal);
        Assert.Null(relay.BuildRegisterRequest("wss://revdesk.example.com"));
    }
}
