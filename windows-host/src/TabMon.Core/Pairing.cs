using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace TabMon.Core;

public static class PairingCrypto
{
    public static byte[] RandomBytes(int count) => RandomNumberGenerator.GetBytes(count);

    /// <summary>Uniform 000000–999999.</summary>
    public static string GeneratePin6() => RandomNumberGenerator.GetInt32(0, 1_000_000).ToString("D6", CultureInfo.InvariantCulture);

    public static bool IsValidPin(string pin)
    {
        if (pin.Length != 6) return false;
        foreach (var c in pin)
        {
            if (c is < '0' or > '9') return false;
        }
        return true;
    }

    /// <summary>A 6-digit LAN PIN or a passphrase (>= 12 characters, <= 128 UTF-8 bytes, no control chars).</summary>
    public static bool IsValidSecret(string secret)
    {
        if (IsValidPin(secret)) return true;
        if (new StringInfo(secret).LengthInTextElements < 12) return false;
        var bytes = Encoding.UTF8.GetBytes(secret);
        if (bytes.Length > 128) return false;
        return !bytes.Any(b => b < 0x20 || b == 0x7F);
    }

    public static byte[] GenerateNonce32() => RandomBytes(32);

    public static ulong GenerateSessionId()
    {
        while (true)
        {
            var id = BitConverter.ToUInt64(RandomBytes(8));
            if (id != 0) return id;
        }
    }

    /// <summary>HMAC-SHA256(key = UTF8(pin), message = nonce || "revdesk-v1").</summary>
    public static byte[] ComputeProof(string pin, ReadOnlySpan<byte> nonce) => ProofWithKey(Encoding.UTF8.GetBytes(pin), nonce);

    /// <summary>Constant-time comparison so response timing reveals nothing about the expected proof.</summary>
    public static bool VerifyProof(string pin, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> proof) =>
        CryptographicOperations.FixedTimeEquals(ComputeProof(pin, nonce), proof);

    internal static byte[] ProofWithKey(byte[] key, ReadOnlySpan<byte> nonce)
    {
        var message = new byte[nonce.Length + ProtocolConstants.AuthMessageSuffix.Length];
        nonce.CopyTo(message);
        ProtocolConstants.AuthMessageSuffix.CopyTo(message.AsSpan(nonce.Length));
        return HMACSHA256.HashData(key, message);
    }
}

/// <summary>5 failed proofs from one IP within 60 s lock that IP out for 30 s. Not thread-safe.</summary>
public sealed class AuthRateLimiter(int maxFailures = 5, ulong windowMs = 60_000, ulong cooldownMs = 30_000)
{
    private Dictionary<string, List<ulong>> _failures = [];
    private Dictionary<string, ulong> _blockedUntil = [];

    public int MaxFailures { get; } = maxFailures;
    public ulong WindowMs { get; } = windowMs;
    public ulong CooldownMs { get; } = cooldownMs;

    public bool IsBlocked(string ip, ulong nowMs)
    {
        if (!_blockedUntil.TryGetValue(ip, out var until)) return false;
        if (nowMs < until) return true;
        _blockedUntil.Remove(ip);
        return false;
    }

    public void RecordFailure(string ip, ulong nowMs)
    {
        Prune(nowMs);
        var recent = (_failures.TryGetValue(ip, out var times) ? times : []).Where(t => Age(t, nowMs) < WindowMs).ToList();
        recent.Add(nowMs);
        if (recent.Count >= MaxFailures)
        {
            _blockedUntil[ip] = nowMs + CooldownMs;
            _failures.Remove(ip);
        }
        else
        {
            _failures[ip] = recent;
        }
    }

    public void RecordSuccess(string ip)
    {
        _failures.Remove(ip);
        _blockedUntil.Remove(ip);
    }

    /// <summary>Saturating age so a timestamp from the "future" never underflows.</summary>
    private static ulong Age(ulong time, ulong now) => now > time ? now - time : 0;

    private void Prune(ulong nowMs)
    {
        _failures = _failures.Where(kv => kv.Value.Any(t => Age(t, nowMs) < WindowMs)).ToDictionary(kv => kv.Key, kv => kv.Value);
        _blockedUntil = _blockedUntil.Where(kv => kv.Value > nowMs).ToDictionary(kv => kv.Key, kv => kv.Value);
    }
}

// MARK: - Remembered devices ("pairing")
//
// Backward compatible, opt-in extension of the v1 handshake. Only a tablet that sets
// ClientCapabilities.Pairing in HELLO sends its identity and gets the longer CHALLENGE and AUTH_OK.
//
//   HELLO      11 bytes, then deviceId(16) · nameLen(1) · name(UTF-8, ≤ 40)
//   CHALLENGE  nonce(32) · flags(1, bit0 = "this device is remembered") · hostId(16)
//   AUTH_PROOF 32 bytes: HMAC(key, nonce || "revdesk-v1"), key = device key if remembered, else UTF-8(PIN)
//   AUTH_OK    16 bytes, then pairing(1) · hostId(16) · nameLen(1) · name(UTF-8, ≤ 63)
//
//   deviceKey = HMAC-SHA256(key = UTF-8(PIN), "revdesk-pair-v1" || nonce || deviceId || hostId)

public enum PairingStatus : byte
{
    /// <summary>Correct PIN, but the host does not remember devices: PIN again next time.</summary>
    NotSaved = 0,
    /// <summary>Correct PIN and the host saved the device: the tablet should derive and store the key.</summary>
    NewlyPaired = 1,
    /// <summary>The tablet proved the stored device key.</summary>
    Paired = 2,
}

public sealed record HelloIdentity(byte[] DeviceId, string Name)
{
    public const int IdSize = 16;
    public const int MaxNameBytes = 40;

    /// <summary>The bytes after HELLO's 11th byte, or null when absent or malformed (then: PIN-only).</summary>
    public static HelloIdentity? Decode(ReadOnlySpan<byte> helloPayload)
    {
        const int b = HelloPayload.Size;
        if (helloPayload.Length < b + IdSize + 1) return null;
        var id = helloPayload.Slice(b, IdSize).ToArray();
        int nameLen = helloPayload[b + IdSize];
        const int nameStart = b + IdSize + 1;
        if (nameLen > MaxNameBytes || helloPayload.Length < nameStart + nameLen) return null;
        var name = Encoding.UTF8.GetString(helloPayload.Slice(nameStart, nameLen));
        return new HelloIdentity(id, DevicePairing.SanitizeName(name, "Tablet"));
    }

    public byte[] Encode()
    {
        var nameBytes = DevicePairing.Utf8Prefix(Name, MaxNameBytes);
        return new ByteWriter(IdSize + 1 + nameBytes.Length)
            .Bytes(DeviceId.AsSpan(0, Math.Min(IdSize, DeviceId.Length))).U8((byte)nameBytes.Length).Bytes(nameBytes).ToArray();
    }
}

public sealed record PairingChallenge(byte[] Nonce, bool KnownDevice, byte[] HostId)
{
    public byte[] Encode() => new ByteWriter(Nonce.Length + 17)
        .Bytes(Nonce).U8(KnownDevice ? (byte)1 : (byte)0).Bytes(HostId.AsSpan(0, Math.Min(HelloIdentity.IdSize, HostId.Length))).ToArray();
}

public sealed record AuthOkPairing(PairingStatus Status, byte[] HostId, string HostName)
{
    public const int MaxNameBytes = 63;

    public byte[] Encode()
    {
        var nameBytes = DevicePairing.Utf8Prefix(HostName, MaxNameBytes);
        return new ByteWriter(18 + nameBytes.Length)
            .U8((byte)Status).Bytes(HostId.AsSpan(0, Math.Min(HelloIdentity.IdSize, HostId.Length)))
            .U8((byte)nameBytes.Length).Bytes(nameBytes).ToArray();
    }
}

public static class DevicePairing
{
    public static ReadOnlySpan<byte> KeyLabel => "revdesk-pair-v1"u8;

    public static byte[] DeriveDeviceKey(string secret, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> deviceId, ReadOnlySpan<byte> hostId)
    {
        var message = new ByteWriter(KeyLabel.Length + nonce.Length + deviceId.Length + hostId.Length)
            .Bytes(KeyLabel).Bytes(nonce).Bytes(deviceId).Bytes(hostId).ToArray();
        return HMACSHA256.HashData(Encoding.UTF8.GetBytes(secret), message);
    }

    /// <summary>HMAC-SHA256(key = deviceKey, message = nonce || "revdesk-v1"): same shape as the PIN proof.</summary>
    public static byte[] ComputeProof(byte[] deviceKey, ReadOnlySpan<byte> nonce) => PairingCrypto.ProofWithKey(deviceKey, nonce);

    public static bool VerifyProof(byte[] deviceKey, ReadOnlySpan<byte> nonce, ReadOnlySpan<byte> proof) =>
        CryptographicOperations.FixedTimeEquals(ComputeProof(deviceKey, nonce), proof);

    /// <summary>Drops control and format characters, trims, falls back when empty, keeps 40 characters.</summary>
    public static string SanitizeName(string raw, string fallback)
    {
        var builder = new StringBuilder(raw.Length);
        foreach (var rune in raw.EnumerateRunes())
        {
            var category = Rune.GetUnicodeCategory(rune);
            if (category is UnicodeCategory.Control or UnicodeCategory.Format) continue;
            builder.Append(rune.ToString());
        }
        var cleaned = builder.ToString().Trim();
        if (cleaned.Length == 0) return fallback;
        var info = new StringInfo(cleaned);
        return info.LengthInTextElements <= 40 ? cleaned : info.SubstringByTextElements(0, 40);
    }

    /// <summary>UTF-8 bytes of text, cut at a character boundary so they fit maxBytes.</summary>
    public static byte[] Utf8Prefix(string text, int maxBytes)
    {
        var output = new List<byte>(Math.Min(maxBytes, text.Length * 3));
        var elements = StringInfo.GetTextElementEnumerator(text);
        while (elements.MoveNext())
        {
            var bytes = Encoding.UTF8.GetBytes(elements.GetTextElement());
            if (output.Count + bytes.Length > maxBytes) break;
            output.AddRange(bytes);
        }
        return [.. output];
    }

    public static string Hex(ReadOnlySpan<byte> data) => Convert.ToHexStringLower(data);

    public static byte[]? FromHex(string hex)
    {
        if (hex.Length % 2 != 0) return null;
        try
        {
            return Convert.FromHexString(hex);
        }
        catch (FormatException)
        {
            return null;
        }
    }
}

// MARK: - Store

public sealed class PairedDevice
{
    [JsonPropertyName("id")] public string Id { get; set; } = "";
    [JsonPropertyName("name")] public string Name { get; set; } = "";
    /// <summary>Base64 device key.</summary>
    [JsonPropertyName("key")] public string Key { get; set; } = "";
    [JsonPropertyName("approvedAt")] public DateTimeOffset ApprovedAt { get; set; }
    [JsonPropertyName("lastSeen")] public DateTimeOffset? LastSeen { get; set; }
    /// <summary>"USB", "LAN", "VPN", "WSS" + transport, e.g. "LAN · UDP".</summary>
    [JsonPropertyName("lastConnection")] public string? LastConnection { get; set; }

    internal PairedDevice Clone() => (PairedDevice)MemberwiseClone();
}

/// <summary>Whole-second ISO 8601 in UTC ("2026-12-29T10:00:00Z"), what Swift's .iso8601 strategy reads and writes.</summary>
public sealed class Iso8601SecondsConverter : JsonConverter<DateTimeOffset>
{
    public override DateTimeOffset Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) =>
        DateTimeOffset.Parse(reader.GetString() ?? "", CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal);

    public override void Write(Utf8JsonWriter writer, DateTimeOffset value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture));
}

/// <summary>
/// Remembered tablets plus this host's stable id, in one JSON file shared by the tray app and the
/// CLI (same format as the Mac host's paired-devices.json). Thread-safe.
/// </summary>
public sealed class PairedDeviceStore
{
    public const int MaxDevices = 8;

    private sealed class FileModel
    {
        [JsonPropertyName("hostId")] public string HostId { get; set; } = "";
        [JsonPropertyName("autoApprove")] public bool? AutoApprove { get; set; }
        [JsonPropertyName("devices")] public List<PairedDevice> Devices { get; set; } = [];
    }

    private static readonly JsonSerializerOptions JsonOptions = new() { WriteIndented = true, Converters = { new Iso8601SecondsConverter() } };

    private readonly string? _path;
    private readonly Lock _lock = new();
    private readonly FileModel _model;

    public event Action? Changed;

    /// <summary>A null path keeps everything in memory (tests).</summary>
    public PairedDeviceStore(string? path)
    {
        _path = path;
        FileModel? loaded = null;
        if (path is not null && File.Exists(path))
        {
            try
            {
                loaded = JsonSerializer.Deserialize<FileModel>(File.ReadAllText(path), JsonOptions);
            }
            catch (JsonException)
            {
                loaded = null;
            }
        }
        if (loaded is not null && DevicePairing.FromHex(loaded.HostId)?.Length == HelloIdentity.IdSize)
        {
            _model = loaded;
        }
        else
        {
            _model = new FileModel
            {
                HostId = DevicePairing.Hex(PairingCrypto.RandomBytes(HelloIdentity.IdSize)),
                AutoApprove = true,
                Devices = loaded?.Devices ?? [],
            };
            Save();
        }
    }

    public static string DefaultPath()
    {
        var baseDir = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (string.IsNullOrEmpty(baseDir)) baseDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config");
        return Path.Combine(baseDir, "TabMon", "paired-devices.json");
    }

    public byte[] HostId
    {
        get
        {
            lock (_lock) return DevicePairing.FromHex(_model.HostId) ?? new byte[16];
        }
    }

    public bool AutoApprove
    {
        get
        {
            lock (_lock) return _model.AutoApprove ?? true;
        }
        set
        {
            lock (_lock) _model.AutoApprove = value;
            Save();
        }
    }

    public IReadOnlyList<PairedDevice> Devices
    {
        get
        {
            lock (_lock) return _model.Devices.Select(d => d.Clone()).ToList();
        }
    }

    public byte[]? KeyFor(ReadOnlySpan<byte> deviceId)
    {
        var id = DevicePairing.Hex(deviceId);
        string? key;
        lock (_lock) key = _model.Devices.FirstOrDefault(d => d.Id == id)?.Key;
        if (key is null) return null;
        try
        {
            return Convert.FromBase64String(key);
        }
        catch (FormatException)
        {
            return null;
        }
    }

    /// <summary>Saves (or re-keys) a device. Oldest-seen devices drop out past MaxDevices.</summary>
    public void Remember(ReadOnlySpan<byte> deviceId, string name, byte[] key, DateTimeOffset? now = null)
    {
        var id = DevicePairing.Hex(deviceId);
        var at = now ?? DateTimeOffset.UtcNow;
        lock (_lock)
        {
            _model.Devices.RemoveAll(d => d.Id == id);
            _model.Devices.Add(new PairedDevice { Id = id, Name = name, Key = Convert.ToBase64String(key), ApprovedAt = at, LastSeen = at });
            while (_model.Devices.Count > MaxDevices)
            {
                var oldest = _model.Devices.MinBy(d => d.LastSeen ?? d.ApprovedAt);
                if (oldest is null) break;
                _model.Devices.Remove(oldest);
            }
        }
        Save();
    }

    public void MarkSeen(ReadOnlySpan<byte> deviceId, string connection, DateTimeOffset? now = null)
    {
        var id = DevicePairing.Hex(deviceId);
        lock (_lock)
        {
            var device = _model.Devices.FirstOrDefault(d => d.Id == id);
            if (device is null) return;
            device.LastSeen = now ?? DateTimeOffset.UtcNow;
            device.LastConnection = connection;
        }
        Save();
    }

    public void Rename(string id, string name)
    {
        lock (_lock)
        {
            var device = _model.Devices.FirstOrDefault(d => d.Id == id);
            if (device is null) return;
            device.Name = DevicePairing.SanitizeName(name, device.Name);
        }
        Save();
    }

    public void Remove(string id)
    {
        lock (_lock) _model.Devices.RemoveAll(d => d.Id == id);
        Save();
    }

    private void Save()
    {
        string json;
        lock (_lock) json = JsonSerializer.Serialize(_model, JsonOptions);
        if (_path is not null)
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
                var temp = _path + ".tmp";
                File.WriteAllText(temp, json);
                if (!OperatingSystem.IsWindows())
                {
                    File.SetUnixFileMode(temp, UnixFileMode.UserRead | UnixFileMode.UserWrite);
                }
                File.Move(temp, _path, overwrite: true);
            }
            catch (IOException)
            {
                // Keep running with the in-memory list; the next change tries again.
            }
            catch (UnauthorizedAccessException)
            {
            }
        }
        Changed?.Invoke();
    }
}
