# System Design: Cross Access & Remote (Subnet / Interstate) RevDesk

Date: 2026-12-24
Status: Implemented (2026-12-24), awaiting user cross-net field tests
Relation: Equipment [2026-12-23-sm-t285-second-monitor.md](2026-12-23-sm-t285-second-monitor-design.md) and [2026-12-24-audio-streaming-design.md](2026-12-24-audio-streaming-design.md)
Device Target:
- **Host:** MacBook Pro M1 Pro (`arm64`, macOS 27.2.1, Apple Swift 6.4.4)
- **Client:** Samsung Galaxy Tab A 7.0 (`SM-T285`), LineageOS 14.1.1 (Android 7.1.2, API 25), RAM 1.5 GB, Wi-Fi 2.4 GHz (`802.11 b/g/n`)

---

## 1. Destination, Technical Reality & Product Decision

Allow **RevDesk** used from **different networks** — include:
1. **Local subnet/VLAN cross** Mac at 5 GHz/LAN, tablet at 2.4 GHz/guest subnet where mDNS Bonjour is not breached.
2. **Long distance across the Internet, even between countries.** Cellular hotpot, hotel Wi-Fi.

**Approved decision:**
- **No VPS rental (zero server cost) as main baseline:** using **ZeroTier Personal** (free up to 10 personal devices, one network, *NAT traversal* automatic + fallback global relay + E2EE encryption).
- **Compatibility of the SM-T285 device (Android 7.1.2 / API 25):**
  - Official application **Tailscale** and **NetBird** the latest required Android 8.0 (API 26+) → **not supported** on API 25.
  - In SM-T285, use ** ZeroTier One v1.12.x** (supporting API 21X25). (#CAT risk mark: v1.12.x is a long release without the latest patch; release of v1.14+ /v1.16 + has already risen to API 26+.)
  - Long-term upgrade path (optional, if used small server or IP public/IPv6 router): **WireGuard is official.** still fully supported. **Android 7.0 (API 24+)** this design in RevDesk is compatible with **both.** (Zerotier or WireGuard).
- **Interstate latency expectations:**
  - RTT networks between countries generally **60–250+ ms**, Plus **~45 ms** decode SM-T285 → total realistis **~120–300 ms** *glass-to-glass*.
  - It's comfortable to read documents, terminals, dashboards, and light control not for fast/gaming work. Therefore **Remote/WAN** mode should put the low bitrate, fps 15/30, timeout more loose, TCP as the primary option at UDP delay relays).
- **Zero new third party dependency** in both Mac and Androids (not growing STUN/WebRTC/TLS custom in binary RevDesk).

---

## 2. Architecture Network & Line Connection

```text
Scenario A — Different local subnet (direct IP routing)
  Mac (192.168.10.7) ◄────── TCP 47910 + UDP (routing router) ──────► SM-T285 (192.168.20.24)
  (without mDNS Bonjour; tablet select Saved Host / manual IP content)

Scenario B — Different networks / interstate (ZeroTier or WireGuard)
  Mac (10.147.x.x / fd..) ◄══ Tunnel E2EE (P2P UDP / Relay) ══► SM-T285 (10.147.x.y / fd..)
                                    │
                  Inside tunnel: RevDesk goes normal
                  (TCP 47910 control/fallback + UDP video/audio)
                  • Mode Remote/WAN: bitrate 500–1000 kbps, 15/30 fps,
                    Heartbeat timeout 12 seconds, default audio off.
```

### Component Changes

| Component | Location | Changes |
|---|---|---|
| `NetworkInfo` | `mac-host/Sources/RevDeskHostLib/NetworkInfo.swift` | Add `NetworkAddress` classified: `lan` (IPv4 non-tunnel), `vpn` (IPv4/IPv6 from an interface such as `utun*`, `zt*`, `feth*`, or range CGNAT `100.64.0.0/10` / ZeroTier / ULA `fc00::/7`), and `ipv6`. `lanAddresses()` keep it compatible. |
| `RevDeskCore` (`Protocol.swift`) | `mac-host/Sources/RevDeskCore/Protocol.swift` | Expand `validFps` be `[15, 30, 60]`, `bitrateRangeKbps` be `500...6_000`Add helper. `PairingCrypto.isValidSecret(_:)` (received a 6-digit PIN **or** passphrase 12 characters, max. 128 UTF-8) without damaging the wire format `HMAC-SHA256(secret, nonce \|\| "revdesk-v1")`Add pure classification `AddressClassifier.isPrivateOrOverlay(_:)` to detect public/unknown IP (not RFC1918, loopback, local-link, CGNAT `100.64.0.0/10`, or ULA `fc00::/7`). |
| `ControlServer` & `HostSession` | `mac-host/Sources/RevDeskHostLib/{ControlServer,HostSession}.swift` | Add flag/configuration `remoteMode: Bool` (default `false`). `remoteMode == true`: `staleAfterNs = 12_000_000_000` (12th, vs 4th on LAN), `handshakeTimeoutNs = 20_000_000_000` (20t), `maxTcpInflightBytes = 192 * 1_024` (in order not to keep dropping keyframe on high RTT), and rate limiter tighter (3 fails/60 dtk → 120 dtk block). |
| `CLI` & `RevDeskApp` | `mac-host/Sources/RevDeskHost/main.swift`, `Sources/RevDeskApp/{HostController,PopoverViewController}.swift` | CLI add `--remote` (activates timeout of WAN + bitrate default `1000 kbps` + `30 fps` if unexplicited) and `--secret TEKS` (or env `REVDESK_SECRET` to avoid appearing in shell/argument history `ps`). `RevDesk.app` list addresses **LAN** and **VPN/Remote** (ZeroTier/WireGuard) separated from each copy button, and switch **Mode Remote (WAN)** and dialogue. **Piering key (optional)**. |
| `Protocol.java` & `ControlClient.java` | `android-app/src/main/java/com/revdesk/client/{Protocol,ControlClient}.java` | Sync `MIN_BITRATE_KBPS = 500`, `isValidSecret`, `isPrivateOrOverlayAddress`, as well as parameters `remoteMode` (timeout `DEAD_AFTER_NS = 12s`, `HANDSHAKE_TIMEOUT_NS = 20s`, `CONNECT_TIMEOUT_MS = 10_000`, `PING_INTERVAL_MS = 2_000`, backoff `1/2/4/8 dtk`). |
| `SavedHostsStore.java` | `android-app/src/main/java/com/revdesk/client/SavedHostsStore.java` (new) | Light-based storage `SharedPreferences` (simple line/JSON format without dependency) for favorite host list: `label`, `host` (IPv4, IPv6, or DNS hostname), `port`, `remotePreset` (bool). **PIN/secret is never saved to disk.** Maks. 10 entri. |
| `MainActivity.java`, `activity_main.xml`, `strings.xml` | `android-app/` | Add list **Saved Host** (knock auto-setting, press old delete, key **Save host**), options **15 fps** and bitrate **500 kbps / 1 Mbps** (selain 1,5 / 2,5 / 4 Mbps), toggle **Mode Remote (WAN)** (activates timeouts are looser + default `30 fps`, `1 Mbps`, TCP, audio is disabled and allows input passphrase > 6 characters), as well as warning banners if destination addresses are detected non-private LAN/VPN. |
| `UdpVideoSender` & `UdpVideoReceiver` | `mac-host/` & `android-app/` | Verification parsing IPv6 literal address (`[fe80::...]` / `[fd00::...]`) and `InetAddress.getByName` for hostname/IPv6. Make sure `MainActivity.UDP_SILENCE_FALLBACK_NS` climb to `6_000_000_000L` (6) at remote mode so as not to fallback to TCP due to initial jitter between countries. |

---

## 3. Keamanan & Privasi (Defense-in-Depth)

1. **Obliged via tunnel E2EE when on the Internet:** RevDesk **no.** add custom TLS/DTLS inside v1; remote transport security **entirely dependent.** to ZeroTier or WireGuard.
2. **Non-privat address warning:** if the user inserts public IP (outside `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `127.0.0.0/8`, `fc00::/7`, `fe80::/10`), UI shows yellow warning that RevDesk traffic **unencrypted** and recommend using ZeroTier/WireGuard.
3. **Optional Passphrase / Secret for Remote:**
   - On LAN: fixed default PIN 6 random digits (symbolized).
   - In Remote mode, users can set a secret of at least 12 characters to make offline guesses against the HMAC-SHA256 handshake impractical even if the overlay is misconfigured.
   - CLI supports variable environment `REVDESK_SECRET` (priority under `--secret`, so that the secret is not exposed on the process list).
   - Secret and PIN **never** written to disk, `SharedPreferences`Or a log.
4. **Strict rate limiting in Remote mode:** 3 failures within 60 seconds of blocking the IP for 120 seconds (decreases the risk of brute-force without interfering with legal use).
5. **ZeroTier V1.12.x at API 25:** documented explicit in `README.md`For long-term sensitive use, document alternatives. **WireGuard is official.** (fully supported 24+ API).
6. **Fixable input & audio:** user can use `--no-input` hosted and left audio off (default) when accessing from the outside network.

---

## 4. Runtime Behavior & Edge Case Handling

1. **Different local subnet (mDNS cannot find Mac):**
   - User simply fills in the Mac IP (or chooses from **Saved Host**), then connect as usual.
   - If firewall routers block UDP cross subnets, automatic fallback tablets to TCP after 3 seconds (LAN) or 6 seconds (Remote).
2. **Input IPv6 / Hostname:**
   - `hostInput` accept IPv4 (`10.147.17.5`), IPv6 (`fd00::1` or `[fd00::1]`), as well as hostname (`macbook.local` or DDNS domain).
   - `ControlClient` and `SavedHostsStore` normalizing elbow braces `[...]` on IPv6 before opening `InetSocketAddress`.
3. **Bandwidth & Jitter Interstate:**
   - Mode **Remote** default: `30 fps`, `1000 kbps`, `TCP` (opsional `UDP` if the P2P line is immediately stable), `audio` dead.
   - In `ScreenCaptureService` / `VideoEncoder`: when `fps == 15`, `minimumFrameInterval = 1/15` s and `flushTick` keep pushing the last frame out of SM-T285 decoder.
   - When the connection is temporarily disconnected due to the BTS/Wi-Fi displacement, `ControlClient` does a reconnect with backoff `1 → 2 → 4 → 8 s`.
   - `maxTcpInflightBytes = 192 KB` in Remote mode preventing *thrashing* keyframe at RTT 150–250 ms (`1 Mbps × 0.25 s ≈ 31 KB`, so that the keyframe of 60 the 100 KB still fits together some P-frame unrelentingly dropped).
4. **Kompatibilitas Mundur (v1):**
   - No byte changes to TCP/UDP framing or `HELLO`/ `AUTH_OK` messages.
   - The old host can still receive `30/60 fps` & `1000–6000 kbps`; if new client asks `15 fps` or `500 kbps` to the old host, the old host keeps answering according to fallback executing in `ControlServer.negotiate` (`defaultFps` / `defaultBitrateKbps`).

---

## 5. Plans of Test & Verification

1. **Unit test Swift (`mac-host/Tests/RevDeskCoreTests/`):**
   - `NetworkInfo` / `AddressClassifier` : LAL vs. VPN/overlay (`utun*`, `zt*` , `100.64.0.0/10` , `fc00::/7` ) vs. Public IP.
   - `PairingCrypto.isValidSecret`: received 6 digit PIN & passphrase 12,128 bytes, refusing short/empty strings/> 128 byte/non-printable control chars.
   - `UpdateParamsPayload.validated()`: received `15 fps` & `500 kbps`, reject `10 fps` / `499 kbps` / `6001 kbps`.
   - `CLIOptions.parse`: flag `--remote`, `--secret`, env `REVDESK_SECRET`.
2. **Unit test Java (`android-app/test.sh`):**
   - `SavedHostsStore` / pure serialization parser (plus, duplicate IP+port update, delete, 10 entry limit, IPv6 normalization `[...]`, **make sure PIN/Secret is never saved**).
   - `ProtocolTest`: `isValidSecret`, `isPrivateOrOverlayAddress` (RFC1918, CGNAT `100.64.x`, ZeroTier/private, ULA IPv6/link-local, public IP), and `UpdateParams` `15 fps` / `500 kbps`.
   - `ClientLoopbackTest` : authentication with long passphrase (> 6 characters), timeout Remote mode, and reconnect backoff.
3. **Field Tests (Present Before Regular Use):**
   - **Different real networks via cell phone hotspot:** MacBook in the home Wi-Fi, SM-T285 at 4G/5G HP hotspot, both connected to the same zerotier network.
   - Verify that `RevDesk.app` shows the ZeroTier IP. The SM-T285 connects from **Saved hosts** with the long secret, plays smoothly at `15/30 fps` and `500–1000 kbps`, accepts touch input and reconnects when Wi-Fi is turned off and back on.
   - Plain public IP verification triggers a yellow security alert on the UI tablet.
   - Verify old LAN mode (mDNS + PIN 6 digits) remains normal without regression.

---

## 6. Outside Scope (YAGNI)
- Do not build own relay/tURN server or cloud account integration.
- Didn't plant custom TLS/DTLS encryption in binary RevDesk (done with Zero Tier/WireGuard).
- Not putting APK ZeroTier / WireGuard into repo.
