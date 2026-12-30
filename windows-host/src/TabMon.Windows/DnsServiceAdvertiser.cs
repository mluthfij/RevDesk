using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using TabMon.Host;

namespace TabMon.Windows;

/// <summary>
/// Bonjour without Bonjour: Windows 10 1903+ answers mDNS itself, and DnsServiceRegister publishes the
/// control port as _revdesk._tcp so the tablet finds the PC on its own.
/// </summary>
internal sealed unsafe class DnsServiceAdvertiser : IServiceAdvertiser
{
    private const uint Success = 0;
    private readonly Lock _gate = new();
    private GCHandle _self;
    private nint _instance;
    private nint _request;
    private string _name = "";
    private volatile bool _registered;
    private ManualResetEventSlim? _deregistered;
    private ManualResetEventSlim? _completed;
    private uint _status = uint.MaxValue;

    public static bool IsAvailable { get; } = NativeLibrary.TryLoad("dnsapi.dll", out var library) && NativeLibrary.TryGetExport(library, "DnsServiceRegister", out _);

    public void Start(string name, string serviceType, ushort port, IReadOnlyDictionary<string, string> txt)
    {
        lock (_gate)
        {
            if (_request != 0) return;
            _name = name;
            _instance = ConstructInstance($"{EscapeLabel(name)}.{serviceType}.local", $"{Environment.MachineName}.local", port, txt);
            _self = GCHandle.Alloc(this);
            _completed = new ManualResetEventSlim();
            _request = Marshal.AllocHGlobal(sizeof(Native.DnsServiceRegisterRequest));
            *(Native.DnsServiceRegisterRequest*)_request = new Native.DnsServiceRegisterRequest
            {
                Version = Native.DnsQueryRequestVersion1,
                InterfaceIndex = 0,
                ServiceInstance = _instance,
                RegisterCompletionCallback = (nint)(delegate* unmanaged[Stdcall]<uint, nint, nint, void>)&OnComplete,
                QueryContext = GCHandle.ToIntPtr(_self),
                Credentials = 0,
                UnicastEnabled = 0,
            };
            var status = Native.DnsServiceRegister(ref *(Native.DnsServiceRegisterRequest*)_request, 0);
            if (status != Native.DnsRequestPending)
            {
                Free();
                throw new InvalidOperationException($"DnsServiceRegister gagal (kode {status})");
            }
        }
    }

    /// <summary>Waits for Windows to confirm the registration; the status (0 = published), or null on timeout.</summary>
    public uint? WaitForRegistration(TimeSpan timeout)
    {
        var completed = _completed;
        return completed is not null && completed.Wait(timeout) ? _status : null;
    }

    public void Stop()
    {
        lock (_gate)
        {
            if (_request == 0) return;
            // A registration still in progress must finish first: its callback uses this memory.
            if (_completed is { IsSet: false } pending && !pending.Wait(TimeSpan.FromSeconds(2)))
            {
                _request = 0;
                _instance = 0;
                return;
            }
            var wasRegistered = _registered;
            _deregistered = new ManualResetEventSlim();
            var status = wasRegistered ? Native.DnsServiceDeRegister(ref *(Native.DnsServiceRegisterRequest*)_request, 0) : uint.MaxValue;
            var done = status != Native.DnsRequestPending || _deregistered.Wait(TimeSpan.FromSeconds(2));
            if (done)
            {
                Free();
            }
            else
            {
                // The callback may still come: leave its memory alive rather than risk it touching freed memory.
                _request = 0;
                _instance = 0;
            }
            if (wasRegistered) Log.Info($"Bonjour dimatikan: \"{_name}\"");
        }
    }

    public void Dispose() => Stop();

    private static nint ConstructInstance(string instanceName, string hostName, ushort port, IReadOnlyDictionary<string, string> txt)
    {
        var count = txt.Count;
        var allocations = new List<nint>(count * 2 + 2);
        try
        {
            var keys = Marshal.AllocHGlobal(IntPtr.Size * Math.Max(1, count));
            allocations.Add(keys);
            var values = Marshal.AllocHGlobal(IntPtr.Size * Math.Max(1, count));
            allocations.Add(values);
            var index = 0;
            foreach (var (key, value) in txt)
            {
                var keyText = Marshal.StringToHGlobalUni(key);
                allocations.Add(keyText);
                var valueText = Marshal.StringToHGlobalUni(value);
                allocations.Add(valueText);
                Marshal.WriteIntPtr(keys, index * IntPtr.Size, keyText);
                Marshal.WriteIntPtr(values, index * IntPtr.Size, valueText);
                index++;
            }
            // The instance gets its own copies of every string.
            var instance = Native.DnsServiceConstructInstance(instanceName, hostName, 0, 0, port, 0, 0, (uint)count, keys, values);
            return instance != 0 ? instance : throw new InvalidOperationException("DnsServiceConstructInstance gagal");
        }
        finally
        {
            foreach (var allocation in allocations) Marshal.FreeHGlobal(allocation);
        }
    }

    /// <summary>A DNS-SD instance label may hold spaces and '@', but dots and backslashes are escaped.</summary>
    private static string EscapeLabel(string label) => label.Replace("\\", "\\\\", StringComparison.Ordinal).Replace(".", "\\.", StringComparison.Ordinal);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static void OnComplete(uint status, nint context, nint instance)
    {
        if (instance != 0) Native.DnsServiceFreeInstance(instance);
        if (context != 0 && GCHandle.FromIntPtr(context).Target is DnsServiceAdvertiser advertiser) advertiser.Completed(status);
    }

    private void Completed(uint status)
    {
        if (_deregistered is { } deregistered)
        {
            deregistered.Set();
            return;
        }
        _status = status;
        _registered = status == Success;
        if (_registered) Log.Info($"Bonjour aktif: \"{_name}\" (_revdesk._tcp lewat DNS-SD Windows)");
        else Log.Warn($"Bonjour gagal diaktifkan (kode {status}); tablet tetap bisa tersambung lewat alamat IP.");
        _completed?.Set();
    }

    private void Free()
    {
        if (_instance != 0) Native.DnsServiceFreeInstance(_instance);
        _instance = 0;
        if (_request != 0) Marshal.FreeHGlobal(_request);
        _request = 0;
        if (_self.IsAllocated) _self.Free();
        _registered = false;
    }
}
