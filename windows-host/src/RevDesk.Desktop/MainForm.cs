using QRCoder;
using TabMon.Core;
using TabMon.Host;
using TabMon.Windows;

namespace RevDesk.Desktop;

internal sealed class MainForm : Form
{
    private readonly WindowsHostPlatform platform = new();
    private readonly PairedDeviceStore devices = new(PairedDeviceStore.DefaultPath());
    private readonly Label status = new() { AutoSize = true, Text = "Stopped", Font = new Font("Segoe UI", 12, FontStyle.Bold) };
    private readonly Label pin = new() { AutoSize = true, Font = new Font("Segoe UI", 20, FontStyle.Bold) };
    private readonly Label address = new() { AutoSize = true, MaximumSize = new Size(440, 0) };
    private readonly Label details = new() { AutoSize = true, MaximumSize = new Size(440, 0) };
    private readonly Label qrHint = new() { AutoSize = true, MaximumSize = new Size(440, 0), Text = "Start the host to show the pairing QR code." };
    private readonly PictureBox qr = new() { Width = 190, Height = 190, SizeMode = PictureBoxSizeMode.Zoom, BackColor = Color.White, Visible = false };
    private readonly Button toggle = new() { Text = "Start host", AutoSize = true };
    private readonly Button newPin = new() { Text = "New PIN", AutoSize = true };
    private readonly Button showQr = new() { Text = "Show QR code", AutoSize = true, Enabled = false };
    private readonly CheckBox touch = new() { Text = "Allow touch, cursor, keyboard and Windows gestures", AutoSize = true, Checked = true };
    private readonly CheckBox systemAudio = new() { Text = "Stream Windows audio to tablet", AutoSize = true, Checked = true };
    private readonly CheckBox tabletMic = new() { Text = "Receive tablet microphone (virtual cable)", AutoSize = true };
    private readonly ComboBox displayPicker = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 320 };
    private readonly ComboBox micDevicePicker = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 320 };
    private readonly Label displayHint = new() { AutoSize = true, MaximumSize = new Size(420, 0), ForeColor = Color.DimGray };
    private readonly Label micHint = new() { AutoSize = true, MaximumSize = new Size(420, 0), ForeColor = Color.DimGray };
    private readonly CheckBox discover = new() { Text = "Advertise on local network", AutoSize = true, Checked = true };
    private readonly CheckBox remember = new() { Text = "Remember paired devices", AutoSize = true, Checked = true };
    private readonly CheckBox remote = new() { Text = "Remote / VPN mode", AutoSize = true };
    private readonly CheckBox tunnel = new() { Text = "Cloudflare Tunnel (WSS :443)", AutoSize = true };
    private readonly Label wssStatus = new() { AutoSize = true, MaximumSize = new Size(340, 0), ForeColor = Color.DimGray, Visible = false };
    private readonly Button copyWss = new() { Text = "Copy WSS", AutoSize = true, Visible = false };
    private readonly CheckBox receiveClipboard = new() { Text = "Tablet clipboard to Windows", AutoSize = true, Checked = true };
    private readonly CheckBox autoApprove = new() { Text = "Save new devices automatically", AutoSize = true };
    private readonly NumericUpDown port = new() { Minimum = 1, Maximum = 65535, Value = ProtocolConstants.DefaultPort, Width = 100 };
    private readonly ListBox deviceList = new() { Width = 420, Height = 75, DisplayMember = nameof(DeviceItem.Display) };
    private readonly TextBox logs = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Width = 420, Height = 120 };
    private readonly NotifyIcon tray;
    private HostSession? session;
    private string secret = PairingCrypto.GeneratePin6();
    private bool quitting;

    public MainForm(bool selfTest = false)
    {
        Text = "RevDesk"; MinimumSize = new Size(530, 580); ClientSize = new Size(560, 760); StartPosition = FormStartPosition.CenterScreen; Font = new Font("Segoe UI", 9F);
        var root = new FlowLayoutPanel { Dock = DockStyle.Fill, AutoScroll = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, Padding = new Padding(20) };
        Controls.Add(root);
        root.Controls.Add(new Label { Text = "RevDesk", AutoSize = true, Font = new Font("Segoe UI", 20, FontStyle.Bold), Margin = new Padding(0, 0, 0, 12) });
        var connection = Section("Connection");
        connection.Controls.Add(Row(status, toggle)); connection.Controls.Add(Row(new Label { Text = "Pairing PIN", AutoSize = true }, pin, newPin));
        connection.Controls.Add(address);
        connection.Controls.Add(Row(wssStatus, copyWss));
        connection.Controls.Add(new Label { Text = "On the tablet, use RevDesk Android 0.1.1 or newer (not the older TabMon app). Select this computer's LAN address, or scan its QR code.", AutoSize = true, MaximumSize = new Size(420, 0), ForeColor = Color.DimGray });
        connection.Controls.Add(details); connection.Controls.Add(showQr); connection.Controls.Add(qrHint); connection.Controls.Add(qr); root.Controls.Add(connection);
        var settings = Section("Settings");
        settings.Controls.Add(Row(new Label { Text = "Port", AutoSize = true }, port));
        settings.Controls.Add(touch);
        settings.Controls.Add(systemAudio);
        settings.Controls.Add(tabletMic);
        settings.Controls.Add(new Label { Text = "Tablet microphone output", AutoSize = true, Margin = new Padding(0, 4, 0, 0) });
        var refreshMic = new Button { Text = "Refresh", AutoSize = true };
        refreshMic.Click += (_, _) => RefreshAudioDevices();
        settings.Controls.Add(Row(micDevicePicker, refreshMic));
        settings.Controls.Add(micHint);
        settings.Controls.Add(new Label { Text = "Display to stream", AutoSize = true, Margin = new Padding(0, 6, 0, 0) });
        var refreshDisplay = new Button { Text = "Refresh", AutoSize = true };
        refreshDisplay.Click += (_, _) => RefreshDisplays();
        settings.Controls.Add(Row(displayPicker, refreshDisplay));
        var extendBtn = new Button { Text = "Extend displays (Windows)", AutoSize = true };
        extendBtn.Click += (_, _) => ExtendDisplays();
        settings.Controls.Add(extendBtn);
        settings.Controls.Add(displayHint);
        settings.Controls.Add(discover); settings.Controls.Add(remember); settings.Controls.Add(remote);
        settings.Controls.Add(tunnel);
        settings.Controls.Add(receiveClipboard);
        settings.Controls.Add(new Label { Text = "Active on Windows: cursor/touch/trackpad/mouse, 3-finger gestures (Win+Tab, Win+D, Ctrl+Win+←/→), virtual & physical keyboard, pinch zoom, system audio, and tablet mic via a virtual cable. Creating a new virtual monitor without a second monitor requires an IddCx driver (e.g. Virtual Display Driver / Parsec VDD); camera and remote terminal are not yet available.", AutoSize = true, MaximumSize = new Size(420, 0), ForeColor = Color.DimGray }); root.Controls.Add(settings);
        var deviceSection = Section("Paired devices"); deviceSection.Controls.Add(deviceList);
        var forget = new Button { Text = "Forget selected device", AutoSize = true }; forget.Click += (_, _) => ForgetDevice(); deviceSection.Controls.Add(forget); root.Controls.Add(deviceSection);
        var rename = new Button { Text = "Rename selected device", AutoSize = true };
        rename.Click += (_, _) => RenameDevice();
        deviceSection.Controls.Add(rename);
        autoApprove.Checked = devices.AutoApprove;
        autoApprove.CheckedChanged += (_, _) => devices.AutoApprove = autoApprove.Checked;
        deviceSection.Controls.Add(autoApprove);
        receiveClipboard.CheckedChanged += (_, _) => session?.SetClipboardFromTabletEnabled(receiveClipboard.Checked);
        systemAudio.CheckedChanged += (_, _) => session?.SetSystemAudioEnabled(systemAudio.Checked);
        tabletMic.CheckedChanged += (_, _) => session?.SetMicEnabled(tabletMic.Checked, SelectedMicDeviceId());
        micDevicePicker.SelectedIndexChanged += (_, _) =>
        {
            if (tabletMic.Checked) session?.SetMicEnabled(true, SelectedMicDeviceId());
        };
        displayPicker.SelectedIndexChanged += (_, _) =>
        {
            if (displayPicker.SelectedItem is not DisplayChoice choice) return;
            platform.SelectDisplay(choice.Value);
            session?.RestartCapture();
        };
        var activity = Section("Activity"); activity.Controls.Add(logs); var clear = new Button { Text = "Clear log", AutoSize = true }; clear.Click += (_, _) => logs.Clear(); activity.Controls.Add(clear); root.Controls.Add(activity);
        toggle.Click += (_, _) => { if (session is null) StartHost(); else StopHost(); };
        newPin.Click += (_, _) => { secret = GenerateSecret(tunnel.Checked); pin.Text = secret; };
        tunnel.CheckedChanged += (_, _) =>
        {
            if (session is not null) return;
            if (tunnel.Checked && !TunnelConfig.IsValidTunnelSecret(secret))
            {
                secret = TunnelConfig.GenerateTunnelPassphrase();
                pin.Text = secret;
            }
            else if (!tunnel.Checked && !PairingCrypto.IsValidPin(secret))
            {
                secret = PairingCrypto.GeneratePin6();
                pin.Text = secret;
            }
        };
        copyWss.Click += (_, _) =>
        {
            if (session?.Status.TunnelState is TunnelState.Ready ready && ready.Url.StartsWith("wss://", StringComparison.OrdinalIgnoreCase))
            {
                Clipboard.SetText(ready.Url);
            }
        };
        showQr.Click += (_, _) => { qr.Visible = !qr.Visible; showQr.Text = qr.Visible ? "Hide QR code" : "Show QR code"; };
        devices.Changed += DevicesChanged; Log.Handler = LogLine;
        var menu = new ContextMenuStrip(); menu.Items.Add("Open RevDesk", null, (_, _) => ShowWindow()); menu.Items.Add("Quit", null, (_, _) => { quitting = true; Close(); });
        tray = new NotifyIcon { Icon = SystemIcons.Application, Text = "RevDesk", ContextMenuStrip = menu, Visible = true }; tray.DoubleClick += (_, _) => ShowWindow();
        FormClosing += OnClosing; pin.Text = secret; RefreshDevices(); RefreshAddress(); RefreshDisplays(); RefreshAudioDevices();
        if (selfTest) Shown += (_, _) => RunSelfTest();
    }

    private static FlowLayoutPanel Section(string title)
    {
        var panel = new FlowLayoutPanel { FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoSize = true, Width = 445, Padding = new Padding(12), Margin = new Padding(0, 0, 0, 12), BackColor = Color.White };
        panel.Controls.Add(new Label { Text = title, AutoSize = true, Font = new Font("Segoe UI", 11, FontStyle.Bold), Margin = new Padding(0, 0, 0, 8) }); return panel;
    }
    private static FlowLayoutPanel Row(params Control[] controls) { var row = new FlowLayoutPanel { AutoSize = true, WrapContents = false, FlowDirection = FlowDirection.LeftToRight }; row.Controls.AddRange(controls); return row; }
    private static string GenerateSecret(bool useTunnel) =>
        useTunnel ? TunnelConfig.GenerateTunnelPassphrase() : PairingCrypto.GeneratePin6();

    private void StartHost(bool selfTest = false)
    {
        HostSession? candidate = null;
        try
        {
            var useTunnel = tunnel.Checked && !selfTest;
            var envToken = Environment.GetEnvironmentVariable("CLOUDFLARED_TUNNEL_TOKEN")?.Trim();
            TunnelMode tunnelMode = !useTunnel
                ? new TunnelMode.Off()
                : !string.IsNullOrEmpty(envToken) ? new TunnelMode.NamedToken() : new TunnelMode.Quick();
            var tunnelRelay = tunnelMode is TunnelMode.Quick ? TunnelRelayConfig.Load() : null;
            if (useTunnel && !TunnelConfig.IsValidTunnelSecret(secret))
            {
                secret = TunnelConfig.GenerateTunnelPassphrase();
                pin.Text = secret;
            }
            var hostPort = (ushort)port.Value;
            var config = new HostConfiguration
            {
                Port = hostPort,
                Pin = secret,
                ServiceName = $"RevDesk @ {Environment.MachineName}",
                InputEnabled = touch.Checked,
                Advertise = discover.Checked,
                RemoteMode = remote.Checked || useTunnel,
                TunnelMode = tunnelMode,
                TunnelPort = useTunnel ? TunnelConfig.DefaultTunnelPort(hostPort) : null,
                TunnelToken = useTunnel ? envToken : null,
                TunnelRelay = tunnelRelay,
                PairedDevices = remember.Checked ? devices : null,
                SystemAudioEnabled = systemAudio.Checked,
                MicEnabled = tabletMic.Checked,
                MicOutputDeviceId = SelectedMicDeviceId(),
                ClipboardFromTabletEnabled = receiveClipboard.Checked,
                WriteClipboard = (sessionId, text) => Ui(() =>
                {
                    if (!ReferenceEquals(session, candidate) || !receiveClipboard.Checked ||
                        session?.IsClipboardSessionActive(sessionId) != true) return;
                    try
                    {
                        Clipboard.SetDataObject(text, true, 3, 20);
                        Log.Info("Text copied from the tablet to the Windows clipboard.");
                    }
                    catch (System.Runtime.InteropServices.ExternalException)
                    {
                        Log.Warn("Could not update the Windows clipboard.");
                    }
                }),
            };
            candidate = new HostSession(config, platform);
            candidate.StatusChanged += value => Ui(() => ApplyStatus(value));
            candidate.FatalError += error => Ui(() => { MessageBox.Show(this, error, "RevDesk", MessageBoxButtons.OK, MessageBoxIcon.Error); StopHost(); });
            candidate.Start(); session = candidate; SetRunning(true); ApplyStatus(candidate.Status); RefreshAddress(); UpdateQr();
        }
        catch (Exception e) { session = null; candidate?.Dispose(); SetRunning(false); if (selfTest) throw; MessageBox.Show(this, $"Could not start the host: {e.Message}", "RevDesk", MessageBoxButtons.OK, MessageBoxIcon.Error); }
    }
    private void RunSelfTest()
    {
        try
        {
            using var probe = new System.Net.Sockets.TcpListener(System.Net.IPAddress.Loopback, 0);
            probe.Start(); port.Value = ((System.Net.IPEndPoint)probe.LocalEndpoint).Port; probe.Stop();
            StartHost(true);
            if (session is null || !session.Status.Running) throw new InvalidOperationException("Host did not start");
            StopHost();
        }
        catch (Exception e) { Log.Error($"Desktop self-test failed: {e}"); Environment.ExitCode = 1; }
        finally { quitting = true; Close(); }
    }
    private void StopHost()
    {
        var active = session; session = null; if (active is null) return; active.Dispose(); SetRunning(false); status.Text = "Stopped"; details.Text = ""; qr.Visible = false; showQr.Text = "Show QR code";
        _lastQrTunnelState = null; wssStatus.Visible = false; copyWss.Visible = false;
        var old = qr.Image; qr.Image = null; old?.Dispose(); qrHint.Text = "Start the host to show the pairing QR code.";
    }
    private void SetRunning(bool running)
    {
        toggle.Text = running ? "Stop host" : "Start host"; port.Enabled = touch.Enabled = discover.Enabled = remember.Enabled = remote.Enabled = tunnel.Enabled = newPin.Enabled = !running; showQr.Enabled = running && qr.Image is not null;
    }
    private void ApplyStatus(HostStatus s)
    {
        if (session is null) return;
        status.Text = s.ClientIP is null ? "Waiting for tablet" : $"Connected · {s.ClientIP}";
        var inputText = s.InputState switch { InputState.Active => "Input active", InputState.DryRun => "Input dry-run", InputState.NeedsPermission => "Input blocked", _ => "Input off" };
        var audioText = s.SystemAudioActive ? "Audio on" : "Audio off";
        var micText = s.TabletMic == MicState.Active ? " · Mic on" : "";
        details.Text = s.ClientIP is null
            ? s.DisplayDescription
            : $"{s.DisplayDescription} · {s.Transport} · {s.ActualFps} fps · {s.ActualKbps} kbps · {inputText} · {audioText}{micText}";
        ApplyTunnelStatus(s.TunnelState);
        RefreshDevices();
    }
    private TunnelState? _lastQrTunnelState;
    private void ApplyTunnelStatus(TunnelState state)
    {
        switch (state)
        {
            case TunnelState.Stopped:
                wssStatus.Visible = false;
                copyWss.Visible = false;
                break;
            case TunnelState.Starting:
                wssStatus.Visible = true;
                wssStatus.ForeColor = Color.DimGray;
                wssStatus.Text = "WSS: Starting cloudflared…";
                copyWss.Visible = false;
                break;
            case TunnelState.Ready ready:
                wssStatus.Visible = true;
                wssStatus.ForeColor = Color.DarkGreen;
                wssStatus.Text = $"WSS: {ready.Url}";
                copyWss.Visible = ready.Url.StartsWith("wss://", StringComparison.OrdinalIgnoreCase);
                break;
            case TunnelState.Failed failed:
                wssStatus.Visible = true;
                wssStatus.ForeColor = Color.Firebrick;
                wssStatus.Text = $"WSS: {failed.Message}";
                copyWss.Visible = false;
                break;
        }
        if (!Equals(_lastQrTunnelState, state))
        {
            _lastQrTunnelState = state;
            UpdateQr();
        }
    }
    private sealed record DisplayChoice(string Value, string Label) { public override string ToString() => Label; }
    private sealed record AudioChoice(string? Id, string Label) { public override string ToString() => Label; }
    private string? SelectedMicDeviceId() => (micDevicePicker.SelectedItem as AudioChoice)?.Id;
    private void RefreshDisplays()
    {
        var previous = (displayPicker.SelectedItem as DisplayChoice)?.Value ?? platform.SelectedDisplay ?? DisplayInfo.PrimarySelection;
        var displays = platform.ListDisplays();
        displayPicker.BeginUpdate();
        try
        {
            displayPicker.Items.Clear();
            displayPicker.Items.Add(new DisplayChoice(DisplayInfo.PrimarySelection, "Primary monitor (mirror)"));
            displayPicker.Items.Add(new DisplayChoice(DisplayInfo.AutoExtendSelection, "Auto extended / virtual display"));
            foreach (var d in displays) displayPicker.Items.Add(new DisplayChoice(d.DeviceName, d.Description));
            var idx = 0;
            for (var i = 0; i < displayPicker.Items.Count; i++)
            {
                if (displayPicker.Items[i] is DisplayChoice item && string.Equals(item.Value, previous, StringComparison.OrdinalIgnoreCase)) { idx = i; break; }
            }
            displayPicker.SelectedIndex = idx;
        }
        finally { displayPicker.EndUpdate(); }
        var hasSecond = displays.Any(d => !d.IsPrimary);
        var hasDriver = DisplayManager.HasVirtualDisplayAdapter();
        displayHint.Text = hasSecond
            ? "Secondary/virtual display detected. Select it above to use the tablet as an extended monitor."
            : hasDriver
                ? "Virtual display driver detected, but no second monitor is extended yet. Click \"Extend displays (Windows)\" or enable the virtual monitor."
                : "Only one monitor is attached. To extend without a physical monitor, install an IddCx virtual display driver (e.g. Virtual Display Driver or Parsec VDD), then click Refresh.";
    }
    private void ExtendDisplays()
    {
        var (ok, message) = DisplayManager.EnsureExtendTopology();
        if (ok) Log.Info(message); else Log.Warn(message);
        RefreshDisplays();
        if (ok)
        {
            for (var i = 0; i < displayPicker.Items.Count; i++)
            {
                if (displayPicker.Items[i] is DisplayChoice item && item.Value == DisplayInfo.AutoExtendSelection)
                {
                    displayPicker.SelectedIndex = i;
                    break;
                }
            }
        }
        else
        {
            MessageBox.Show(this, message, "RevDesk", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
    }
    private void RefreshAudioDevices()
    {
        var previous = SelectedMicDeviceId();
        var outputs = platform.ListAudioOutputs();
        var hasVirtual = outputs.Any(d => d.IsVirtualCable);
        micDevicePicker.BeginUpdate();
        try
        {
            micDevicePicker.Items.Clear();
            micDevicePicker.Items.Add(new AudioChoice(null, hasVirtual ? "Auto (detected virtual cable)" : "Auto (no virtual cable found)"));
            foreach (var d in outputs) micDevicePicker.Items.Add(new AudioChoice(d.Id, d.IsVirtualCable ? $"{d.Name} [Virtual cable]" : d.Name));
            var idx = 0;
            for (var i = 0; i < micDevicePicker.Items.Count; i++)
            {
                if (micDevicePicker.Items[i] is AudioChoice item && item.Id == previous) { idx = i; break; }
            }
            micDevicePicker.SelectedIndex = idx;
        }
        finally { micDevicePicker.EndUpdate(); }
        micHint.Text = hasVirtual
            ? "Virtual audio cable detected. Enable \"Receive tablet microphone\" and pick the cable's Output (e.g. CABLE Output) as your mic in Zoom/Discord/OBS."
            : "No virtual audio cable detected. Install VB-CABLE (free) so apps see the tablet microphone as a recording input, or explicitly choose another output device.";
    }
    private void RefreshAddress()
    {
        var lan = NetworkInfo.LanAddresses().Select(a => a.Address).ToArray();
        var vpn = NetworkInfo.VpnAddresses().Select(a => a.Address).ToArray();
        address.Text = $"LAN: {string.Join(", ", lan.DefaultIfEmpty("Unavailable"))}   Port: {port.Value}";
        if (vpn.Length > 0) address.Text += $"\nVPN: {string.Join(", ", vpn)}";
    }
    private void UpdateQr()
    {
        var routes = NetworkInfo.LanAddresses()
            .Select(a => new QrPayload.Route(QrPayload.Mode.Lan, a.Address, (ushort)port.Value))
            .Concat(NetworkInfo.VpnAddresses().Select(a => new QrPayload.Route(QrPayload.Mode.Remote, a.Address, (ushort)port.Value)))
            .ToList();
        if (session?.Status.TunnelState is TunnelState.Ready ready &&
            ready.Url.StartsWith("wss://", StringComparison.OrdinalIgnoreCase) &&
            TunnelConfig.ParseTunnelUrl(ready.Url) is { } wssEndpoint)
        {
            routes.Add(new QrPayload.Route(QrPayload.Mode.Wss, wssEndpoint.UrlString, wssEndpoint.Port));
        }
        var uri = QrPayload.FromRoutes(routes, secret)?.EncodeUri();
        if (uri is null) { showQr.Enabled = false; qrHint.Text = "No LAN, VPN, or WSS address is available for a QR code."; return; }
        using var generator = new QRCodeGenerator(); using var data = generator.CreateQrCode(uri, QRCodeGenerator.ECCLevel.M); using var code = new PngByteQRCode(data); using var stream = new MemoryStream(code.GetGraphic(6));
        using var image = Image.FromStream(stream); var previous = qr.Image; qr.Image = new Bitmap(image); previous?.Dispose(); showQr.Enabled = true; qrHint.Text = "This QR code contains the active pairing key. Keep it private.";
    }
    private sealed record DeviceItem(string Id, string Name, string Display);
    private void RefreshDevices()
    {
        var selected = (deviceList.SelectedItem as DeviceItem)?.Id; deviceList.Items.Clear();
        foreach (var d in devices.Devices) deviceList.Items.Add(new DeviceItem(d.Id, d.Name, $"{d.Name} · {d.LastConnection ?? "Not connected"}"));
        for (var i = 0; i < deviceList.Items.Count; i++) if (((DeviceItem)deviceList.Items[i]).Id == selected) deviceList.SelectedIndex = i;
    }
    private void RenameDevice()
    {
        if (deviceList.SelectedItem is not DeviceItem device) return;
        using var dialog = new Form
        {
            Text = "Rename device", ClientSize = new Size(330, 110),
            StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog,
            MaximizeBox = false, MinimizeBox = false,
        };
        var name = new TextBox { Text = device.Name, Left = 12, Top = 16, Width = 305, AccessibleName = "Device name" };
        var save = new Button { Text = "Save", DialogResult = DialogResult.OK, Left = 160, Top = 60 };
        var cancel = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Left = 242, Top = 60 };
        dialog.Controls.AddRange([name, save, cancel]);
        dialog.AcceptButton = save;
        dialog.CancelButton = cancel;
        if (dialog.ShowDialog(this) == DialogResult.OK && !string.IsNullOrWhiteSpace(name.Text))
            devices.Rename(device.Id, name.Text.Trim());
    }

    private void ForgetDevice()
    {
        if (deviceList.SelectedItem is not DeviceItem d || MessageBox.Show(this, $"Forget {d.Name}?", "RevDesk", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes) return;
        if (session is { } active) active.RemovePairedDevice(d.Id); else devices.Remove(d.Id); RefreshDevices();
    }
    private void DevicesChanged() => Ui(RefreshDevices);
    private void LogLine(string line) => Ui(() => { if (logs.TextLength > 50000) logs.Clear(); logs.AppendText(line + Environment.NewLine); });
    private void Ui(Action action) { if (!IsDisposed && IsHandleCreated) { try { BeginInvoke(action); } catch (InvalidOperationException) { } } }
    private void ShowWindow() { Show(); WindowState = FormWindowState.Normal; Activate(); }
    private void OnClosing(object? sender, FormClosingEventArgs e)
    {
        if (!quitting && e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; Hide(); return; }
        Log.Handler = null; devices.Changed -= DevicesChanged; StopHost(); tray.Visible = false; tray.Dispose(); platform.Dispose();
    }
}
