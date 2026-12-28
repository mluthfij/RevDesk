package com.revdesk.client;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothClass;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothProfile;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Lists, finds, pairs, connects and forgets Bluetooth keyboards and mice on the tablet. Once a
 * keyboard or mouse is connected, MainActivity forwards it to the Mac while streaming.
 *
 * <p>Only reachable from the connect panel: Android's pairing prompt pauses the activity, and a
 * paused MainActivity ends the stream.
 */
public final class BluetoothActivity extends Activity implements BluetoothHid.Listener {
    static final String PREF_SWAP_CTRL_CMD = "bt_swap_ctrl_cmd";
    /**
     * On by default: Android 7 takes Meta (⌘ / Windows key) + C, S, B, E, L, M, P… for its own
     * app shortcuts before any app sees them (Meta+C opens Contacts), so ⌘C could never reach
     * the Mac. With the swap, Ctrl+C on the keyboard is ⌘C on the Mac.
     */
    static final boolean SWAP_CTRL_CMD_DEFAULT = true;
    /** "Kontrol penuh Mac": grabbed devices move the macOS cursor across every display (default on). */
    static final String PREF_FULL_CONTROL = "bt_full_control";
    /** Ctrl ↔ ⌘ in full control; off by default since Android no longer sees ⌘ there. */
    static final String PREF_FULL_SWAP_CTRL_CMD = "bt_full_swap_ctrl_cmd";
    static final String PREF_SHOW_ALL = "bt_show_all";

    private static final int REQ_PERMISSIONS = 301;
    private static final int REQ_ENABLE_BT = 302;
    private static final long CONNECT_AFTER_BOND_MS = 600;
    /** A HID link that drops this soon after CONNECTING was refused by the tablet, not the device. */
    private static final long INSTANT_FAILURE_MS = 3_000;
    /** Without even a CONNECTING by then, Android never tried (its HID slots are used up). */
    private static final long NO_ATTEMPT_MS = 6_000;
    /** Group the ROM gives /dev/uhid (AID_NET_BT_STACK). */
    private static final int GID_NET_BT_STACK = 3008;

    /** The connect attempt being watched: which device, since when, whether Android tried. */
    private String attemptAddress;
    private long attemptStartedAt;
    private boolean attemptSawConnecting;

    private final Handler ui = new Handler(Looper.getMainLooper());
    /** Devices seen by discovery this visit, by address, with the class they announced. */
    private final Map<String, Found> found = new LinkedHashMap<>();

    private SharedPreferences prefs;
    private BluetoothHid bt;
    /** Only for the "Kontrol penuh Mac" status: MainActivity's own client is stopped while we show. */
    private InputDaemonClient daemon;
    private TextView fullStatus;
    private boolean receiverRegistered;
    private boolean scanAfterPermission;

    private TextView stateText;
    private TextView messageText;
    private Button enableButton;
    private Button scanButton;
    private ProgressBar scanProgress;
    private CheckBox showAllCheck;
    private LinearLayout pairedList;
    private TextView pairedEmpty;
    private LinearLayout nearbyList;
    private TextView nearbyEmpty;

    /**
     * What discovery told us about a device. Kind and name come from the broadcast itself: asking
     * the Bluetooth service per device (getName, getBluetoothClass) is a binder call that takes
     * tens of milliseconds on this tablet, and a café can report 150+ devices in one scan.
     */
    private static final class Found {
        final BluetoothDevice device;
        BluetoothClass btClass;
        String name;
        int rssi;
        int kind = BluetoothKinds.KIND_UNKNOWN;

        Found(BluetoothDevice device) {
            this.device = device;
        }

        void updateKind() {
            kind = BluetoothKinds.kind(btClass == null ? -1 : btClass.getDeviceClass(), name);
        }
    }

    /** At most one list rebuild per this while discovery streams results in. */
    private static final long FOUND_REFRESH_MS = 500;
    private boolean refreshPending;
    private final Runnable pendingRefresh = new Runnable() {
        @Override
        public void run() {
            refreshPending = false;
            refresh();
        }
    };

    private void refreshSoon() {
        if (refreshPending) return;
        refreshPending = true;
        ui.postDelayed(pendingRefresh, FOUND_REFRESH_MS);
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = getSharedPreferences("revdesk", Context.MODE_PRIVATE);
        bt = new BluetoothHid(this, this);
        setContentView(buildContent());
        daemon = new InputDaemonClient(new InputDaemonClient.Listener() {
            @Override
            public void onDaemonDevices(final boolean connected, final List<InputDaemonClient.Device> devices) {
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        showDaemon(connected, devices);
                    }
                });
            }

            @Override
            public void onDaemonMouse(int dx, int dy, int buttons, int wheelV, int wheelH) {}

            @Override
            public void onDaemonKey(int linuxCode, int value) {}
        });
        daemon.start();
        if (!bt.isAvailable()) {
            stateText.setText("Tablet ini tidak punya Bluetooth.");
            enableButton.setVisibility(View.GONE);
            scanButton.setEnabled(false);
            return;
        }
        IntentFilter filter = new IntentFilter();
        filter.addAction(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction(BluetoothAdapter.ACTION_DISCOVERY_STARTED);
        filter.addAction(BluetoothAdapter.ACTION_DISCOVERY_FINISHED);
        filter.addAction(BluetoothDevice.ACTION_FOUND);
        filter.addAction(BluetoothDevice.ACTION_NAME_CHANGED);
        filter.addAction(BluetoothDevice.ACTION_BOND_STATE_CHANGED);
        filter.addAction(BluetoothDevice.ACTION_ACL_CONNECTED);
        filter.addAction(BluetoothDevice.ACTION_ACL_DISCONNECTED);
        filter.addAction(BluetoothHid.ACTION_HID_CONNECTION_STATE_CHANGED);
        registerReceiver(receiver, filter);
        receiverRegistered = true;
        if (hasPermissions(false)) {
            bt.open(this);
        } else if (Build.VERSION.SDK_INT >= 31) {
            requestPermissions(missingPermissions(false), REQ_PERMISSIONS);
        }
        refresh();
    }

    @Override
    protected void onDestroy() {
        if (receiverRegistered) unregisterReceiver(receiver);
        cancelScan();
        bt.close();
        if (daemon != null) daemon.stop();
        ui.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override
    public void onHidProfileChanged() {
        ui.post(new Runnable() {
            @Override
            public void run() {
                refresh();
            }
        });
    }

    // ---- Permissions ----

    /** Android 12+ asks for "Nearby devices"; Android 6–11 needs location to see discovery results. */
    private String[] requiredPermissions(boolean forScan) {
        if (Build.VERSION.SDK_INT >= 31) {
            return new String[] {"android.permission.BLUETOOTH_SCAN", "android.permission.BLUETOOTH_CONNECT"};
        }
        if (!forScan) return new String[0];
        if (Build.VERSION.SDK_INT >= 29) return new String[] {Manifest.permission.ACCESS_FINE_LOCATION};
        return new String[] {Manifest.permission.ACCESS_COARSE_LOCATION};
    }

    private String[] missingPermissions(boolean forScan) {
        List<String> missing = new ArrayList<>();
        for (String p : requiredPermissions(forScan)) {
            if (checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) missing.add(p);
        }
        return missing.toArray(new String[0]);
    }

    private boolean hasPermissions(boolean forScan) {
        return missingPermissions(forScan).length == 0;
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode != REQ_PERMISSIONS) return;
        boolean granted = grantResults.length > 0;
        for (int r : grantResults) granted &= r == PackageManager.PERMISSION_GRANTED;
        if (!granted) {
            showMessage(Build.VERSION.SDK_INT >= 31
                    ? "Izin Perangkat sekitar ditolak. Aktifkan di Pengaturan → Aplikasi → RevDesk → Izin."
                    : "Izin Lokasi ditolak. Android memerlukannya untuk mencari perangkat Bluetooth "
                            + "(RevDesk tidak membaca lokasi). Aktifkan di Pengaturan → Aplikasi → RevDesk → Izin.");
            scanAfterPermission = false;
            return;
        }
        bt.open(this);
        if (scanAfterPermission) {
            scanAfterPermission = false;
            startScan();
        }
        refresh();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQ_ENABLE_BT) refresh();
    }

    // ---- Actions ----

    private void enableBluetooth() {
        try {
            startActivityForResult(new Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE), REQ_ENABLE_BT);
        } catch (RuntimeException e) {
            openSystemSettings();
        }
    }

    private void toggleScan() {
        if (isDiscovering()) {
            cancelScan();
        } else {
            startScan();
        }
        refresh();
    }

    private void startScan() {
        if (!bt.adapter.isEnabled()) {
            enableBluetooth();
            return;
        }
        if (!hasPermissions(true)) {
            scanAfterPermission = true;
            requestPermissions(missingPermissions(true), REQ_PERMISSIONS);
            return;
        }
        found.clear();
        try {
            if (!bt.adapter.startDiscovery()) showMessage("Pencarian tidak bisa dimulai. Coba matikan lalu nyalakan Bluetooth.");
            else showMessage("Mencari… Nyalakan mode pairing di mouse/keyboard (biasanya tahan tombol Connect / ikon Bluetooth).");
        } catch (SecurityException e) {
            showMessage("Android menolak pencarian Bluetooth: " + e.getMessage());
        }
    }

    private void cancelScan() {
        if (bt.adapter == null) return;
        try {
            if (bt.adapter.isDiscovering()) bt.adapter.cancelDiscovery();
        } catch (SecurityException ignored) {
            // Nothing to stop without the permission.
        }
    }

    private boolean isDiscovering() {
        try {
            return bt.adapter != null && bt.adapter.isDiscovering();
        } catch (SecurityException e) {
            return false;
        }
    }

    private void pair(BluetoothDevice device) {
        cancelScan(); // discovery slows bonding down and can make it fail
        try {
            if (device.createBond()) {
                showMessage("Memasangkan " + nameOf(device) + "… Bila diminta, ketik kode yang muncul di keyboard lalu tekan Enter.");
            } else {
                showMessage("Pairing " + nameOf(device) + " tidak bisa dimulai. Pastikan perangkat masih dalam mode pairing.");
            }
        } catch (SecurityException e) {
            showMessage("Android menolak pairing: " + e.getMessage());
        }
        refresh();
    }

    private void connect(BluetoothDevice device) {
        if (!bt.hasHidProfile()) {
            showFallback("Profil HID belum siap. Coba lagi sebentar lagi, atau hubungkan dari Pengaturan Bluetooth Android.");
            return;
        }
        if (bt.connect(device)) {
            watchAttempt(device);
            showMessage("Menghubungkan " + nameOf(device) + "… Tekan sembarang tombol / gerakkan mouse bila belum tersambung.");
        } else {
            showFallback("Android ini tidak mengizinkan RevDesk menghubungkan " + nameOf(device)
                    + " langsung. Hubungkan dari Pengaturan Bluetooth Android.");
        }
        refresh();
    }

    private void watchAttempt(final BluetoothDevice device) {
        attemptAddress = device.getAddress();
        attemptStartedAt = android.os.SystemClock.uptimeMillis();
        attemptSawConnecting = false;
        final long started = attemptStartedAt;
        ui.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (!device.getAddress().equals(attemptAddress) || attemptStartedAt != started) return;
                if (attemptSawConnecting || bt.connectionState(device) == BluetoothProfile.STATE_CONNECTED) return;
                attemptAddress = null;
                showMessage("Android tidak mencoba menyambung " + nameOf(device) + ": jatah perangkat HID-nya penuh "
                        + "setelah beberapa percobaan gagal. Matikan lalu nyalakan lagi Bluetooth tablet, lalu ketuk Hubungkan.");
            }
        }, NO_ATTEMPT_MS);
    }

    /**
     * The link dropped right after it opened: the mouse answered, the tablet refused it. On the
     * SM-T285's LineageOS 14.1 build the Bluetooth stack cannot open /dev/uhid (its process lacks
     * the net_bt_stack group), so no HID device can ever connect; only a fix to the ROM helps.
     */
    private void showRomRefusal(BluetoothDevice device) {
        String detail = uhidLooksClosed()
                ? "Penyebab yang paling mungkin: ROM Android tablet ini tidak memberi layanan Bluetooth akses ke /dev/uhid, "
                        + "jadi mouse/keyboard apa pun ditolak, juga dari Pengaturan Android. Ini perlu diperbaiki di sistem "
                        + "(root), bukan di mouse."
                : "Biasanya pairing lamanya sudah tidak dikenali perangkat (misalnya perangkat dipasangkan ke "
                        + "HP/Mac lain, atau alamat Bluetooth tablet berubah). Ketuk Lupakan, nyalakan mode pairing "
                        + "di perangkat, lalu pasangkan ulang lewat Cari perangkat.";
        new AlertDialog.Builder(this)
                .setTitle(nameOf(device) + " langsung terputus")
                .setMessage(nameOf(device) + " menjawab, tetapi sambungannya langsung putus. " + detail)
                .setPositiveButton("OK", null)
                .show();
        showMessage(nameOf(device) + " langsung terputus. Coba Lupakan lalu pasangkan ulang.");
    }

    /** /dev/uhid readable only by system and net_bt_stack: the setup that fails on this ROM. */
    private static boolean uhidLooksClosed() {
        try {
            android.system.StructStat st = android.system.Os.stat("/dev/uhid");
            return st.st_gid == GID_NET_BT_STACK && (st.st_mode & 0006) == 0;
        } catch (Exception e) {
            return false;
        }
    }

    private void disconnect(BluetoothDevice device) {
        if (!bt.disconnect(device)) showFallback("Gagal memutus " + nameOf(device) + ". Coba dari Pengaturan Bluetooth Android.");
        refresh();
    }

    private void confirmForget(final BluetoothDevice device) {
        new AlertDialog.Builder(this)
                .setTitle("Lupakan " + nameOf(device) + "?")
                .setMessage("Perangkat ini harus dipasangkan ulang sebelum bisa dipakai lagi di tablet.")
                .setNegativeButton("Batal", null)
                .setPositiveButton("Lupakan", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        if (!BluetoothHid.removeBond(device)) {
                            showFallback("Android ini tidak mengizinkan RevDesk melupakan perangkat. Lakukan dari Pengaturan Bluetooth Android.");
                        }
                        refresh();
                    }
                })
                .show();
    }

    private void openSystemSettings() {
        try {
            startActivity(new Intent(Settings.ACTION_BLUETOOTH_SETTINGS));
        } catch (RuntimeException e) {
            showMessage("Pengaturan Bluetooth tidak bisa dibuka.");
        }
    }

    // ---- Broadcasts ----

    private final BroadcastReceiver receiver = new BroadcastReceiver() {
        // getParcelableExtra(String) is deprecated from API 33; it is the only form on API 25.
        @SuppressWarnings("deprecation")
        @Override
        public void onReceive(Context context, Intent intent) {
            String action = intent.getAction();
            BluetoothDevice device = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE);
            if (BluetoothDevice.ACTION_FOUND.equals(action) || BluetoothDevice.ACTION_NAME_CHANGED.equals(action)) {
                if (device == null) return;
                Found f = found.get(device.getAddress());
                if (f == null) {
                    f = new Found(device);
                    found.put(device.getAddress(), f);
                }
                BluetoothClass c = intent.getParcelableExtra(BluetoothDevice.EXTRA_CLASS);
                if (c != null) f.btClass = c;
                String name = intent.getStringExtra(BluetoothDevice.EXTRA_NAME);
                if (name != null) f.name = name;
                if (intent.hasExtra(BluetoothDevice.EXTRA_RSSI)) {
                    f.rssi = intent.getShortExtra(BluetoothDevice.EXTRA_RSSI, Short.MIN_VALUE);
                }
                f.updateKind();
                refreshSoon();
                return;
            } else if (BluetoothDevice.ACTION_BOND_STATE_CHANGED.equals(action) && device != null) {
                int state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.BOND_NONE);
                int previous = intent.getIntExtra(BluetoothDevice.EXTRA_PREVIOUS_BOND_STATE, BluetoothDevice.BOND_NONE);
                if (state == BluetoothDevice.BOND_BONDED) {
                    showMessage(nameOf(device) + " terpasang. Menghubungkan…");
                    connectSoon(device);
                } else if (state == BluetoothDevice.BOND_NONE && previous == BluetoothDevice.BOND_BONDING) {
                    showMessage("Pairing " + nameOf(device) + " gagal atau dibatalkan. Nyalakan lagi mode pairing-nya lalu coba lagi.");
                }
            } else if (BluetoothHid.ACTION_HID_CONNECTION_STATE_CHANGED.equals(action) && device != null) {
                int state = intent.getIntExtra(BluetoothProfile.EXTRA_STATE, BluetoothProfile.STATE_DISCONNECTED);
                int previous = intent.getIntExtra(BluetoothProfile.EXTRA_PREVIOUS_STATE, BluetoothProfile.STATE_DISCONNECTED);
                boolean watched = device.getAddress().equals(attemptAddress);
                if (watched && state == BluetoothProfile.STATE_CONNECTING) attemptSawConnecting = true;
                if (state == BluetoothProfile.STATE_CONNECTED) {
                    if (watched) attemptAddress = null;
                    showMessage(nameOf(device) + " tersambung. Saat streaming, perangkat ini mengontrol Mac.");
                } else if (state == BluetoothProfile.STATE_DISCONNECTED && previous == BluetoothProfile.STATE_CONNECTING) {
                    boolean instant = watched && android.os.SystemClock.uptimeMillis() - attemptStartedAt < INSTANT_FAILURE_MS;
                    if (watched) attemptAddress = null;
                    if (instant) {
                        showRomRefusal(device);
                    } else {
                        showMessage(nameOf(device) + " tidak menjawab. Pastikan perangkat menyala dan dekat, "
                                + "tekan sembarang tombolnya, lalu ketuk Hubungkan lagi.");
                    }
                }
            } else if (BluetoothAdapter.ACTION_STATE_CHANGED.equals(action)) {
                if (bt.adapter.isEnabled() && hasPermissions(false)) bt.open(BluetoothActivity.this);
            }
            refresh();
        }
    };

    /** A freshly bonded keyboard or mouse: open its HID link, as Android's Settings would. */
    private void connectSoon(final BluetoothDevice device) {
        ui.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (bt.connectionState(device) == BluetoothProfile.STATE_CONNECTED) {
                    showMessage(nameOf(device) + " tersambung. Saat streaming, perangkat ini mengontrol Mac.");
                } else if (bt.hasHidProfile()) {
                    if (bt.connect(device)) watchAttempt(device);
                }
                refresh();
            }
        }, CONNECT_AFTER_BOND_MS);
    }

    // ---- Rendering ----

    private void refresh() {
        if (!bt.isAvailable()) return;
        boolean enabled = bt.adapter.isEnabled();
        boolean discovering = isDiscovering();
        boolean showAll = showAllCheck.isChecked();
        enableButton.setVisibility(enabled ? View.GONE : View.VISIBLE);
        scanButton.setEnabled(enabled);
        scanButton.setText(discovering ? "Berhenti mencari" : "Cari perangkat");
        scanProgress.setVisibility(discovering ? View.VISIBLE : View.GONE);
        int connected = 0;
        for (BluetoothDevice d : bt.connectedDevices()) {
            if (BluetoothKinds.worthListing(BluetoothHid.kindOf(d, null), true)) connected++;
        }
        if (!enabled) {
            stateText.setText("Bluetooth mati.");
        } else if (!hasPermissions(false)) {
            stateText.setText("Bluetooth aktif · izin Perangkat sekitar belum diberikan.");
        } else {
            stateText.setText("Bluetooth aktif · " + (connected == 0 ? "belum ada keyboard/mouse tersambung"
                    : connected + " keyboard/mouse tersambung"));
        }

        Set<BluetoothDevice> bonded;
        try {
            bonded = enabled ? bt.adapter.getBondedDevices() : Collections.<BluetoothDevice>emptySet();
        } catch (SecurityException e) {
            bonded = Collections.emptySet();
        }
        final Map<BluetoothDevice, Integer> pairedKinds = new LinkedHashMap<>();
        final Map<BluetoothDevice, String> pairedNames = new LinkedHashMap<>();
        List<BluetoothDevice> paired = new ArrayList<>();
        for (BluetoothDevice d : bonded) {
            int kind = BluetoothHid.kindOf(d, null);
            if (showAll || BluetoothKinds.worthListing(kind, true)) {
                paired.add(d);
                pairedKinds.put(d, kind);
                pairedNames.put(d, nameOf(d));
            }
        }
        Collections.sort(paired, new Comparator<BluetoothDevice>() {
            @Override
            public int compare(BluetoothDevice a, BluetoothDevice b) {
                int ra = BluetoothKinds.sortRank(pairedKinds.get(a));
                int rb = BluetoothKinds.sortRank(pairedKinds.get(b));
                if (ra != rb) return ra - rb;
                return pairedNames.get(a).compareToIgnoreCase(pairedNames.get(b));
            }
        });
        pairedList.removeAllViews();
        for (BluetoothDevice d : paired) pairedList.addView(pairedRow(d, pairedKinds.get(d), pairedNames.get(d)));
        pairedEmpty.setVisibility(paired.isEmpty() ? View.VISIBLE : View.GONE);
        pairedEmpty.setText(enabled ? "Belum ada keyboard atau mouse yang dipasangkan." : "Nyalakan Bluetooth untuk melihat perangkat.");

        List<Found> nearby = new ArrayList<>();
        for (Found f : found.values()) {
            if (bonded.contains(f.device)) continue;
            if (showAll || BluetoothKinds.worthListing(f.kind, f.name != null)) nearby.add(f);
        }
        Collections.sort(nearby, new Comparator<Found>() {
            @Override
            public int compare(Found a, Found b) {
                int ra = BluetoothKinds.sortRank(a.kind);
                int rb = BluetoothKinds.sortRank(b.kind);
                if (ra != rb) return ra - rb;
                return foundName(a).compareToIgnoreCase(foundName(b));
            }
        });
        nearbyList.removeAllViews();
        for (Found f : nearby) nearbyList.addView(nearbyRow(f));
        nearbyEmpty.setVisibility(nearby.isEmpty() ? View.VISIBLE : View.GONE);
        nearbyEmpty.setText(discovering ? "Mencari… nyalakan mode pairing di perangkat."
                : "Ketuk Cari perangkat untuk menemukan mouse atau keyboard di sekitar.");
    }

    private View pairedRow(final BluetoothDevice device, int kind, String name) {
        int state = bt.connectionState(device);
        String status;
        switch (state) {
            case BluetoothProfile.STATE_CONNECTED: status = "Tersambung"; break;
            case BluetoothProfile.STATE_CONNECTING: status = "Menyambung…"; break;
            case BluetoothProfile.STATE_DISCONNECTING: status = "Memutus…"; break;
            default: status = "Tidak tersambung";
        }
        LinearLayout row = row(BluetoothKinds.icon(kind) + "  " + name,
                BluetoothKinds.label(kind) + " · " + status + " · " + device.getAddress(),
                state == BluetoothProfile.STATE_CONNECTED ? 0xFF81C784 : 0xFF90A4AE);
        if (state == BluetoothProfile.STATE_CONNECTED) {
            row.addView(action("Putuskan", new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    disconnect(device);
                }
            }));
        } else if (state != BluetoothProfile.STATE_CONNECTING) {
            row.addView(action("Hubungkan", new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    connect(device);
                }
            }));
        }
        row.addView(action("Lupakan", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                confirmForget(device);
            }
        }));
        return row;
    }

    private View nearbyRow(Found f) {
        final BluetoothDevice device = f.device;
        int kind = f.kind;
        boolean bonding = bondState(device) == BluetoothDevice.BOND_BONDING;
        String signal = f.rssi != 0 && f.rssi != Short.MIN_VALUE ? " · " + f.rssi + " dBm" : "";
        LinearLayout row = row(BluetoothKinds.icon(kind) + "  " + foundName(f),
                BluetoothKinds.label(kind) + (bonding ? " · memasangkan…" : "") + signal + " · " + device.getAddress(),
                0xFF90A4AE);
        Button pair = action(bonding ? "Memasangkan…" : "Pasangkan", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                pair(device);
            }
        });
        pair.setEnabled(!bonding);
        row.addView(pair);
        return row;
    }

    private static int bondState(BluetoothDevice device) {
        try {
            return device.getBondState();
        } catch (SecurityException e) {
            return BluetoothDevice.BOND_NONE;
        }
    }

    private static String foundName(Found f) {
        return f.name != null ? f.name : f.device.getAddress();
    }

    private String nameOf(BluetoothDevice device) {
        Found f = found.get(device.getAddress());
        if (f != null && f.name != null) return f.name;
        String name = safeName(device);
        return name != null ? name : device.getAddress();
    }

    private static String safeName(BluetoothDevice device) {
        try {
            String name = device.getName();
            return name == null || name.trim().isEmpty() ? null : name;
        } catch (SecurityException e) {
            return null;
        }
    }

    private void showMessage(String message) {
        messageText.setText(message);
        messageText.setVisibility(message == null ? View.GONE : View.VISIBLE);
    }

    private void showFallback(String message) {
        new AlertDialog.Builder(this)
                .setMessage(message)
                .setNegativeButton("Tutup", null)
                .setPositiveButton("Buka Pengaturan", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        openSystemSettings();
                    }
                })
                .show();
    }

    // ---- Layout (built in code: one screen, no reuse) ----

    private View buildContent() {
        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(0xFF101418);
        scroll.setFillViewport(true);
        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(dp(32), dp(20), dp(32), dp(24));
        scroll.addView(col, new ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        TextView title = text("Mouse & keyboard Bluetooth", 26, 0xFFFFFFFF);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        header.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        header.addView(action("Selesai", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                finish();
            }
        }));
        col.addView(header);
        col.addView(text("Pasangkan mouse atau keyboard ke tablet. Saat streaming, klik, scroll, dan ketikan dari "
                + "perangkat itu langsung mengontrol Mac di layar RevDesk.", 15, 0xFF90A4AE));

        stateText = text("", 16, 0xFFECEFF1);
        stateText.setPadding(0, dp(12), 0, 0);
        col.addView(stateText);

        messageText = text("", 15, 0xFFFFE0B2);
        messageText.setBackgroundColor(0xFF33291A);
        messageText.setPadding(dp(10), dp(8), dp(10), dp(8));
        messageText.setVisibility(View.GONE);
        LinearLayout.LayoutParams msgLp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        msgLp.topMargin = dp(8);
        col.addView(messageText, msgLp);

        LinearLayout buttons = new LinearLayout(this);
        buttons.setOrientation(LinearLayout.HORIZONTAL);
        buttons.setGravity(Gravity.CENTER_VERTICAL);
        buttons.setPadding(0, dp(8), 0, 0);
        enableButton = action("Nyalakan Bluetooth", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                enableBluetooth();
            }
        });
        buttons.addView(enableButton);
        scanButton = action("Cari perangkat", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                toggleScan();
            }
        });
        buttons.addView(scanButton);
        scanProgress = new ProgressBar(this);
        scanProgress.setIndeterminate(true);
        scanProgress.setVisibility(View.GONE);
        buttons.addView(scanProgress, new LinearLayout.LayoutParams(dp(28), dp(28)));
        View spacer = new View(this);
        buttons.addView(spacer, new LinearLayout.LayoutParams(0, 1, 1));
        buttons.addView(action("Pengaturan Bluetooth Android", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openSystemSettings();
            }
        }));
        col.addView(buttons);

        col.addView(section("Terpasang di tablet"));
        pairedList = new LinearLayout(this);
        pairedList.setOrientation(LinearLayout.VERTICAL);
        col.addView(pairedList);
        pairedEmpty = text("", 14, 0xFF78909C);
        col.addView(pairedEmpty);

        col.addView(section("Perangkat di sekitar"));
        nearbyList = new LinearLayout(this);
        nearbyList.setOrientation(LinearLayout.VERTICAL);
        col.addView(nearbyList);
        nearbyEmpty = text("", 14, 0xFF78909C);
        col.addView(nearbyEmpty);

        col.addView(section("Pilihan"));
        showAllCheck = check("Tampilkan semua jenis perangkat Bluetooth", PREF_SHOW_ALL, false);
        col.addView(showAllCheck);
        CheckBox swap = check("Tukar Ctrl ↔ ⌘ Command: Ctrl+C di keyboard = ⌘C di Mac (disarankan: Android memakai "
                + "⌘/Windows + huruf untuk pintasannya sendiri, mis. ⌘C membuka Kontak)", PREF_SWAP_CTRL_CMD, SWAP_CTRL_CMD_DEFAULT);
        col.addView(swap);
        col.addView(text("Mouse: penunjuk mengikuti posisi mouse di gambar, klik kiri/kanan dan roda scroll diteruskan. "
                + "Keyboard: semua tombol huruf, angka, panah, F1–F12, dan pengubah (⇧ ⌃ ⌥ ⌘) diteruskan; "
                + "tombol volume tetap untuk tablet. Saat bilah keyboard virtual terbuka, ketikan masuk ke bilah itu.",
                13, 0xFF78909C));

        col.addView(section("Kontrol penuh Mac"));
        fullStatus = text("Memeriksa revdesk-inputd…", 15, 0xFFECEFF1);
        col.addView(fullStatus);
        col.addView(check("Mouse & keyboard Bluetooth mengontrol seluruh Mac (layar MacBook juga) saat streaming",
                PREF_FULL_CONTROL, true));
        col.addView(check("Tukar Ctrl ↔ ⌘ di mode ini (untuk keyboard PC)", PREF_FULL_SWAP_CTRL_CMD, false));
        col.addView(text("Saat streaming, tablet mengambil alih mouse/keyboard dari Android: hanya ada satu kursor (kursor Mac), "
                + "kursor bebas pindah ke layar MacBook, trackpad Mac tetap menggerakkan kursor yang sama, dan ⌘C dkk. "
                + "langsung sampai ke Mac. Begitu streaming berhenti, mouse kembali jadi mouse tablet. Butuh revdesk-inputd "
                + "(sekali pasang: bash android-app/tools/install-inputd.sh).", 13, 0xFF78909C));
        return scroll;
    }

    private void showDaemon(boolean connected, List<InputDaemonClient.Device> devices) {
        if (fullStatus == null) return;
        if (!connected) {
            fullStatus.setText("revdesk-inputd belum terpasang atau tidak berjalan: mouse hanya mengontrol layar tablet.");
            fullStatus.setTextColor(0xFFFFCC80);
            return;
        }
        StringBuilder sb = new StringBuilder("revdesk-inputd aktif · ");
        if (devices.isEmpty()) {
            sb.append("belum ada mouse/keyboard tersambung");
        } else {
            for (int i = 0; i < devices.size(); i++) {
                InputDaemonClient.Device d = devices.get(i);
                if (i > 0) sb.append(", ");
                sb.append(d.kind == InputdLines.KIND_MOUSE ? "🖱 " : d.kind == InputdLines.KIND_KEYBOARD ? "⌨ " : "⌨🖱 ")
                        .append(d.name);
            }
        }
        fullStatus.setText(sb.toString());
        fullStatus.setTextColor(0xFF81C784);
    }

    private CheckBox check(String label, final String pref, boolean def) {
        final CheckBox box = new CheckBox(this);
        box.setText(label);
        box.setTextColor(0xFFECEFF1);
        box.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        box.setChecked(prefs.getBoolean(pref, def));
        box.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                prefs.edit().putBoolean(pref, box.isChecked()).apply();
                refresh();
            }
        });
        return box;
    }

    private LinearLayout row(String title, String detail, int detailColor) {
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setPadding(dp(10), dp(6), dp(4), dp(6));
        row.setBackgroundColor(0xFF1A2229);
        LinearLayout texts = new LinearLayout(this);
        texts.setOrientation(LinearLayout.VERTICAL);
        texts.addView(text(title, 17, 0xFFFFFFFF));
        texts.addView(text(detail, 13, detailColor));
        row.addView(texts, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(6);
        row.setLayoutParams(lp);
        return row;
    }

    private Button action(String label, View.OnClickListener onClick) {
        Button b = new Button(this, null, android.R.attr.borderlessButtonStyle);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextColor(0xFF4FC3F7);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        b.setOnClickListener(onClick);
        return b;
    }

    private TextView section(String label) {
        TextView t = text(label.toUpperCase(java.util.Locale.ROOT), 13, 0xFF80CBC4);
        t.setPadding(0, dp(18), 0, dp(2));
        return t;
    }

    private TextView text(String s, int sp, int color) {
        TextView t = new TextView(this);
        t.setText(s);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        return t;
    }

    private int dp(int v) {
        return Math.round(v * getResources().getDisplayMetrics().density);
    }
}
