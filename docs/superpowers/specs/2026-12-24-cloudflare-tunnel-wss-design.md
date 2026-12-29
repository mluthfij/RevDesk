# System Design: Cloudflare Tunnel Mode (`WSS :443`) RevDesk

Date: 2026-12-24
Status: Implemented (2026-12-24), awaiting `cloudflared` installation and field testing at `STARBUCKS WIFI`
Relation: Equipment [2026-12-23-sm-t285-second-monitor.md](2026-12-23-sm-t285-second-monitor-design.md), [2026-12-24-audio-streaming-design.md](2026-12-24-audio-streaming-design.md), and [2026-12-24-remote-cross-network-design.md](2026-12-24-remote-cross-network-design.md)
Device Target:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25, `armeabi-v7a`, RAM 1.5 GB)

---

## 1. Destination, Context & Approved Decisions

Let **RevDesk** work on public or restricted Wi-Fi that blocks VPN and UDP. On `STARBUCKS WIFI`, field testing found that UDP `9993`, ICMP `ping` and direct connections to the ZeroTier root server at `84.17.53.155` were blocked. TCP `443` to Cloudflare was available, and the SM-T285 supported TLS 1.2 and modern root CAs such as `ISRG Root X1`, GlobalSign, DigiCert and GTS.

**Approved decision:**
- **Additional transports `wss://` on TCP port `443`** using **Cloudflare Tunnel (`cloudflared`)** at no cost. It requires neither a VPS nor a VPN app on the SM-T285.
- **Supports two tunnel cloudflare modes** through one same local listener:
  1. **Quiick Tunnel (`trycloudflare.com`) ** Without domain/Account Cloudflare; URL changes every start.
  2. **Named Tunnel (own domain)** — Fixed URL (`wss://revdesk.domainanda.com`) to be kept on tablet-saved Hot.
- **`cloudflared` automatically managed by `RevDesk.app` and CLI** (if binary is installed on Mac), including capturing Quick Tunnel URLs and stopping child processes when host stops. User can also keep running `cloudflared` manually with `--tunnel-url`.
- **Approach A:** webSocket listener special in **`127.0.0.1:<wsPort>`** using `NWProtocolWebSocket` the macOS `Network.framework` API, and `WebSocketStream.java` in pure Java (a minimal RFC 6455 implementation) on Android. **Zero new third party dependency** both Swift and Java; APK remains light and `build.sh` still no Gradle.
- **Mode LAN (`TCP 47910` + `UDP`) and ZeroTier mode not changed** and it remains the lowest potential main line on the network that allows it.

---

## 2. Architecture & Component

```text
LAN / ZeroTier (statless)
  SM-T285 ◄── TCP 47910 + UDP (video/audio) ──► ControlServer (0.0.0.0:47910)

Tunnel WSS mode (Wi-Fi strict / without VPN on tablet)
  SM-T285 ◄── wss://... (TCP 443, binary TM frames) ──► Cloudflare Edge
                                                            │
                                          (outbound HTTPS/QUIC from the Mac)
                                                            ▼
                                               cloudflared (dikelola RevDesk)
                                                            │
                                        ws://127.0.0.1:47911 (loopback only)
                                                            ▼
                                        ControlServer WS listener (NWProtocolWebSocket)
                                                            │
                                       (1 protocol engine TM; TCP frame only, without UDP)
```

### Component details for `mac-host`

| Component | Location | Responsibility |
|---|---|---|
| `TunnelConfig` | `mac-host/Sources/RevDeskCore/TunnelConfig.swift` (new) | Pure Swift endpoint parsing and validation. Accept internet connections over `wss://`, and allow `ws://` only for `127.0.0.1`, `::1`, or `localhost`. `parseQuickTunnelUrl(from:)` converts `https://*.trycloudflare.com` to `wss://*.trycloudflare.com`. `generateTunnelPassphrase()` generates 16 alphanumeric characters with `SecRandomCopyBytes`. `isValidTunnelSecret(_:)` requires 12–128 characters without control characters and rejects 6-digit PINs. |
| `ControlServer` | `mac-host/Sources/RevDeskHostLib/ControlServer.swift` | Add optional parameters `tunnelPort: UInt16?`If set, open the listener. `NWListener` both use `NWParameters` with `NWProtocolWebSocket.Options` (`autoReplyPing = true`, `maximumMessageSize = 2 * 1_024 * 1_024`, `setClientRequestHandler` to read headers `CF-Connecting-IP` only as a key rate limiter/log) and `requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwWsPort)` it's a little bit of abstract. `ClientConnection` separate `receive(minimumIncompleteLength:)` (TCP) and `receiveMessage` (WS binary opcode), and `send` (raw TCP vs `NWProtocolWebSocket.Metadata(opcode: .binary)`). Rejecting frame `.text` non-binary. Connections that log in through the WS listener **always.** treated with `RemotePolicy.forMode(remote: true)` and insist. `transport = .tcp` (no UDP). |
| `CloudflareTunnelManager` | `mac-host/Sources/RevDeskHostLib/CloudflareTunnelManager.swift` (new) | Searching `cloudflared` in `PATH`, `/opt/homebrew/bin/cloudflared`, and `/usr/local/bin/cloudflared`Support mode `.quick(localPort:)` (`cloudflared tunnel --no-autoupdate --url http://127.0.0.1:<wsPort>`), `.namedToken(tokenEnvValue:)` (sending via env `TUNNEL_TOKEN` to child process with `cloudflared tunnel --no-autoupdate run`), and `.namedConfig(name:)` (`cloudflared tunnel --no-autoupdate run <name>`). Reading stdout/stderr in async, detecting Quick Tunnel URLs (timeout 20 seconds), and stopping child processes cleanly (`SIGTERM`, then `SIGKILL` if it's alive after 2 seconds. |
| `HostSession` | `mac-host/Sources/RevDeskHostLib/HostSession.swift` | Add `tunnelMode`, `tunnelPort` (default `port + 1` = `47911`), `tunnelUrl`, and `tunnelStatus` to `HostConfiguration` / `HostStatus`When? `tunnelMode != .off`, activate the ws listener loopback, force `remoteMode = true` for polycy tunnel session, run `CloudflareTunnelManager`, and turn off the tunnel when `shutdown`. |
| `CLI` (`revdesk-host`) | `mac-host/Sources/RevDeskHost/main.swift` | Add options: `--tunnel` (Quick Tunnel), `--tunnel-name NAME` (Named Tunnel locally `~/.cloudflared/config.yml`), `--tunnel-token-env` (Named Tunnel via env `CLOUDFLARED_TUNNEL_TOKEN`), `--tunnel-port N` (default `port + 1`), `--tunnel-url wss://...` (Banner display if `cloudflared` start manual). If tunnel is active and does not exist `--secret` / `REVDESK_SECRET`, automatically create a 16 character passphrase and display on banner. Reject `--pin` 6 digits if tunnel mode is active. |
| `RevDeskApp` | `mac-host/Sources/RevDeskApp/{HostController,PopoverViewController}.swift` | Add switch **Cloudflare Tunnel (WSS :443)** (enable/enable when host stops, like *Mode Remote*), lines **WSS** on the active connection card with the button **Copy URL**, and display tunnel status (`Memulai…`, URL `wss://…`, or error when `cloudflared` not installed). When tunnel is active without custom passphrase 12 characters, `HostController` automatically create a 16 character passphrase in memory (singing along for the WS and LAN listener during the active tunnel). For Named Tunnel via token, `HostController` read env `CLOUDFLARED_TUNNEL_TOKEN` if available (without saving tokens to `UserDefaults`). |

### Component details for `android-app`

| Component | Location | Responsibility |
|---|---|---|
| `Protocol.java` | `android-app/src/main/java/com/revdesk/client/Protocol.java` | Add `Endpoint` and `parseEndpoint(raw, defaultPort)` to distinguish LAN/VPN addresses (`host`, `port`, `useWebSocket = false`) from WebSocket URLs (`wss://host[:port][/path]`, default port `443`, `useWebSocket = true`, `secure = true`). Allow `ws://` only for loopback hosts `127.0.0.1`, `::1`, or `localhost`. Add `isValidTunnelSecret(secret)` to require 12–128 characters without control characters and reject 6-digit PINs. |
| `WebSocketStream.java` | `android-app/src/main/java/com/revdesk/client/WebSocketStream.java` (new) | Use pure Java without `android.*` or `java.util.Base64`, which is unavailable on API 25. A small RFC 4648 Base64 encoder (~20 lines) works on JVM 8 and Android API 23–25. Open an `SSLSocket` (TLS 1.2+, explicit hostname verification via `SSLParameters.setEndpointIdentificationAlgorithm("HTTPS")` on API 24+ or `HttpsURLConnection.getDefaultHostnameVerifier()` on API 23). Use a plain `Socket` only on loopback. Perform the RFC 6455 HTTP/1.1 upgrade and validate `101 Switching Protocols` and `Sec-WebSocket-Accept` (SHA-1 and Base64). The `InputStream` reassembles binary and continuation frames, limits messages to 2 MB, replies to `Ping` with `Pong`, handles `Close` and rejects `text` frames. The `OutputStream` masks binary frames with `SecureRandom` keys and uses `writeLock` for thread safety. |
| `ControlClient.java` | `android-app/src/main/java/com/revdesk/client/ControlClient.java` | Add overload `connect(Endpoint, ...)` (old overload remains intact for compatibility) `endpoint.useWebSocket`: open `WebSocketStream`, force `preferTcp = true`, `udpPort = 0`, `remoteMode = true`, secret validation via `Protocol.isValidTunnelSecret`, and run `ControlFrameReader` + writeer on the same WebSocket stream. |
| `SavedHostsStore.java` | `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` | Support URL storage `wss://...` in the field `host` (port `443`, `remotePreset = true`), fixed **without** saving the passphrase or PIN. |
| `MainActivity.java`, `activity_main.xml`, `strings.xml` | `android-app/` | Address column received `wss://...` direct (hint updated). If text starts `wss://` (or `ws://` loopback), automatic: check **Mode Remote**, choose **TCP** & disable temporary UDP radio, default `30 fps` / `1 Mbps` / audio off, hide plain public IP warning (for TLS encrypted), auto port contents `443`, and turn PIN field into input **Passphrase** (`textVisiblePassword` / `textPassword` 12 characters). |

---

## 3. Security & Privacy

1. **Loopback-only on the Mac:** webSocket listener only binds `127.0.0.1:<wsPort>` and not registered to Bonjour just- `cloudflared` locals can reach it.
2. **A mandatory passphrase of 12 characters in the tunnel path:** PIN 6 digit **rejected** in tunnel mode both on Mac and Android. If user does not set `--secret` / `REVDESK_SECRET`, Mac makes passphrase 16 random characters in memory (never written to disk or log).
3. **Secret token Named Tunnel:** `CLOUDFLARED_TUNNEL_TOKEN` sent to process `cloudflared` through variable environment `TUNNEL_TOKEN`, **no.** via command line argument (to be unread through `ps`) and **no.** saved to `UserDefaults` or log.
4. **Handling `CF-Connecting-IP`:** header read only in loopback WS listener to separate buckets `AuthRateLimiter` per IP of the original client and for log text (if empty, fallback to `"tunnel"`). This header **never** used to bypass authentication.
5. **Anti-hijack & brute force:** remote mode limit rate limit `3` failure in `60` seconds → block `120` seconds. New tunnel connection incoming when there is an active session **mandatory remains** escaped HMAC-SHA256 passphrase before replacing active sessions.
6. **Reject public `ws://`:** Android rejects URLs `ws://` except for loopback (`127.0.0.1`, `::1`, `localhost`). TLS on `wss://` always verifies system certificates and hostnames (never install `TrustAllManager`).
7. **Fair use & network obedience:** default recommendation `15–30 fps` / `0.5–1 Mbps` keeps the Cloudflare bandwidth use light for work/document; the user remains reminded to obey the Wi-Fi policy used.

---

## 4 Runtime & Error Handling Behavior

- **`cloudflared` not installed:** when tunnel mode is turned on, `RevDesk` failed immediately with a clear message (no crash) suggesting `brew install cloudflared`.LAN hosts can still be used if the tunnel switch is disabled.
- **Quick Tunnel failed to start / URL not showing (20 seconds):** child process disabled, error displayed in CLI / card error `RevDesk.app`.
- **Keepalive Cloudflare:** Cloudflare closes WebSocket idle after `100` seconds; RevDesk already sent `PING` each `2` seconds, way below that limit.
- **Non-binary message & frame size:** both sides limit one binary WebSocket message to max. `2 MB` (on top `MAX_TCP_VIDEO_PAYLOAD` = ~1,2 MB). Frame `text` denied immediately to parser `TM` it doesn't impact the waste data.
- **Connection disconnected temporarily in public Wi-Fi:** `ControlClient` autoreconnect with backoff `1 → 2 → 4 → 8` seconds.
- **TCP-only in the tunnel:** `ControlServer` always answer. `transport = .tcp` in WebSocket session; audio (if enabled by user manual) is sent via `MSG_TCP_AUDIO_FRAME`.
- **Shutdown clear:** `SIGTERM` sent to `cloudflared` when host stops or application quits, with fallback `SIGKILL` after two seconds there is no orphan process.

---

## 5. Plans of Test & Verification

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `TunnelConfigTests`: cover `parseQuickTunnelUrl`, `validateTunnelUrl` (accept `wss://` and `ws://127.0.0.1`, reject public `ws://`), `isValidTunnelSecret` (accept passphrases of 12–128 characters, reject 6-digit PINs, longer passphrases and control characters), and `generateTunnelPassphrase` (check length and characters).
   - Smoke test CLI `revdesk-host` : `--pin 123456` rejection when `--tunnel` is enabled, and rejection when `--tunnel-name` + `--tunnel-token-env` is used simultaneously.
2. **Unit test Java (`android-app/test.sh`):**
   - `WebSocketStreamTest`: handshake RFC 6455 (including validation `Sec-WebSocket-Accept`), encode/decode small binary frames (126-bit & 64-bit length), fragmentation/continuation, auto-pong on receiving `Ping`, rejection `ws://` non-loopback, frame rejection `text`, message rejection > 2 MB.
   - `ProtocolAndReassemblerTest`: `parseEndpoint` (IPv4, IPv6 `[...]`, hostname, `wss://host`, `wss://host:8443/path`, rejection `ws://example.com` and schematics. `http://`), `isValidTunnelSecret`.
   - `SavedHostsTest`: save/read/eliminate URL `wss://revdesk.example.com`.
   - `ClientLoopbackTest`: full session `ControlClient` (ELLO → CHALLENGE → AUTH_PROOF passphrase → AUTH_OK → VIDEO_CONFIG → TCP_VIDEO_FRAME → PING/PONG → INPUT → INSCONNECT) through the mini server WebSCOT loopback on the test.
3. **Build & Real Field Tests:**
   - `swift test`, `swift build -c release`, build & sign `mac-host/build/RevDesk.app`, `bash android-app/test.sh`, and build + install `RevDesk-SM-T285.apk`.
   - Connect the Mac to a hotspot and the SM-T285 to `STARBUCKS WIFI` without ZeroTier. Start a Quick Tunnel on the Mac, then connect the SM-T285 to `wss://*.trycloudflare.com` with a passphrase of at least 12 characters. Check `15/30 fps` at `0.5–1 Mbps`, touch, optional audio and reconnection. Verify that LAN mode (`47910` + UDP) still works.

---

## 6. Outside Scope (YAGNI)

- Not adding QR/camera scanners in SM-T285 (just Copy URL keys at `RevDesk.app` and paste/ketik on *Host Saved*).
- Not adding login/OAuth Cloudflare Access to APK SM-T285 (authentication simply via strong passphrase RevDesk ).
- Not nailing binary `cloudflared` into bundle `.app` or repo (enough result detection `brew install cloudflared`).
- Not changing `TM` wire format nor deleting LAN / ZeroTier support.
