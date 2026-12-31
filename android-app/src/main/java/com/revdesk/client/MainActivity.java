package com.revdesk.client;

import android.animation.ValueAnimator;
import android.app.Activity;
import android.app.AlertDialog;
import android.app.Dialog;
import android.content.Context;
import android.content.DialogInterface;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.drawable.ColorDrawable;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.os.Process;
import android.os.SystemClock;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.text.TextUtils;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.Choreographer;
import android.view.GestureDetector;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.InputDevice;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.PointerIcon;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.CompoundButton;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.PopupWindow;
import android.widget.RadioGroup;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;
import android.widget.Toast;
import java.net.InetAddress;
import java.net.SocketException;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.security.SecureRandom;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.Map;

/**
 * Connect panel, fullscreen video, touch control and HUD.
 *
 * <p>Threads: the UI lives on the main thread; ControlClient and UdpVideoReceiver call back on
 * their own threads and hand frames straight to the decoder there (never through the main thread).
 * Touches are recognized on the main thread and leave through ControlClient's writer thread.
 * The PIN only ever lives in memory.
 */
public final class MainActivity extends Activity implements SurfaceHolder.Callback, ControlClient.Listener,
        UdpVideoReceiver.FrameCallback, H264DecoderRenderer.Callback, DiscoveryClient.Listener {

    private static final String PREFS = "revdesk";
    private static final int[] BITRATES = {500, 1_000, 1_500, 2_500, 4_000, 6_000, 8_000, 12_000};
    private static final int[] FPS_OPTIONS = {15, 30, 60};
    private static final long UDP_SILENCE_FALLBACK_NS = 3_000_000_000L;
    private static final long REMOTE_UDP_SILENCE_FALLBACK_NS = 6_000_000_000L;
    private static final int MAX_TOUCH_POINTERS = 10;
    private static final int REQ_SCAN_QR = 201;
    private static final int REQ_MIC_PERMISSION = 202;
    private static final int REQ_CAMERA_PERMISSION = 203;
    private static final float ZOOM_MIN = 1.0f;
    /** A touch older than this is no longer what the keyboard is for: do not follow it. */
    private static final long KBD_FOLLOW_TOUCH_MS = 60_000;
    /** Room kept between a followed point and the compose bar. */
    private static final float KBD_FOLLOW_MARGIN_DP = 56f;
    private static final long KBD_WATCH_MS = 80;
    private static final float ZOOM_MAX = 4.0f;
    private static final float ZOOM_SNAP = 1.03f;
    private static final float ZOOM_STEP = 0.5f;
    /** Out of sight with the link down (Mac asleep or gone): the CPU stays awake this long to get it back. */
    private static final long BACKGROUND_RECONNECT_WAKE_MS = 2 * 60_000L;
    /** Back in RevDesk: say what is happening only if the picture takes longer than this. */
    private static final long RETURN_HINT_DELAY_MS = 700;
    private static final String RETURN_HINT = "Showing the Mac screen…";

    /** Network threads get display-level priority; the frame path gets the highest an app may ask for. */
    private static final ThreadConfigurator PRIORITIES = new ThreadConfigurator() {
        @Override
        public void configure(String role) {
            int priority = VIDEO_RECEIVER.equals(role) ? Process.THREAD_PRIORITY_URGENT_DISPLAY : Process.THREAD_PRIORITY_DISPLAY;
            try {
                Process.setThreadPriority(priority);
            } catch (RuntimeException e) {
                Process.setThreadPriority(Process.THREAD_PRIORITY_DISPLAY);
            }
        }
    };

    /** Everything needed to (re)connect, except the PIN or passphrase. */
    private static final class Request {
        final Protocol.Endpoint endpoint;
        final String host;
        final int port;
        final boolean tcp;
        final int fps;
        final int bitrateKbps;
        final String decoder;
        /** The tablet's touches should control the Mac. */
        final boolean touch;
        /** Remote / VPN / WSS mode: wider timeouts and WAN-friendly fallback window. */
        final boolean remoteMode;

        Request(Protocol.Endpoint endpoint, boolean tcp, int fps, int bitrateKbps, String decoder, boolean touch, boolean remoteMode) {
            this.endpoint = endpoint;
            this.host = endpoint.displayHost();
            this.port = endpoint.port;
            this.tcp = endpoint.useWebSocket || tcp;
            this.fps = fps;
            this.bitrateKbps = bitrateKbps;
            this.decoder = decoder;
            this.touch = touch;
            this.remoteMode = endpoint.useWebSocket || remoteMode;
        }

        Request withTcp() {
            return new Request(endpoint, true, fps, bitrateKbps, decoder, touch, remoteMode);
        }

        Request withParams(int newFps, int newBitrateKbps) {
            return new Request(endpoint, tcp, newFps, newBitrateKbps, decoder, touch, remoteMode);
        }
    }

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final Map<String, DiscoveryClient.DiscoveredHost> hosts = new LinkedHashMap<>();

    private SharedPreferences prefs;
    private FrameLayout root;
    private SurfaceView video;
    private TextView overlay;
    private View hud;
    private TextView hudText;
    private Button hudMode;
    private Button hudKeyboard;
    private Button hudRemote;
    /** The File & Terminal page over the video (RemotePanel). */
    private RemotePanel remotePanel;
    /** What the tablet copies goes to the Mac's clipboard while the Mac's switch allows it. */
    private MacClipboard macClipboard;
    /** A file picker of the File & Terminal page is open: its result belongs to the page. */
    private boolean remotePickerOpen;
    private Button hudAudio;
    private Button hudLock;
    private Button lockBadge;
    private Button hudZoomToggle;
    private Button hudZoomOut;
    private Button hudZoomReset;
    private Button hudZoomIn;
    private Button hudFps;
    private Button hudBitrate;
    private Button kbdFab;
    private Dialog kbdDialog;
    private EditText kbdInput;
    /** Mac key row above the virtual keyboard: sticky modifiers and the keys they press. */
    private final MacKeyRow macKeys = new MacKeyRow();
    private View kbdMacRow;
    private Button kbdSendButton;
    private Button kbdDirectButton;
    private Button kbdCopyButton;
    private Button kbdPasteButton;
    private Button kbdUndoButton;
    private Button kbdSelectAllButton;
    private final Button[] kbdModifierButtons = new Button[4];
    /** In direct typing mode, each keystroke goes to the Mac without tapping Send. */
    private boolean kbdDirect;
    /** The input box takes raw keystrokes (no suggestions) while typing directly or a modifier waits. */
    private boolean kbdRawInput;
    /** Whether the input box is set up for typing directly (sentinel and hint). */
    private boolean kbdInputDirect;
    /** Set while RevDesk itself changes the input box, so its watcher ignores the change. */
    private boolean kbdEditing;
    /** Kept in the box while typing directly, so the soft keyboard's ⌫ has something to delete. */
    private static final String KBD_SENTINEL = "\u200B";
    private static final int KBD_INPUT_COMPOSE = InputType.TYPE_CLASS_TEXT
            | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES | InputType.TYPE_TEXT_FLAG_MULTI_LINE;
    private static final int KBD_INPUT_RAW = InputType.TYPE_CLASS_TEXT
            | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;
    private View panel;
    private View sidebar;
    private View navPair;
    private ImageView navPairIcon;
    private TextView navPairLabel;
    private View navSettings;
    private ImageView navSettingsIcon;
    private TextView navSettingsLabel;
    private LinearLayout sidebarHostsList;
    private TextView sidebarHostsEmpty;
    private ScrollView pairPage;
    private ScrollView settingsPage;
    private LinearLayout homeColumns;
    private View pairColumn;
    private View clientsColumn;
    private TextView clientsCount;
    private PopupWindow hostMenu;
    private boolean settingsTabActive;
    private int lastHomeLayoutKey = -1;
    private TextView status;
    private LinearLayout hostList;
    private TextView hostEmpty;
    private LinearLayout savedHostsList;
    private TextView savedHostsEmpty;
    private EditText hostInput;
    private EditText portInput;
    private TextView publicIpWarning;
    private TextView tunnelTransportNote;
    private TextView usbTransportNote;
    private LinearLayout pairedMacsList;
    private TextView pairedMacsEmpty;
    private CompoundButton autoConnectCheck;
    private Map<String, String> hostAliases = new LinkedHashMap<>();
    /** Replaced (never mutated) on the UI thread; read by the control thread for keys. */
    private volatile List<PairedMacsStore.Entry> pairedMacs = new ArrayList<>();
    /** Painted Mac being connected by Connect / auto-connect, until AUTH_OK: Bonjour may still find it elsewhere. */
    private PairedMacsStore.Entry pairedTarget;
    /** LAN paired Mac this stream belongs to: if the link drops, look for it over Bonjour again. */
    private PairedMacsStore.Entry pairedSession;
    /** Pairing id of the Mac currently authenticated on this stream (for live hostRoutes updates). */
    private volatile String activePairedHostId;
    /** How long Connect waits for the Mac to show up over Bonjour before trying its saved address. */
    private static final long PAIRED_DISCOVERY_WAIT_MS = 3_000;
    private final Runnable pairedFallback = new Runnable() {
        @Override
        public void run() {
            PairedMacsStore.Entry entry = pairedTarget;
            if (entry == null || streaming) return;
            if (entry.lastHost.isEmpty()) {
                // Keep waiting: discovery connects as soon as the Mac appears.
                showInfo(entry.name + " is not visible on the network yet. Make sure RevDesk is running on the Mac. The tablet will connect when it appears.");
                return;
            }
            connectPairedAt(entry, entry.lastHost, entry.lastPort);
        }
    };
    private TextView pinLabel;
    private EditText pinInput;
    private CheckBox remoteCheck;
    private RadioGroup transportGroup;
    private View transportUdp;
    private RadioGroup fpsGroup;
    private RadioGroup bitrateGroup;
    private Spinner resolutionSpinner;
    private Spinner decoderSpinner;
    private CheckBox touchCheck;
    private CheckBox keyboardCheck;
    private CheckBox zoomCheck;
    private CheckBox audioCheck;
    private final List<String> decoderNames = new ArrayList<>();
    private List<SavedHostsStore.Entry> savedHosts = new ArrayList<>();

    private ControlClient control;
    private UdpVideoReceiver receiver;
    private H264DecoderRenderer decoder;
    private AudioPlayer audioPlayer;
    /** The tablet's microphone for the Mac's "RevDesk Mic" input, started only when the Mac asks. */
    private final MicCapture micCapture = new MicCapture();
    private boolean micWanted;
    private CameraStreamer cameraStreamer;
    /** What the Mac last asked of the camera while it wants it on; null when off. */
    private Protocol.CameraRequest cameraWanted;
    private boolean cameraPermissionAsked;
    /** Asked once per app run: a refusal is not asked again on every reconnect. */
    private boolean micPermissionAsked;
    /** The Mac asked while RevDesk was out of sight: ask for the permission once the user is back. */
    private boolean micAskOnReturn;
    private boolean cameraAskOnReturn;
    private int micState = Protocol.MIC_OFF;
    private DiscoveryClient discovery;
    private WifiManager.WifiLock wifiLock;
    private TouchGestures gestures;
    private final int[] touchIds = new int[MAX_TOUCH_POINTERS];
    private final float[] touchXs = new float[MAX_TOUCH_POINTERS];
    private final float[] touchYs = new float[MAX_TOUCH_POINTERS];

    // Main-thread state.
    private boolean streaming;
    /**
     * Between onStop and onStart: nothing shows the picture, so the Mac pauses its video, but the
     * session stays logged in for an instant return. Read by the frame threads.
     */
    private volatile boolean inBackground;
    /** Between onResume and onPause; out of it, the CPU and Wi-Fi are held for the session (updateBackgroundLocks). */
    private boolean resumed;
    /** The control link is logged in (STATE_CONNECTED), as last heard on the main thread. */
    private boolean linkUp;
    /** What the Mac last heard from us about pausing video; every new session starts unpaused. */
    private boolean videoPauseSent;
    /** elapsedRealtime when the link was last not up, for BACKGROUND_RECONNECT_WAKE_MS. */
    private long linkDownAtMs;
    /** The Mac's name for the session notification (the address until it tells us). */
    private String sessionMacName = "Mac";
    /** decoder.framesRendered() when RevDesk came back to the screen (returnHint). */
    private long framesAtReturn;
    /** SessionService was started for this stream and not yet stopped. */
    private boolean sessionServiceOn;
    /**
     * Held only while RevDesk is not in front (updateBackgroundLocks): with the screen off, keeps the
     * CPU awake so the pings that keep the session alive still go out.
     */
    private PowerManager.WakeLock backgroundWake;
    /** Held with backgroundWake: keeps Wi-Fi associated with the screen off (older Android; a no-op from API 29). */
    private WifiManager.WifiLock backgroundWifi;
    private boolean firstFrameShown;
    private boolean trackpadMode = true;
    private boolean keyboardEnabled = true;
    private boolean zoomEnabled = true;
    private boolean audioEnabled;
    private float zoomScale = 1.0f;
    private float zoomPanX;
    private float zoomPanY;
    private boolean kbdOpen;
    /** Top of the compose bar in `root` pixels while it is open, -1 otherwise. */
    private float kbdTop = -1f;
    /** How far the picture slides up out from behind the keyboard (KeyboardPan), never positive. */
    private float kbdPanY;
    /** Follow the last touched point up above the keyboard until the user scrolls themselves. */
    private boolean kbdFollow;
    private boolean kbdHintShown;
    private ValueAnimator kbdPanAnimator;
    /** Last absolute touch on the Mac's picture, wire units across the video (touch mode), -1 if none. */
    private int lastTouchWireY = -1;
    private long lastTouchAt;
    private boolean wasWsEndpoint;
    private String sessionPin;
    /** Routes from an all-in-one QR or a saved Mac, waiting for the next onConnectClicked. */
    private List<ControlClient.Route> pendingRoutes;
    /** Routes the running session falls back through (null: just request.endpoint). */
    private List<ControlClient.Route> sessionRoutes;
    private Request request;
    private int currentFps;
    private int currentBitrate;
    private long hudLastNs;
    private long hudLastRendered;
    private long hudLastBytes;
    private int hudTicks;
    /** The host's Protocol.INPUT_* state for this session. */
    private int inputState = Protocol.INPUT_UNAVAILABLE;
    /** The host's Protocol.AUDIO_* state for this session. */
    private int audioState = Protocol.AUDIO_UNAVAILABLE;
    /** The Mac's own keyboard / trackpad lock, as last reported by the host (Protocol.LOCK_*). */
    private int lockState = Protocol.LOCK_UNAVAILABLE;
    /** Last input state explained in a toast since the user pressed Connect. */
    private int announcedInputState = -1;
    private boolean gestureFrameScheduled;
    /** The host presses physical keys forwarded from a Bluetooth keyboard (FEATURE_HARDWARE_KEYBOARD). */
    private volatile boolean hostTakesHardwareKeys;
    /** The host runs Windows (FEATURE_WINDOWS_HOST); macOS hosts never set this bit. */
    private volatile boolean hostIsWindows;
    /** The host moves the macOS cursor from raw mouse counts (FEATURE_MOUSE_REL). */
    private volatile boolean hostTakesMouseRel;
    /** revdesk-inputd: grabs the tablet's Bluetooth mice / keyboards for "Full Mac control". */
    private InputDaemonClient inputDaemon;
    private volatile boolean daemonConnected;
    private volatile List<InputDaemonClient.Device> daemonDevices = new ArrayList<>();
    /** Grabbed devices go to the Mac right now (read on the daemon client's thread). */
    private volatile boolean fullControl;
    private volatile boolean fullControlSwap;
    private volatile int rawButtonsHeld;
    private final LinuxKeyboard linuxKeyboard = new LinuxKeyboard();
    private boolean windowFocused = true;
    /** macOS key codes the tablet sent as pressed and not yet released. */
    private final java.util.Set<Integer> heldMacKeys = new java.util.HashSet<>();
    private MouseInput mouse;

    // Written by network threads.
    private volatile int videoWidth = Protocol.DEFAULT_WIDTH;
    private volatile int videoHeight = Protocol.DEFAULT_HEIGHT;
    private volatile int transport = Protocol.TRANSPORT_UDP;
    private volatile int rttMs = -1;
    private volatile long videoConfigAtNs;
    private volatile long udpBytesAtVideoConfig;
    private volatile long tcpBytes;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        setContentView(R.layout.activity_main);
        prefs = getSharedPreferences(PREFS, Context.MODE_PRIVATE);

        root = (FrameLayout) findViewById(R.id.root);
        video = (SurfaceView) findViewById(R.id.video);
        overlay = (TextView) findViewById(R.id.overlay);
        hud = findViewById(R.id.hud);
        hudText = (TextView) findViewById(R.id.hudText);
        hudMode = (Button) findViewById(R.id.hudMode);
        hudKeyboard = (Button) findViewById(R.id.hudKeyboard);
        hudRemote = (Button) findViewById(R.id.hudRemote);
        remotePanel = new RemotePanel(this, new RemotePanel.Host() {
            @Override
            public void sendRemote(int type, byte[] payload) {
                control.sendRemote(type, payload);
            }

            @Override
            public void startPicker(Intent intent, int requestCode) {
                try {
                    remotePickerOpen = true;
                    startActivityForResult(intent, requestCode);
                } catch (android.content.ActivityNotFoundException e) {
                    remotePickerOpen = false;
                    android.widget.Toast.makeText(MainActivity.this, "No app on the tablet can open this.",
                            android.widget.Toast.LENGTH_LONG).show();
                }
            }

            @Override
            public void closePanel() {
                closeRemotePanel();
            }
        });
        root.addView(remotePanel.view, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));
        hudAudio = (Button) findViewById(R.id.hudAudio);
        hudLock = (Button) findViewById(R.id.hudLock);
        lockBadge = (Button) findViewById(R.id.lockBadge);
        hudZoomToggle = (Button) findViewById(R.id.hudZoomToggle);
        hudZoomOut = (Button) findViewById(R.id.hudZoomOut);
        hudZoomReset = (Button) findViewById(R.id.hudZoomReset);
        hudZoomIn = (Button) findViewById(R.id.hudZoomIn);
        hudFps = (Button) findViewById(R.id.hudFps);
        hudBitrate = (Button) findViewById(R.id.hudBitrate);
        kbdFab = (Button) findViewById(R.id.kbdFab);
        panel = findViewById(R.id.panel);
        sidebar = findViewById(R.id.sidebar);
        navPair = findViewById(R.id.navPair);
        navPairIcon = (ImageView) findViewById(R.id.navPairIcon);
        navPairLabel = (TextView) findViewById(R.id.navPairLabel);
        navSettings = findViewById(R.id.navSettings);
        navSettingsIcon = (ImageView) findViewById(R.id.navSettingsIcon);
        navSettingsLabel = (TextView) findViewById(R.id.navSettingsLabel);
        sidebarHostsList = (LinearLayout) findViewById(R.id.sidebarHostsList);
        sidebarHostsEmpty = (TextView) findViewById(R.id.sidebarHostsEmpty);
        pairPage = (ScrollView) findViewById(R.id.pairPage);
        settingsPage = (ScrollView) findViewById(R.id.settingsPage);
        homeColumns = (LinearLayout) findViewById(R.id.homeColumns);
        pairColumn = findViewById(R.id.pairColumn);
        clientsColumn = findViewById(R.id.clientsColumn);
        clientsCount = (TextView) findViewById(R.id.clientsCount);
        status = (TextView) findViewById(R.id.status);
        hostList = (LinearLayout) findViewById(R.id.hostList);
        hostEmpty = (TextView) findViewById(R.id.hostEmpty);
        savedHostsList = (LinearLayout) findViewById(R.id.savedHostsList);
        savedHostsEmpty = (TextView) findViewById(R.id.savedHostsEmpty);
        pairedMacsList = (LinearLayout) findViewById(R.id.pairedMacsList);
        pairedMacsEmpty = (TextView) findViewById(R.id.pairedMacsEmpty);
        autoConnectCheck = (CompoundButton) findViewById(R.id.autoConnectCheck);
        hostInput = (EditText) findViewById(R.id.hostInput);
        portInput = (EditText) findViewById(R.id.portInput);
        publicIpWarning = (TextView) findViewById(R.id.publicIpWarning);
        tunnelTransportNote = (TextView) findViewById(R.id.tunnelTransportNote);
        usbTransportNote = (TextView) findViewById(R.id.usbTransportNote);
        pinLabel = (TextView) findViewById(R.id.pinLabel);
        pinInput = (EditText) findViewById(R.id.pinInput);
        remoteCheck = (CheckBox) findViewById(R.id.remoteCheck);
        transportGroup = (RadioGroup) findViewById(R.id.transportGroup);
        transportUdp = findViewById(R.id.transportUdp);
        fpsGroup = (RadioGroup) findViewById(R.id.fpsGroup);
        bitrateGroup = (RadioGroup) findViewById(R.id.bitrateGroup);
        resolutionSpinner = (Spinner) findViewById(R.id.resolutionSpinner);
        decoderSpinner = (Spinner) findViewById(R.id.decoderSpinner);
        touchCheck = (CheckBox) findViewById(R.id.touchCheck);
        keyboardCheck = (CheckBox) findViewById(R.id.keyboardCheck);
        zoomCheck = (CheckBox) findViewById(R.id.zoomCheck);
        audioCheck = (CheckBox) findViewById(R.id.audioCheck);

        video.getHolder().addCallback(this);
        control = new ControlClient(PRIORITIES);
        control.setPairingKeys(new PairingKeysImpl());
        control.setMicSupported(true);
        control.setCameraSupported(getPackageManager().hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY));
        control.setRemoteAccessSupported(true);
        control.setClipboardSupported(true);
        control.setHostRoutesSupported(true);
        macClipboard = new MacClipboard(this, control);
        receiver = new UdpVideoReceiver(PRIORITIES);
        decoder = new H264DecoderRenderer(this);
        audioPlayer = new AudioPlayer();
        discovery = new DiscoveryClient(this);
        wifiLock = createWifiLock();
        backgroundWifi = createBackgroundWifiLock();
        PowerManager power = (PowerManager) getSystemService(Context.POWER_SERVICE);
        if (power != null) {
            backgroundWake = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "RevDesk:session");
            backgroundWake.setReferenceCounted(false);
        }
        SessionService.setController(sessionController);
        mouse = new MouseInput(mouseSink);
        inputDaemon = new InputDaemonClient(daemonListener);
        gestures = new TouchGestures(touchSink, ViewConfiguration.get(this).getScaledTouchSlop(),
                ViewConfiguration.getLongPressTimeout(), getResources().getDisplayMetrics().density);

        setUpResolutionChoices();
        setUpDecoderChoices();
        restoreSettings();
        hostAliases = HostDirectory.parseAliases(prefs.getString(HostDirectory.PREF_HOST_ALIASES, ""));
        pairedMacs = PairedMacsStore.parse(prefs.getString("paired_macs", ""));
        boolean autoMigrated = prefs.getBoolean(HostDirectory.PREF_AUTO_CONNECT_V2, false);
        boolean autoConnect = HostDirectory.shouldAutoConnect(
                autoMigrated, prefs.getBoolean(HostDirectory.PREF_AUTO_CONNECT, false));
        if (!autoMigrated) {
            prefs.edit()
                    .putBoolean(HostDirectory.PREF_AUTO_CONNECT_V2, true)
                    .putBoolean(HostDirectory.PREF_AUTO_CONNECT, false)
                    .apply();
        }
        autoConnectCheck.setChecked(autoConnect);
        autoConnectCheck.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                prefs.edit()
                        .putBoolean(HostDirectory.PREF_AUTO_CONNECT_V2, true)
                        .putBoolean(HostDirectory.PREF_AUTO_CONNECT, autoConnectCheck.isChecked())
                        .apply();
            }
        });
        navPair.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showHomeTab(false);
            }
        });
        navSettings.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                showHomeTab(true);
            }
        });
        findViewById(R.id.navAddHostBtn).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                focusAddHost();
            }
        });
        panel.addOnLayoutChangeListener(new View.OnLayoutChangeListener() {
            @Override
            public void onLayoutChange(View v, int l, int t, int r, int b, int ol, int ot, int or, int ob) {
                updateResponsiveHomeLayout(r - l);
            }
        });
        showHomeTab(false);
        refreshHostViews();
        syncEndpointMode(false);
        if (savedInstanceState == null && autoConnect && !pairedMacs.isEmpty()) {
            final PairedMacsStore.Entry last = PairedMacsStore.sorted(pairedMacs).get(0);
            ui.postDelayed(new Runnable() {
                @Override
                public void run() {
                    if (!streaming) connectToPaired(last);
                }
            }, 700);
        }
        gestures.setMode(trackpadMode ? TouchGestures.MODE_TRACKPAD : TouchGestures.MODE_TOUCH);
        gestures.setZoomEnabled(zoomEnabled);

        findViewById(R.id.saveHostButton).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                promptSaveHost();
            }
        });
        hostInput.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {}
            @Override public void afterTextChanged(Editable s) {
                syncEndpointMode(true);
            }
        });
        remoteCheck.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                boolean remote = remoteCheck.isChecked();
                if (remote) {
                    transportGroup.check(R.id.transportTcp);
                    fpsGroup.check(R.id.fps30);
                    bitrateGroup.check(R.id.bitrate1000);
                    audioCheck.setChecked(false);
                }
                updatePinInputMode();
            }
        });

        findViewById(R.id.connectButton).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onConnectClicked();
            }
        });
        findViewById(R.id.usbConnectButton).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                hostInput.setText("127.0.0.1");
                portInput.setText(String.valueOf(Protocol.DEFAULT_PORT));
                remoteCheck.setChecked(false);
                transportGroup.check(R.id.transportTcp);
                fpsGroup.check(R.id.fps60);
                syncEndpointMode(false);
                if (Protocol.isValidSecret(pinInput.getText().toString().trim()) || !pairedMacs.isEmpty()) {
                    // PIN already typed: "USB cable" means "connect over the cable now".
                    onConnectClicked();
                    return;
                }
                pinInput.requestFocus();
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) imm.showSoftInput(pinInput, InputMethodManager.SHOW_IMPLICIT);
                showInfo(getString(R.string.usb_hint));
            }
        });
        findViewById(R.id.bluetoothButton).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startActivity(new Intent(MainActivity.this, BluetoothActivity.class));
            }
        });
        findViewById(R.id.scanQrButton).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startActivityForResult(new Intent(MainActivity.this, ScanQrActivity.class), REQ_SCAN_QR);
            }
        });
        // "Done" on the keyboard (or Enter) after typing the PIN connects right away.
        pinInput.setOnEditorActionListener(new TextView.OnEditorActionListener() {
            @Override
            public boolean onEditorAction(TextView v, int actionId, KeyEvent event) {
                boolean enter = event != null && event.getKeyCode() == KeyEvent.KEYCODE_ENTER;
                if (actionId == EditorInfo.IME_ACTION_DONE || enter) {
                    if (!enter || event.getAction() == KeyEvent.ACTION_DOWN) onConnectClicked();
                    return true;
                }
                return false;
            }
        });
        findViewById(R.id.hudDisconnect).setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                stopStreaming(null, true);
            }
        });
        hudMode.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                trackpadMode = !trackpadMode;
                gestures.setMode(trackpadMode ? TouchGestures.MODE_TRACKPAD : TouchGestures.MODE_TOUCH);
                prefs.edit().putBoolean("trackpad_mode", trackpadMode).apply();
                Toast.makeText(MainActivity.this,
                        trackpadMode ? "Trackpad mode: swipe anywhere with one finger to move the pointer."
                                : "Touch mode: tap or drag directly on the display.",
                        Toast.LENGTH_SHORT).show();
                updateHud();
            }
        });
        hudRemote.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openRemotePanel();
            }
        });
        hudKeyboard.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                setKeyboardEnabled(!keyboardEnabled);
                updateHud();
            }
        });
        hudAudio.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                setAudioEnabled(!audioEnabled);
                updateHud();
            }
        });
        hudLock.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                // The host answers with INPUT_LOCK_STATUS; the UI follows that, never the request.
                if (lockSupported()) control.sendSetInputLock(!Protocol.isLocked(lockState));
            }
        });
        lockBadge.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (lockSupported()) control.sendSetInputLock(false);
            }
        });
        hudZoomToggle.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                setZoomEnabled(!zoomEnabled);
                Toast.makeText(MainActivity.this,
                        zoomEnabled ? "Pinch to zoom is on. Pinch with two fingers to zoom."
                                : "Zoom is off. The display is back to 1.0×.",
                        Toast.LENGTH_SHORT).show();
                updateHud();
            }
        });
        hudZoomOut.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                stepZoom(-ZOOM_STEP);
            }
        });
        hudZoomReset.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                resetZoom();
            }
        });
        hudZoomIn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                stepZoom(ZOOM_STEP);
            }
        });
        kbdFab.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openKeyboardBar();
            }
        });
        hudFps.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                int next = FPS_OPTIONS[0];
                for (int i = 0; i < FPS_OPTIONS.length; i++) {
                    if (FPS_OPTIONS[i] == currentFps) next = FPS_OPTIONS[(i + 1) % FPS_OPTIONS.length];
                }
                changeParams(next, currentBitrate);
            }
        });
        hudBitrate.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                int next = BITRATES[0];
                for (int i = 0; i < BITRATES.length; i++) {
                    if (BITRATES[i] == currentBitrate) next = BITRATES[(i + 1) % BITRATES.length];
                }
                changeParams(currentFps, next);
            }
        });

        final GestureDetector hudGestures = new GestureDetector(this, new GestureDetector.SimpleOnGestureListener() {
            @Override
            public boolean onDown(MotionEvent e) {
                return true;
            }

            @Override
            public boolean onDoubleTap(MotionEvent e) {
                toggleHud();
                return true;
            }
        });
        // All touches go through the stationary root container so zoom transforms on `video`
        // never shift MotionEvent coordinates mid-gesture (zero feedback oscillation).
        root.setOnTouchListener(new View.OnTouchListener() {
            @Override
            public boolean onTouch(View v, MotionEvent event) {
                if (touchControlsMac()) return onVideoTouch(v, event);
                return hudGestures.onTouchEvent(event);
            }
        });
        root.addOnLayoutChangeListener(new View.OnLayoutChangeListener() {
            @Override
            public void onLayoutChange(View v, int l, int t, int r, int b, int ol, int ot, int or, int ob) {
                layoutVideo();
            }
        });
        showPanel(null);
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (remotePickerOpen) {
            remotePickerOpen = false;
            remotePanel.onActivityResult(requestCode, resultCode, data);
            return;
        }
        if (requestCode != REQ_SCAN_QR || resultCode != RESULT_OK || data == null) return;
        String raw = data.getStringExtra(ScanQrActivity.EXTRA_QR_TEXT);
        QrPayload payload = QrPayload.decodeURI(raw);
        if (payload == null) {
            showStatus(getString(R.string.qr_invalid));
            return;
        }
        pendingRoutes = payload.routes.size() > 1 ? routesFromQr(payload) : null;
        if (payload.endpoint.useWebSocket) {
            hostInput.setText(payload.host);
            portInput.setText(String.valueOf(payload.port));
            transportGroup.check(R.id.transportTcp);
            fpsGroup.check(R.id.fps30);
            bitrateGroup.check(R.id.bitrate1000);
            audioCheck.setChecked(false);
        } else if (QrPayload.MODE_USB.equals(payload.mode)) {
            hostInput.setText(payload.host);
            portInput.setText(String.valueOf(payload.port));
            remoteCheck.setChecked(false);
            transportGroup.check(R.id.transportTcp);
            fpsGroup.check(R.id.fps60);
        } else {
            hostInput.setText(payload.host);
            portInput.setText(String.valueOf(payload.port));
            remoteCheck.setChecked(payload.remoteMode);
            if (payload.remoteMode) {
                transportGroup.check(R.id.transportTcp);
                fpsGroup.check(R.id.fps30);
                bitrateGroup.check(R.id.bitrate1000);
                audioCheck.setChecked(false);
            } else {
                transportGroup.check(R.id.transportUdp);
            }
        }
        syncEndpointMode(false);
        pinInput.setText(payload.secret);
        onConnectClicked();
    }

    @Override
    protected void onStart() {
        super.onStart();
        boolean wasHidden = inBackground;
        inBackground = false;
        if (wasHidden && streaming) sessionToForeground();
    }

    @Override
    protected void onResume() {
        super.onResume();
        resumed = true;
        updateBackgroundLocks();
        inputDaemon.start();
        if (!streaming) startDiscovery();
    }

    @Override
    protected void onPause() {
        // Another app, a dialog or the shade takes the input: let go of whatever is held on the Mac.
        // The session itself stays (onStop pauses only its video).
        resumed = false;
        if (streaming) {
            stopTouch();
            releaseHardwareInput();
        }
        // Already here, not only in onStop: on some devices the screen going off only pauses RevDesk,
        // and the CPU must not sleep under the session.
        updateBackgroundLocks();
        discovery.stop();
        dismissHostMenu();
        updateFullControl();
        inputDaemon.stop(); // the daemon releases every device as the socket closes
        super.onPause();
    }

    @Override
    protected void onStop() {
        inBackground = true;
        if (streaming) sessionToBackground();
        super.onStop();
    }

    @Override
    protected void onDestroy() {
        stopStreaming(null, false);
        ui.removeCallbacks(stopSessionServiceIfIdle);
        stopSessionService();
        SessionService.clearController(sessionController);
        macClipboard.release();
        receiver.close();
        discovery.stop();
        super.onDestroy();
    }

    /**
     * RevDesk left the screen (Home, another app, the screen off) but is not closed: the Mac stops
     * sending video and the session stays logged in, so coming back shows the Mac at once.
     */
    private void sessionToBackground() {
        Log.i("RevDesk", "RevDesk moved to the background: the session stays connected, and video is paused");
        closeKeyboardBar();
        stopTouch();
        releaseHardwareInput();
        ui.removeCallbacks(hudTicker);
        ui.removeCallbacks(returnHint);
        syncVideoPause();
        if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
        updateBackgroundLocks();
    }

    private void sessionToForeground() {
        Log.i("RevDesk", "RevDesk returned to the foreground: resuming video without reconnecting");
        updateBackgroundLocks();
        if (wifiLock != null) wifiLock.acquire();
        enterImmersive();
        // The picture comes with the next keyframe (surfaceChanged asks for it); say so only if it is slow.
        framesAtReturn = decoder.framesRendered();
        ui.removeCallbacks(returnHint);
        ui.postDelayed(returnHint, RETURN_HINT_DELAY_MS);
        syncVideoPause();
        hudLastNs = System.nanoTime();
        hudLastRendered = decoder.framesRendered();
        hudLastBytes = transport == Protocol.TRANSPORT_UDP ? receiver.bytesReceived() : tcpBytes;
        ui.removeCallbacks(hudTicker);
        ui.postDelayed(hudTicker, 1_000);
        if (micAskOnReturn) {
            micAskOnReturn = false;
            if (micWanted) applyMicWanted();
        }
        if (cameraAskOnReturn) {
            cameraAskOnReturn = false;
            if (cameraWanted != null) applyCameraWanted(cameraWanted);
        }
    }

    /** Until a frame is drawn after coming back: a note if that is slow, gone once the Mac shows. */
    private final Runnable returnHint = new Runnable() {
        @Override
        public void run() {
            if (!streaming || inBackground) return;
            boolean ours = overlay.getVisibility() == View.VISIBLE && RETURN_HINT.contentEquals(overlay.getText());
            if (decoder.framesRendered() > framesAtReturn) {
                if (ours) overlay.setVisibility(View.GONE);
                return;
            }
            // Behind the File & Terminal page, or with a reconnect message up, there is nothing to add.
            if (linkUp && !remotePanel.isShowing() && overlay.getVisibility() != View.VISIBLE) showOverlay(RETURN_HINT);
            ui.postDelayed(this, 250);
        }
    };

    /**
     * The Mac sends video only while the tablet shows it: not behind the File & Terminal page, not
     * while RevDesk is out of sight. A Mac without that page (older host) keeps sending; the frames
     * are then dropped here.
     */
    private void syncVideoPause() {
        if (!streaming || !remotePanel.hostOffersRemote()) return;
        boolean paused = remotePanel.isShowing() || inBackground;
        if (paused == videoPauseSent) return;
        videoPauseSent = paused;
        // No "UDP blocked" verdict from a pause's silence, nor from a VIDEO_CONFIG that slipped in
        // just before it: the Mac sends a new VIDEO_CONFIG when it resumes, which starts the check again.
        videoConfigAtNs = 0;
        control.sendRemote(Protocol.MSG_SET_VIDEO_PAUSED, new byte[] {(byte) (paused ? 1 : 0)});
    }

    /**
     * Not in front, the session must survive the screen going off: the CPU stays awake for the
     * pings, and Wi-Fi stays associated. A link that is down lets go after a while, so a Mac that
     * went away does not keep the tablet awake all night.
     */
    private void updateBackgroundLocks() {
        ui.removeCallbacks(backgroundLockCheck);
        long downFor = SystemClock.elapsedRealtime() - linkDownAtMs;
        boolean hold = streaming && !resumed && (linkUp || downFor < BACKGROUND_RECONNECT_WAKE_MS);
        if (hold) {
            if (backgroundWake != null && !backgroundWake.isHeld()) backgroundWake.acquire();
            if (backgroundWifi != null && !backgroundWifi.isHeld()) backgroundWifi.acquire();
            if (!linkUp) ui.postDelayed(backgroundLockCheck, BACKGROUND_RECONNECT_WAKE_MS - downFor + 1_000);
        } else {
            if (backgroundWake != null && backgroundWake.isHeld()) backgroundWake.release();
            if (backgroundWifi != null && backgroundWifi.isHeld()) backgroundWifi.release();
        }
    }

    private final Runnable backgroundLockCheck = new Runnable() {
        @Override
        public void run() {
            updateBackgroundLocks();
        }
    };

    private void setLinkUp(boolean up) {
        if (up == linkUp) return;
        linkUp = up;
        macClipboard.setLinkUp(up);
        if (!up) linkDownAtMs = SystemClock.elapsedRealtime();
        updateBackgroundLocks();
        updateSessionNotification();
    }

    // ---- SessionService: the session outlives the screen, not the task ----

    private final SessionService.Controller sessionController = new SessionService.Controller() {
        @Override
        public void onDisconnectRequested() {
            if (streaming) stopStreaming(null, true);
        }

        @Override
        public void onTaskRemoved() {
            // Closed from Recents: the session ends with RevDesk (the activity is finishing too).
            stopStreaming(null, false);
        }
    };

    private void startSessionService() {
        ui.removeCallbacks(stopSessionServiceIfIdle);
        if (sessionServiceOn) {
            updateSessionNotification();
            return;
        }
        if (inBackground) return; // Android 12+ refuses it out of sight; a stream restarted there keeps none
        sessionServiceOn = SessionService.start(getApplicationContext(), sessionTitle(), sessionText());
    }

    /** A new mic or camera permission: the service takes that type on (only while RevDesk is in front). */
    private void refreshSessionService() {
        if (sessionServiceOn && !inBackground) SessionService.start(getApplicationContext(), sessionTitle(), sessionText());
    }

    private void stopSessionService() {
        if (!sessionServiceOn) return;
        sessionServiceOn = false;
        SessionService.stop(getApplicationContext());
    }

    /** After stopStreaming: unless a stream started again at once (TCP fallback, the Mac found elsewhere), the session is over. */
    private final Runnable stopSessionServiceIfIdle = new Runnable() {
        @Override
        public void run() {
            if (!streaming) stopSessionService();
        }
    };

    private void updateSessionNotification() {
        if (sessionServiceOn) SessionService.update(getApplicationContext(), sessionTitle(), sessionText());
    }

    private String sessionTitle() {
        return linkUp ? "Connected to " + sessionMacName : "Connecting to " + sessionMacName + "…";
    }

    private String sessionText() {
        return "Tap to return to the Mac screen. Dismiss RevDesk from Recents to disconnect.";
    }

    // Deprecated from API 33 (OnBackInvokedCallback); it is the back API on the SM-T285's API 25.
    @SuppressWarnings("deprecation")
    @Override
    public void onBackPressed() {
        if (remotePanel.isShowing()) {
            if (!remotePanel.onBackPressed()) closeRemotePanel();
        } else if (kbdOpen) {
            closeKeyboardBar();
        } else if (streaming) {
            stopStreaming(null, true);
        } else if (hostMenu != null && hostMenu.isShowing()) {
            dismissHostMenu();
        } else if (settingsTabActive) {
            showHomeTab(false);
        } else {
            super.onBackPressed();
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        // A system shortcut or dialog took the keys: their releases will never reach us.
        if (!hasFocus && streaming) releaseHardwareInput();
        if (hasFocus && streaming) enterImmersive();
        // Android 10+ lets RevDesk read the clipboard only with the focus: a copy made in another app goes now.
        macClipboard.onFocusChanged(hasFocus);
        // The notification shade or a dialog needs the mouse: hand it back to Android meanwhile.
        windowFocused = hasFocus;
        updateFullControl();
    }

    // ---- Connect panel ----

    private void onConnectClicked() {
        String rawHost = hostInput.getText().toString().trim();
        String lowerHost = rawHost.toLowerCase(Locale.US);
        boolean looksLikeWs = lowerHost.startsWith("wss://") || lowerHost.startsWith("ws://");
        String pin = pinInput.getText().toString().trim();
        int port;
        try {
            port = Integer.parseInt(portInput.getText().toString().trim());
        } catch (NumberFormatException e) {
            port = looksLikeWs ? (lowerHost.startsWith("wss://") ? 443 : 80) : -1;
        }
        if (rawHost.isEmpty()) {
            showStatus("Enter the computer's IP address or wss:// URL, or select it from the list.");
            return;
        }
        if (!looksLikeWs && (port < 1 || port > 65_535)) {
            showStatus("Invalid port (default " + Protocol.DEFAULT_PORT + ").");
            return;
        }
        Protocol.Endpoint endpoint = Protocol.parseEndpoint(rawHost, looksLikeWs ? 443 : port);
        if (endpoint == null) {
            showStatus(lowerHost.startsWith("ws://")
                    ? "Unencrypted ws:// URLs are allowed only for loopback addresses. Use wss://…"
                    : "Invalid address or wss:// URL.");
            return;
        }
        if (pin.isEmpty() && !pairedMacs.isEmpty()) {
            // Key-only: the Mac proves it remembers this tablet, or tells us to enter the PIN.
        } else if (endpoint.useWebSocket) {
            if (!Protocol.isValidTunnelSecret(pin)) {
                showStatus("A tunnel passphrase must be 12–128 characters without control characters.");
                return;
            }
        } else if (!Protocol.isValidSecret(pin)) {
            showStatus(remoteCheck.isChecked()
                    ? "Enter a 6-digit PIN or a 12–128 character passphrase without control characters."
                    : "Enter the 6-digit PIN shown in RevDesk on the computer.");
            return;
        }
        int fpsId = fpsGroup.getCheckedRadioButtonId();
        int fps = fpsId == R.id.fps15 ? 15 : fpsId == R.id.fps30 ? 30 : 60;
        int bitrate = bitrateFromChoice(bitrateGroup.getCheckedRadioButtonId());
        boolean tcp = endpoint.useWebSocket || transportGroup.getCheckedRadioButtonId() == R.id.transportTcp;
        int decoderIndex = decoderSpinner.getSelectedItemPosition();
        String decoderName = decoderIndex > 0 && decoderIndex <= decoderNames.size() ? decoderNames.get(decoderIndex - 1) : "";
        boolean touch = touchCheck.isChecked();
        boolean kbd = keyboardCheck.isChecked();
        boolean zoom = zoomCheck.isChecked();
        boolean audio = audioCheck.isChecked();
        boolean remote = endpoint.useWebSocket || remoteCheck.isChecked();
        keyboardEnabled = kbd;
        zoomEnabled = zoom;
        gestures.setZoomEnabled(zoom);
        audioEnabled = audio;

        String resolution = DisplayPreset.keyAt(resolutionSpinner.getSelectedItemPosition());
        String savedHost = endpoint.displayHost();
        prefs.edit().putString("host", savedHost).putInt("port", endpoint.port).putBoolean("tcp", tcp).putInt("fps", fps)
                .putInt("bitrate", bitrate).putString("resolution", resolution).putString("decoder", decoderName).putBoolean("touch", touch)
                .putBoolean("keyboard_enabled", kbd).putBoolean("zoom_enabled", zoom).putBoolean("audio_enabled", audio)
                .putBoolean("remote_mode", remote)
                .apply(); // never the PIN or passphrase
        sessionPin = pin;
        List<ControlClient.Route> routes = pendingRoutes;
        pendingRoutes = null;
        sessionRoutes = routes != null && routes.size() > 1
                && routes.get(0).endpoint.displayHost().equals(endpoint.displayHost())
                && routes.get(0).endpoint.port == endpoint.port ? routes : null;
        announcedInputState = -1;
        startStreaming(new Request(endpoint, tcp, fps, bitrate, decoderName, touch, remote));
    }

    private static int bitrateFromChoice(int id) {
        if (id == R.id.bitrate500) return 500;
        if (id == R.id.bitrate1000) return 1_000;
        if (id == R.id.bitrate1500) return 1_500;
        if (id == R.id.bitrate4000) return 4_000;
        if (id == R.id.bitrate6000) return 6_000;
        if (id == R.id.bitrate8000) return 8_000;
        if (id == R.id.bitrate12000) return 12_000;
        return 2_500;
    }

    private void restoreSettings() {
        hostInput.setText(prefs.getString("host", ""));
        portInput.setText(String.valueOf(prefs.getInt("port", Protocol.DEFAULT_PORT)));
        remoteCheck.setChecked(prefs.getBoolean("remote_mode", false));
        transportGroup.check(prefs.getBoolean("tcp", false) ? R.id.transportTcp : R.id.transportUdp);
        int fps = prefs.getInt("fps", 60);
        fpsGroup.check(fps == 15 ? R.id.fps15 : fps == 30 ? R.id.fps30 : R.id.fps60);
        int bitrate = prefs.getInt("bitrate", Protocol.DEFAULT_BITRATE_KBPS);
        bitrateGroup.check(bitrate == 500 ? R.id.bitrate500
                : bitrate == 1_000 ? R.id.bitrate1000
                : bitrate == 1_500 ? R.id.bitrate1500
                : bitrate == 4_000 ? R.id.bitrate4000
                : bitrate == 6_000 ? R.id.bitrate6000
                : bitrate == 8_000 ? R.id.bitrate8000
                : bitrate == 12_000 ? R.id.bitrate12000
                : R.id.bitrate2500);
        resolutionSpinner.setSelection(DisplayPreset.indexForKey(prefs.getString("resolution", DisplayPreset.KEY_AUTO)));
        int index = decoderNames.indexOf(prefs.getString("decoder", ""));
        decoderSpinner.setSelection(index < 0 ? 0 : index + 1);
        touchCheck.setChecked(prefs.getBoolean("touch", true));
        keyboardEnabled = prefs.getBoolean("keyboard_enabled", true);
        kbdDirect = prefs.getBoolean("keyboard_direct", false);
        keyboardCheck.setChecked(keyboardEnabled);
        zoomEnabled = prefs.getBoolean("zoom_enabled", true);
        zoomCheck.setChecked(zoomEnabled);
        audioEnabled = prefs.getBoolean("audio_enabled", false);
        audioCheck.setChecked(audioEnabled);
        trackpadMode = prefs.getBoolean("trackpad_mode", true);
        savedHosts = SavedHostsStore.deserialize(prefs.getString("saved_hosts", ""));
    }

    private boolean isCurrentWsEndpoint() {
        Protocol.Endpoint ep = Protocol.parseEndpoint(hostInput.getText().toString(), 443);
        return ep != null && ep.useWebSocket;
    }

    private void syncEndpointMode(boolean applyDefaultsOnTransition) {
        String raw = hostInput.getText().toString().trim();
        Protocol.Endpoint ep = Protocol.parseEndpoint(raw, 443);
        boolean isWs = ep != null && ep.useWebSocket;
        boolean isLoopback = !isWs && Protocol.isLoopbackHost(raw);

        if (isWs) {
            remoteCheck.setChecked(true);
            remoteCheck.setEnabled(false);
            transportGroup.check(R.id.transportTcp);
            transportUdp.setEnabled(false);
            tunnelTransportNote.setVisibility(View.VISIBLE);
            usbTransportNote.setVisibility(View.GONE);
            portInput.setText(String.valueOf(ep.port));
            portInput.setEnabled(false);
            if (applyDefaultsOnTransition && !wasWsEndpoint) {
                fpsGroup.check(R.id.fps30);
                bitrateGroup.check(R.id.bitrate1000);
                audioCheck.setChecked(false);
            }
        } else if (isLoopback) {
            remoteCheck.setEnabled(true);
            transportGroup.check(R.id.transportTcp);
            transportUdp.setEnabled(false);
            tunnelTransportNote.setVisibility(View.GONE);
            usbTransportNote.setVisibility(View.VISIBLE);
            portInput.setEnabled(true);
            if (applyDefaultsOnTransition && wasWsEndpoint) {
                portInput.setText(String.valueOf(Protocol.DEFAULT_PORT));
            }
        } else {
            remoteCheck.setEnabled(true);
            transportUdp.setEnabled(true);
            tunnelTransportNote.setVisibility(View.GONE);
            usbTransportNote.setVisibility(View.GONE);
            portInput.setEnabled(true);
            if (applyDefaultsOnTransition && wasWsEndpoint) {
                portInput.setText(String.valueOf(Protocol.DEFAULT_PORT));
            }
        }
        wasWsEndpoint = isWs;
        updatePinInputMode();
        updatePublicIpWarning();
    }

    private void updatePinInputMode() {
        boolean isWs = isCurrentWsEndpoint();
        boolean remote = isWs || remoteCheck.isChecked();
        pinLabel.setText(isWs ? R.string.pin_label_tunnel : (remote ? R.string.pin_label_remote : R.string.pin_label));
        pinInput.setHint(isWs ? R.string.pin_hint_tunnel : (remote ? R.string.pin_hint_remote : R.string.pin_hint));
        pinInput.setInputType(remote
                ? (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD)
                : (InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD));
    }

    private void updatePublicIpWarning() {
        String raw = hostInput.getText().toString().trim();
        String lower = raw.toLowerCase(Locale.US);
        if (lower.startsWith("wss://") || lower.startsWith("ws://")) {
            publicIpWarning.setVisibility(View.GONE);
            return;
        }
        String host = Protocol.normalizeHost(raw);
        boolean warn = !host.isEmpty() && !Protocol.isPrivateOrOverlayAddress(host);
        publicIpWarning.setVisibility(warn ? View.VISIBLE : View.GONE);
    }

    // ---- Remembered Macs (pairing) ----

    /** USB and VPN/WSS use TCP; LAN keeps UDP (the user's transport choice still applies). */
    private static List<ControlClient.Route> routesFromQr(QrPayload payload) {
        List<ControlClient.Route> routes = new ArrayList<>();
        for (QrPayload r : payload.routes) {
            boolean usb = QrPayload.MODE_USB.equals(r.mode);
            boolean remote = QrPayload.MODE_REMOTE.equals(r.mode) || QrPayload.MODE_WSS.equals(r.mode);
            routes.add(new ControlClient.Route(r.endpoint, usb || remote, remote));
        }
        return routes;
    }

    private void savePairedMacs() {
        prefs.edit().putString("paired_macs", PairedMacsStore.serialize(pairedMacs)).apply();
    }

    private void saveHostAliases() {
        prefs.edit().putString(HostDirectory.PREF_HOST_ALIASES, HostDirectory.serializeAliases(hostAliases)).apply();
    }

    private String displayNameOf(PairedMacsStore.Entry entry) {
        return HostDirectory.resolveDisplayName(entry.hostIdHex, entry.name, hostAliases);
    }

    private boolean isPairedSession(PairedMacsStore.Entry entry) {
        return streaming && pairedSession != null && pairedSession.hostIdHex.equalsIgnoreCase(entry.hostIdHex);
    }

    private int statusOfPaired(PairedMacsStore.Entry entry) {
        return HostDirectory.statusOf(isPairedSession(entry), discoveredFor(entry) != null, entry.lastKind);
    }

    private void showHomeTab(boolean settingsTab) {
        settingsTabActive = settingsTab;
        pairPage.setVisibility(settingsTab ? View.GONE : View.VISIBLE);
        settingsPage.setVisibility(settingsTab ? View.VISIBLE : View.GONE);
        navPair.setBackgroundResource(settingsTab ? R.drawable.bg_nav_item : R.drawable.bg_nav_item_active);
        navPairIcon.setColorFilter(settingsTab ? 0xFFA3A3A3 : 0xFFE08B6F);
        navPairLabel.setTextColor(settingsTab ? 0xFFA3A3A3 : 0xFFE08B6F);
        navPairLabel.setTypeface(null, settingsTab ? android.graphics.Typeface.NORMAL : android.graphics.Typeface.BOLD);
        navSettings.setBackgroundResource(settingsTab ? R.drawable.bg_nav_item_active : R.drawable.bg_nav_item);
        navSettingsIcon.setColorFilter(settingsTab ? 0xFFE08B6F : 0xFFA3A3A3);
        navSettingsLabel.setTextColor(settingsTab ? 0xFFE08B6F : 0xFFA3A3A3);
        navSettingsLabel.setTypeface(null, settingsTab ? android.graphics.Typeface.BOLD : android.graphics.Typeface.NORMAL);
    }

    private void focusAddHost() {
        showHomeTab(false);
        pairPage.post(new Runnable() {
            @Override
            public void run() {
                pairPage.scrollTo(0, 0);
                hostInput.requestFocus();
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) imm.showSoftInput(hostInput, InputMethodManager.SHOW_IMPLICIT);
            }
        });
    }

    private void updateResponsiveHomeLayout(int widthPx) {
        if (widthPx <= 0) return;
        float density = getResources().getDisplayMetrics().density;
        int totalDp = Math.round(widthPx / density);
        boolean compactSidebar = totalDp < 760;
        int sidebarWidthDp = compactSidebar ? 182 : 216;
        int mainAreaDp = totalDp - sidebarWidthDp;
        boolean stacked = mainAreaDp < 620;
        int layoutKey = (compactSidebar ? 2 : 0) | (stacked ? 1 : 0);
        if (layoutKey == lastHomeLayoutKey) return;
        lastHomeLayoutKey = layoutKey;

        LinearLayout.LayoutParams sidebarParams = (LinearLayout.LayoutParams) sidebar.getLayoutParams();
        sidebarParams.width = Math.round(sidebarWidthDp * density);
        sidebar.setLayoutParams(sidebarParams);

        homeColumns.setOrientation(stacked ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams pairParams = (LinearLayout.LayoutParams) pairColumn.getLayoutParams();
        LinearLayout.LayoutParams clientsParams = (LinearLayout.LayoutParams) clientsColumn.getLayoutParams();
        int gap = Math.round(16 * density);
        if (stacked) {
            pairParams.width = ViewGroup.LayoutParams.MATCH_PARENT;
            pairParams.weight = 0f;
            pairParams.setMarginEnd(0);
            pairParams.bottomMargin = gap;
            clientsParams.width = ViewGroup.LayoutParams.MATCH_PARENT;
            clientsParams.weight = 0f;
        } else {
            pairParams.width = 0;
            pairParams.weight = 1f;
            pairParams.setMarginEnd(gap);
            pairParams.bottomMargin = 0;
            clientsParams.width = 0;
            clientsParams.weight = 1.15f;
        }
        pairColumn.setLayoutParams(pairParams);
        clientsColumn.setLayoutParams(clientsParams);
    }

    private void dismissHostMenu() {
        if (hostMenu != null) {
            hostMenu.dismiss();
            hostMenu = null;
        }
    }

    private void refreshHostViews() {
        renderPairedMacs();
        renderHosts();
        renderSavedHosts();
        renderSidebarHosts();
    }

    private byte[] loadOrCreateDeviceId() {
        byte[] id = DevicePairing.unhex(prefs.getString("device_id", ""));
        if (id == null || id.length != DevicePairing.ID_SIZE) {
            id = new byte[DevicePairing.ID_SIZE];
            new SecureRandom().nextBytes(id);
            prefs.edit().putString("device_id", DevicePairing.hex(id)).apply();
        }
        return id;
    }

    /**
     * * A Mac last reached on the LAN is looked up over Bonjour first, so a new
     * DHCP address does not leave the tablet knocking on yesterday's IP; the saved address is the
     * fallback, and a Mac that shows up elsewhere while that attempt is still connecting takes over.
     */
    private void connectToPaired(PairedMacsStore.Entry entry) {
        ui.removeCallbacks(pairedFallback);
        pairedTarget = null;
        if (!PairedMacsStore.findsOnLan(entry)) {
            if (entry.lastHost.isEmpty()) {
                showInfo("No address yet for " + entry.name + ". Select a Mac or enter its address, then tap Connect.");
                return;
            }
            connectPairedAt(entry, entry.lastHost, entry.lastPort);
            return;
        }
        pairedTarget = entry;
        DiscoveryClient.DiscoveredHost found = discoveredFor(entry);
        if (found != null) {
            connectPairedAt(entry, found.host, found.port);
            return;
        }
        if (!streaming) {
            if (!discovery.isRunning()) discovery.start(this); // keeps the list it already has
            showInfo("Searching for " + entry.name + " on the network…");
        }
        ui.postDelayed(pairedFallback, PAIRED_DISCOVERY_WAIT_MS);
    }

    private DiscoveryClient.DiscoveredHost discoveredFor(PairedMacsStore.Entry entry) {
        for (DiscoveryClient.DiscoveredHost host : hosts.values()) {
            if (PairedMacsStore.matchesDiscovered(entry, host.hostIdHex, host.name)) return host;
        }
        return null;
    }

    private void connectPairedAt(PairedMacsStore.Entry entry, String host, int port) {
        ui.removeCallbacks(pairedFallback);
        Protocol.Endpoint firstEp = Protocol.parseEndpoint(host, port);
        if (firstEp != null && !entry.routes.isEmpty()) {
            boolean remote = !"LAN".equals(entry.lastKind) && !"USB".equals(entry.lastKind) && entry.remotePreset;
            boolean tcpFirst = firstEp.useWebSocket || Protocol.isLoopbackHost(firstEp.host) || remote;
            ControlClient.Route given = new ControlClient.Route(firstEp, tcpFirst, remote);
            boolean foundOnLan = !host.equals(entry.lastHost) || port != entry.lastPort; // Bonjour found it
            // A Bonjour find goes first; otherwise the remembered routes in QR order (USB, LAN, VPN,
            // WSS), so a Mac last reached over WSS is still reached over LAN when back at home.
            List<ControlClient.Route> routes = PairedMacsStore.routesToTry(entry, foundOnLan ? given : null);
            if (!foundOnLan) routes = PairedMacsStore.routesToTry(entry.withRoutes(entry.routes
                    + PairedMacsStore.encodeRoutes(java.util.Collections.singletonList(given))), null);
            if (routes.size() > 1) {
                pendingRoutes = routes;
                host = routes.get(0).endpoint.useWebSocket ? routes.get(0).endpoint.displayHost() : routes.get(0).endpoint.host;
                port = routes.get(0).endpoint.port;
            }
        }
        boolean lan = PairedMacsStore.findsOnLan(entry);
        hostInput.setText(host);
        portInput.setText(String.valueOf(port));
        remoteCheck.setChecked(entry.remotePreset);
        if ("USB".equals(entry.lastKind) || "WSS".equals(entry.lastKind)) transportGroup.check(R.id.transportTcp);
        syncEndpointMode(false);
        pinInput.setText("");
        onConnectClicked();
        if (lan && streaming) {
            // startStreaming stopped discovery; keep listening until AUTH_OK in case the Mac moved.
            pairedTarget = entry;
            pairedSession = entry;
            discovery.start(this);
        }
    }

    private void renderPairedMacs() {
        pairedMacsList.removeAllViews();
        SimpleDateFormat date = new SimpleDateFormat("dd/MM/yyyy", Locale.US);
        float density = getResources().getDisplayMetrics().density;
        int dp4 = Math.round(4 * density);
        int dp6 = Math.round(6 * density);
        int dp8 = Math.round(8 * density);
        int dp10 = Math.round(10 * density);
        int dp12 = Math.round(12 * density);
        int dp14 = Math.round(14 * density);
        int dp34 = Math.round(34 * density);
        int dp36 = Math.round(36 * density);
        int onlineCount = 0;

        for (final PairedMacsStore.Entry entry : PairedMacsStore.sorted(pairedMacs)) {
            final int hostStatus = statusOfPaired(entry);
            final String label = displayNameOf(entry);
            final boolean isOnlineOrActive = hostStatus == HostDirectory.STATUS_ONLINE
                    || hostStatus == HostDirectory.STATUS_CONNECTED;
            if (isOnlineOrActive) onlineCount++;

            LinearLayout card = new LinearLayout(this);
            card.setOrientation(LinearLayout.VERTICAL);
            card.setBackgroundResource(R.drawable.bg_card_row);
            card.setPadding(dp12, dp12, dp12, dp10);
            card.setFocusable(true);
            card.setClickable(true);
            LinearLayout.LayoutParams cardParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            cardParams.bottomMargin = dp8;
            card.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    connectToPaired(entry);
                }
            });

            LinearLayout top = new LinearLayout(this);
            top.setOrientation(LinearLayout.HORIZONTAL);
            top.setGravity(Gravity.CENTER_VERTICAL);
            top.addView(makeIconTile(R.drawable.ic_monitor, dp34, dp8));

            LinearLayout info = new LinearLayout(this);
            info.setOrientation(LinearLayout.VERTICAL);
            info.setPadding(dp10, 0, dp4, 0);

            LinearLayout titleRow = new LinearLayout(this);
            titleRow.setOrientation(LinearLayout.HORIZONTAL);
            titleRow.setGravity(Gravity.CENTER_VERTICAL);

            TextView title = new TextView(this);
            title.setText(label);
            title.setTextSize(14);
            title.setTextColor(0xFFF2F2F2);
            title.setTypeface(null, android.graphics.Typeface.BOLD);
            title.setSingleLine(true);
            title.setEllipsize(TextUtils.TruncateAt.END);
            LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(
                    0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            titleRow.addView(title, titleParams);
            titleRow.addView(makeStatusPill(hostStatus));
            info.addView(titleRow);

            TextView detail = new TextView(this);
            String endpoint = HostDirectory.endpointSummary(entry.lastHost, entry.lastPort, entry.lastKind);
            List<String> kinds = PairedMacsStore.routeKinds(entry);
            String routesSuffix = kinds.size() > 1 ? " · " + TextUtils.join(" / ", kinds) : "";
            String meta = "Paired " + date.format(new Date(entry.pairedAtMs))
                    + (endpoint.isEmpty() ? "" : " · " + endpoint) + routesSuffix;
            detail.setText(meta);
            detail.setTextSize(11.5f);
            detail.setTextColor(0xFFA3A3A3);
            detail.setSingleLine(true);
            detail.setEllipsize(TextUtils.TruncateAt.END);
            detail.setPadding(0, Math.round(2 * density), 0, 0);
            info.addView(detail);
            top.addView(info, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            ImageView edit = new ImageView(this);
            edit.setImageResource(R.drawable.ic_edit);
            edit.setColorFilter(0xFFA3A3A3);
            edit.setBackgroundResource(R.drawable.bg_nav_item);
            edit.setPadding(dp8, dp8, dp8, dp8);
            edit.setContentDescription(getString(R.string.menu_edit_name));
            edit.setFocusable(true);
            edit.setClickable(true);
            edit.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    promptRenamePaired(entry);
                }
            });
            top.addView(edit, new LinearLayout.LayoutParams(dp36, dp36));
            card.addView(top);

            LinearLayout actions = new LinearLayout(this);
            actions.setOrientation(LinearLayout.HORIZONTAL);
            actions.setGravity(Gravity.END | Gravity.CENTER_VERTICAL);
            LinearLayout.LayoutParams actionsParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            actionsParams.topMargin = dp10;

            Button connect = new Button(this);
            connect.setText(isPairedSession(entry) ? "Open" : "Connect");
            connect.setAllCaps(false);
            connect.setTextSize(12.5f);
            connect.setTypeface(null, android.graphics.Typeface.BOLD);
            connect.setPadding(dp14, 0, dp14, 0);
            connect.setMinHeight(0);
            connect.setMinimumHeight(0);
            connect.setBackgroundResource(isOnlineOrActive ? R.drawable.bg_btn_primary : R.drawable.bg_btn_secondary);
            connect.setStateListAnimator(null);
            connect.setTextColor(isOnlineOrActive ? 0xFF141414 : 0xFFF2F2F2);
            connect.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    connectToPaired(entry);
                }
            });
            LinearLayout.LayoutParams connectParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, dp36);
            actions.addView(connect, connectParams);

            Button remove = new Button(this);
            remove.setText("Remove");
            remove.setAllCaps(false);
            remove.setTextSize(12.5f);
            remove.setPadding(dp14, 0, dp14, 0);
            remove.setMinHeight(0);
            remove.setMinimumHeight(0);
            remove.setBackgroundResource(R.drawable.bg_btn_danger);
            remove.setStateListAnimator(null);
            remove.setTextColor(0xFFF87171);
            remove.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    confirmRemovePaired(entry);
                }
            });
            LinearLayout.LayoutParams removeParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, dp36);
            removeParams.setMarginStart(dp6);
            actions.addView(remove, removeParams);

            card.addView(actions, actionsParams);
            pairedMacsList.addView(card, cardParams);
        }
        clientsCount.setText(onlineCount + "/" + pairedMacs.size());
        pairedMacsEmpty.setVisibility(pairedMacs.isEmpty() ? View.VISIBLE : View.GONE);
    }

    private View makeIconTile(int iconRes, int sizePx, int padPx) {
        ImageView icon = new ImageView(this);
        icon.setImageResource(iconRes);
        icon.setColorFilter(0xFFD4D4D4);
        icon.setBackgroundResource(R.drawable.bg_icon_tile);
        icon.setPadding(padPx, padPx, padPx, padPx);
        icon.setLayoutParams(new LinearLayout.LayoutParams(sizePx, sizePx));
        return icon;
    }

    private View makeStatusPill(int status) {
        float density = getResources().getDisplayMetrics().density;
        boolean positive = status == HostDirectory.STATUS_ONLINE || status == HostDirectory.STATUS_CONNECTED;
        LinearLayout pill = new LinearLayout(this);
        pill.setOrientation(LinearLayout.HORIZONTAL);
        pill.setGravity(Gravity.CENTER_VERTICAL);
        pill.setBackgroundResource(positive ? R.drawable.bg_pill_online : R.drawable.bg_pill_offline);
        pill.setPadding(Math.round(7 * density), Math.round(2 * density),
                Math.round(8 * density), Math.round(2 * density));
        LinearLayout.LayoutParams pillParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        pillParams.setMarginStart(Math.round(6 * density));
        pill.setLayoutParams(pillParams);

        View dot = new View(this);
        dot.setBackgroundResource(positive ? R.drawable.bg_dot_online : R.drawable.bg_dot_offline);
        int dotPx = Math.round(6 * density);
        LinearLayout.LayoutParams dotParams = new LinearLayout.LayoutParams(dotPx, dotPx);
        dotParams.setMarginEnd(Math.round(5 * density));
        pill.addView(dot, dotParams);

        TextView text = new TextView(this);
        text.setText(HostDirectory.statusLabel(status));
        text.setTextSize(10.5f);
        text.setTextColor(positive ? 0xFF6EE787 : 0xFFB3B3B3);
        text.setSingleLine(true);
        pill.addView(text);
        return pill;
    }

    private void promptRenamePaired(final PairedMacsStore.Entry entry) {
        final EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setHint(entry.name);
        input.setText(displayNameOf(entry));
        input.setSelectAllOnFocus(true);
        new AlertDialog.Builder(this)
                .setTitle("Edit name")
                .setMessage("Leave blank to use the computer's own name (" + entry.name + ").")
                .setView(input)
                .setPositiveButton("Save", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        hostAliases = HostDirectory.withAlias(hostAliases, entry.hostIdHex, input.getText().toString());
                        saveHostAliases();
                        refreshHostViews();
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void confirmRemovePaired(final PairedMacsStore.Entry entry) {
        new AlertDialog.Builder(MainActivity.this)
                .setTitle("Remove " + displayNameOf(entry) + "?")
                .setMessage("Removing this pairing key requires you to enter the PIN the next time you connect. "
                        + "If you no longer use this tablet, also remove it from Saved Devices on the computer.")
                .setPositiveButton("Remove", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        pairedMacs = PairedMacsStore.remove(pairedMacs, entry.hostIdHex);
                        hostAliases = HostDirectory.withoutAlias(hostAliases, entry.hostIdHex);
                        savePairedMacs();
                        saveHostAliases();
                        refreshHostViews();
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void promptRenameSaved(final SavedHostsStore.Entry entry) {
        final EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setHint(entry.host);
        input.setText(entry.label);
        input.setSelectAllOnFocus(true);
        new AlertDialog.Builder(this)
                .setTitle("Edit name")
                .setView(input)
                .setPositiveButton("Save", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        SavedHostsStore.Entry renamed = new SavedHostsStore.Entry(
                                input.getText().toString(), entry.host, entry.port, entry.remotePreset);
                        savedHosts = SavedHostsStore.upsert(savedHosts, renamed);
                        prefs.edit().putString("saved_hosts", SavedHostsStore.serialize(savedHosts)).apply();
                        refreshHostViews();
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void confirmRemoveSaved(final SavedHostsStore.Entry entry) {
        new AlertDialog.Builder(MainActivity.this)
                .setTitle("Remove saved host?")
                .setMessage(entry.label + " (" + entry.host + ":" + entry.port + ")")
                .setPositiveButton("Remove", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        savedHosts = SavedHostsStore.remove(savedHosts, entry.host, entry.port);
                        prefs.edit().putString("saved_hosts", SavedHostsStore.serialize(savedHosts)).apply();
                        refreshHostViews();
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private boolean matchesAnyPaired(DiscoveryClient.DiscoveredHost host) {
        for (PairedMacsStore.Entry entry : pairedMacs) {
            if (PairedMacsStore.matchesDiscovered(entry, host.hostIdHex, host.name)) return true;
        }
        return false;
    }

    private void renderSidebarHosts() {
        sidebarHostsList.removeAllViews();
        float density = getResources().getDisplayMetrics().density;
        int total = 0;

        for (final PairedMacsStore.Entry entry : PairedMacsStore.sorted(pairedMacs)) {
            int st = statusOfPaired(entry);
            boolean online = st == HostDirectory.STATUS_ONLINE || st == HostDirectory.STATUS_CONNECTED;
            addSidebarHostRow(displayNameOf(entry), online, new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    showPairedContextMenu(v, entry);
                }
            });
            total++;
        }

        for (final DiscoveryClient.DiscoveredHost host : hosts.values()) {
            if (matchesAnyPaired(host)) continue;
            addSidebarHostRow(host.name, true, new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    showDiscoveredContextMenu(v, host);
                }
            });
            total++;
        }

        for (final SavedHostsStore.Entry entry : savedHosts) {
            addSidebarHostRow(entry.label, false, new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    showSavedContextMenu(v, entry);
                }
            });
            total++;
        }

        sidebarHostsEmpty.setVisibility(total == 0 ? View.VISIBLE : View.GONE);
        if (total == 0) {
            sidebarHostsEmpty.setPadding(Math.round(10 * density), Math.round(8 * density),
                    Math.round(6 * density), Math.round(4 * density));
        }
    }

    private void addSidebarHostRow(String name, boolean online, final View.OnClickListener openMenu) {
        float density = getResources().getDisplayMetrics().density;
        int dp6 = Math.round(6 * density);
        int dp8 = Math.round(8 * density);
        int dp10 = Math.round(10 * density);

        final LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(Gravity.CENTER_VERTICAL);
        row.setBackgroundResource(R.drawable.bg_nav_item);
        row.setPadding(dp10, dp6, dp6, dp6);
        row.setClickable(true);
        row.setFocusable(true);

        FrameLayout iconWrap = new FrameLayout(this);
        ImageView icon = new ImageView(this);
        icon.setImageResource(R.drawable.ic_monitor);
        icon.setColorFilter(online ? 0xFFF2F2F2 : 0xFFA3A3A3);
        int iconSize = Math.round(18 * density);
        iconWrap.addView(icon, new FrameLayout.LayoutParams(iconSize, iconSize, Gravity.CENTER));
        View dot = new View(this);
        dot.setBackgroundResource(online ? R.drawable.bg_dot_online : R.drawable.bg_dot_offline);
        int dotSize = Math.round(7 * density);
        FrameLayout.LayoutParams dotParams = new FrameLayout.LayoutParams(dotSize, dotSize, Gravity.BOTTOM | Gravity.END);
        iconWrap.addView(dot, dotParams);
        int wrapSize = Math.round(24 * density);
        row.addView(iconWrap, new LinearLayout.LayoutParams(wrapSize, wrapSize));

        TextView label = new TextView(this);
        label.setText(name);
        label.setTextSize(13);
        label.setTextColor(online ? 0xFFF2F2F2 : 0xFFB8B8B8);
        label.setSingleLine(true);
        label.setEllipsize(TextUtils.TruncateAt.END);
        LinearLayout.LayoutParams labelParams = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
        labelParams.setMarginStart(dp8);
        row.addView(label, labelParams);

        ImageView more = new ImageView(this);
        more.setImageResource(R.drawable.ic_more);
        more.setColorFilter(0xFF8A8A8A);
        more.setPadding(dp6, dp6, dp6, dp6);
        more.setContentDescription("More options");
        more.setOnClickListener(openMenu);
        int moreSize = Math.round(28 * density);
        row.addView(more, new LinearLayout.LayoutParams(moreSize, moreSize));

        row.setOnClickListener(openMenu);
        row.setOnLongClickListener(new View.OnLongClickListener() {
            @Override
            public boolean onLongClick(View v) {
                openMenu.onClick(v);
                return true;
            }
        });
        LinearLayout.LayoutParams rowParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, Math.round(40 * density));
        rowParams.bottomMargin = Math.round(2 * density);
        sidebarHostsList.addView(row, rowParams);
    }

    private LinearLayout beginContextMenu(View anchor) {
        dismissHostMenu();
        float density = getResources().getDisplayMetrics().density;
        LinearLayout container = new LinearLayout(this);
        container.setOrientation(LinearLayout.VERTICAL);
        container.setBackgroundResource(R.drawable.bg_popup_menu);
        int padV = Math.round(6 * density);
        int padH = Math.round(6 * density);
        container.setPadding(padH, padV, padH, padV);
        if (Build.VERSION.SDK_INT >= 21) container.setElevation(12 * density);

        hostMenu = new PopupWindow(container, Math.round(206 * density),
                ViewGroup.LayoutParams.WRAP_CONTENT, true);
        hostMenu.setOutsideTouchable(true);
        hostMenu.setBackgroundDrawable(new ColorDrawable(Color.TRANSPARENT));
        return container;
    }

    private void addMenuItem(LinearLayout menu, int iconRes, String label, final boolean danger, final Runnable action) {
        float density = getResources().getDisplayMetrics().density;
        int dp8 = Math.round(8 * density);
        int dp10 = Math.round(10 * density);
        LinearLayout item = new LinearLayout(this);
        item.setOrientation(LinearLayout.HORIZONTAL);
        item.setGravity(Gravity.CENTER_VERTICAL);
        item.setBackgroundResource(R.drawable.bg_nav_item);
        item.setPadding(dp10, dp8, dp10, dp8);
        item.setClickable(true);
        item.setFocusable(true);
        item.setMinimumHeight(Math.round(40 * density));

        ImageView icon = new ImageView(this);
        icon.setImageResource(iconRes);
        icon.setColorFilter(danger ? 0xFFF87171 : 0xFFE5E5E5);
        int iconPx = Math.round(17 * density);
        item.addView(icon, new LinearLayout.LayoutParams(iconPx, iconPx));

        TextView text = new TextView(this);
        text.setText(label);
        text.setTextSize(13.5f);
        text.setTextColor(danger ? 0xFFF87171 : 0xFFF2F2F2);
        LinearLayout.LayoutParams textParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        textParams.setMarginStart(dp10);
        item.addView(text, textParams);

        item.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                dismissHostMenu();
                action.run();
            }
        });
        menu.addView(item, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
    }

    private void addMenuDivider(LinearLayout menu) {
        float density = getResources().getDisplayMetrics().density;
        View line = new View(this);
        line.setBackgroundColor(0xFF333333);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, Math.round(1 * density));
        lp.topMargin = Math.round(4 * density);
        lp.bottomMargin = Math.round(4 * density);
        menu.addView(line, lp);
    }

    private void showMenuBesideAnchor(View anchor) {
        if (hostMenu == null) return;
        float density = getResources().getDisplayMetrics().density;
        hostMenu.showAsDropDown(anchor, Math.round(8 * density), Math.round(-4 * density));
    }

    private void showPairedContextMenu(View anchor, final PairedMacsStore.Entry entry) {
        LinearLayout menu = beginContextMenu(anchor);
        addMenuItem(menu, R.drawable.ic_edit, getString(R.string.menu_edit_name), false, new Runnable() {
            @Override public void run() { promptRenamePaired(entry); }
        });
        addMenuItem(menu, R.drawable.ic_key, getString(R.string.menu_add_host), false, new Runnable() {
            @Override public void run() { focusAddHost(); }
        });
        addMenuItem(menu, R.drawable.ic_monitor, getString(R.string.menu_remote_desktop), false, new Runnable() {
            @Override public void run() { connectToPaired(entry); }
        });
        if (isPairedSession(entry) && remotePanel.hostOffersRemote()) {
            addMenuItem(menu, R.drawable.ic_folder, getString(R.string.menu_file_terminal), false, new Runnable() {
                @Override public void run() { openRemotePanel(); }
            });
        }
        addMenuDivider(menu);
        addMenuItem(menu, R.drawable.ic_trash, getString(R.string.menu_remove_host), true, new Runnable() {
            @Override public void run() { confirmRemovePaired(entry); }
        });
        if (isPairedSession(entry)) {
            addMenuItem(menu, R.drawable.ic_power, getString(R.string.menu_disconnect), true, new Runnable() {
                @Override public void run() { stopStreaming(null, true); }
            });
        }
        showMenuBesideAnchor(anchor);
    }

    private void showSavedContextMenu(View anchor, final SavedHostsStore.Entry entry) {
        LinearLayout menu = beginContextMenu(anchor);
        addMenuItem(menu, R.drawable.ic_edit, getString(R.string.menu_edit_name), false, new Runnable() {
            @Override public void run() { promptRenameSaved(entry); }
        });
        addMenuItem(menu, R.drawable.ic_key, getString(R.string.menu_add_host), false, new Runnable() {
            @Override public void run() { focusAddHost(); }
        });
        addMenuItem(menu, R.drawable.ic_monitor, getString(R.string.menu_remote_desktop), false, new Runnable() {
            @Override public void run() { selectSavedHost(entry); }
        });
        addMenuDivider(menu);
        addMenuItem(menu, R.drawable.ic_trash, getString(R.string.menu_remove_host), true, new Runnable() {
            @Override public void run() { confirmRemoveSaved(entry); }
        });
        showMenuBesideAnchor(anchor);
    }

    private void showDiscoveredContextMenu(View anchor, final DiscoveryClient.DiscoveredHost host) {
        LinearLayout menu = beginContextMenu(anchor);
        addMenuItem(menu, R.drawable.ic_key, getString(R.string.menu_add_host), false, new Runnable() {
            @Override public void run() { focusAddHost(); }
        });
        addMenuItem(menu, R.drawable.ic_monitor, getString(R.string.menu_remote_desktop), false, new Runnable() {
            @Override public void run() {
                showHomeTab(false);
                fillHost(host);
            }
        });
        showMenuBesideAnchor(anchor);
    }

    private void selectSavedHost(SavedHostsStore.Entry entry) {
        showHomeTab(false);
        hostInput.setText(entry.host);
        portInput.setText(String.valueOf(entry.port));
        remoteCheck.setChecked(entry.remotePreset);
        updatePinInputMode();
        pinInput.requestFocus();
    }

    /** Runs on the control thread; every change is applied on the UI thread. */
    private final class PairingKeysImpl implements ControlClient.PairingKeys {
        private final byte[] id = loadOrCreateDeviceId();

        @Override public byte[] deviceId() { return id; }

        @Override public String deviceName() {
            String model = Build.MODEL == null ? "Tablet" : Build.MODEL.replace('_', '-');
            return model.isEmpty() ? "Tablet" : model;
        }

        @Override public byte[] keyFor(byte[] hostId) {
            PairedMacsStore.Entry e = PairedMacsStore.find(pairedMacs, DevicePairing.hex(hostId));
            return e == null ? null : DevicePairing.unhex(e.keyHex);
        }

        @Override public void onPaired(final byte[] hostId, final String hostName, final byte[] deviceKey) {
            final long now = System.currentTimeMillis();
            final PairedMacsStore.Entry entry = new PairedMacsStore.Entry(DevicePairing.hex(hostId), hostName,
                    DevicePairing.hex(deviceKey), now, now, "", 0, "", false);
            ui.post(new Runnable() {
                @Override
                public void run() {
                    pairedMacs = PairedMacsStore.upsert(pairedMacs, entry);
                    savePairedMacs();
                    refreshHostViews();
                }
            });
        }

        @Override public void onForgotten(final byte[] hostId) {
            final String idHex = DevicePairing.hex(hostId);
            ui.post(new Runnable() {
                @Override
                public void run() {
                    pairedMacs = PairedMacsStore.remove(pairedMacs, idHex);
                    hostAliases = HostDirectory.withoutAlias(hostAliases, idHex);
                    savePairedMacs();
                    saveHostAliases();
                    refreshHostViews();
                }
            });
        }

        @Override public void onAuthenticatedWith(final byte[] hostId, final String hostName, int status) {
            final String idHex = DevicePairing.hex(hostId);
            if (hostName != null && !hostName.isEmpty()) {
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        if (!streaming) return;
                        sessionMacName = HostDirectory.resolveDisplayName(idHex, hostName, hostAliases);
                        updateSessionNotification();
                    }
                });
            }
            if (status == DevicePairing.STATUS_NOT_SAVED) return;
            activePairedHostId = idHex;
            ui.post(new Runnable() {
                @Override
                public void run() {
                    Request r = request;
                    PairedMacsStore.Entry e = PairedMacsStore.find(pairedMacs, idHex);
                    if (e == null || r == null) return;
                    ControlClient.Route used = control.currentRoute();
                    Protocol.Endpoint ep = used != null ? used.endpoint : r.endpoint;
                    boolean remote = used != null ? used.remote : r.remoteMode;
                    boolean tcp = used != null ? used.tcp : r.tcp;
                    PairedMacsStore.Entry updated = e.withLastEndpoint(ep.displayHost(), ep.port,
                            PairedMacsStore.kindOf(ep, remote), remote, System.currentTimeMillis());
                    String mergedRoutes = e.routes;
                    if (sessionRoutes != null) {
                        mergedRoutes = PairedMacsStore.mergeRoutes(mergedRoutes, sessionRoutes, false);
                    }
                    mergedRoutes = PairedMacsStore.mergeRoutes(mergedRoutes,
                            java.util.Collections.singletonList(new ControlClient.Route(ep, tcp, remote)), false);
                    updated = updated.withRoutes(mergedRoutes);
                    if (hostName != null && !hostName.isEmpty()) updated = updated.withName(hostName);
                    pairedMacs = PairedMacsStore.upsert(pairedMacs, updated);
                    savePairedMacs();
                    refreshHostViews();
                }
            });
        }

    }

    private void renderSavedHosts() {
        savedHostsList.removeAllViews();
        float density = getResources().getDisplayMetrics().density;
        int dp6 = Math.round(6 * density);
        int dp8 = Math.round(8 * density);
        int dp10 = Math.round(10 * density);
        int dp12 = Math.round(12 * density);
        int dp32 = Math.round(32 * density);
        int dp34 = Math.round(34 * density);
        int dp36 = Math.round(36 * density);

        for (final SavedHostsStore.Entry entry : savedHosts) {
            LinearLayout card = new LinearLayout(this);
            card.setOrientation(LinearLayout.VERTICAL);
            card.setBackgroundResource(R.drawable.bg_card_row);
            card.setPadding(dp12, dp10, dp12, dp10);
            card.setClickable(true);
            card.setFocusable(true);
            card.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    selectSavedHost(entry);
                }
            });

            LinearLayout top = new LinearLayout(this);
            top.setOrientation(LinearLayout.HORIZONTAL);
            top.setGravity(Gravity.CENTER_VERTICAL);
            top.addView(makeIconTile(R.drawable.ic_monitor, dp32, dp6));

            LinearLayout info = new LinearLayout(this);
            info.setOrientation(LinearLayout.VERTICAL);
            info.setPadding(dp10, 0, dp6, 0);

            LinearLayout titleRow = new LinearLayout(this);
            titleRow.setOrientation(LinearLayout.HORIZONTAL);
            titleRow.setGravity(Gravity.CENTER_VERTICAL);
            TextView title = new TextView(this);
            title.setText(entry.label);
            title.setTextSize(13.5f);
            title.setTextColor(0xFFF2F2F2);
            title.setTypeface(null, android.graphics.Typeface.BOLD);
            title.setSingleLine(true);
            title.setEllipsize(TextUtils.TruncateAt.END);
            titleRow.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            titleRow.addView(makeStatusPill(HostDirectory.STATUS_READY));
            info.addView(titleRow);

            TextView detail = new TextView(this);
            detail.setText(HostDirectory.endpointSummary(entry.host, entry.port, entry.remotePreset ? "Remote" : "LAN"));
            detail.setTextSize(11.5f);
            detail.setTextColor(0xFFA3A3A3);
            detail.setSingleLine(true);
            detail.setEllipsize(TextUtils.TruncateAt.END);
            info.addView(detail);
            top.addView(info, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            ImageView edit = new ImageView(this);
            edit.setImageResource(R.drawable.ic_edit);
            edit.setColorFilter(0xFFA3A3A3);
            edit.setBackgroundResource(R.drawable.bg_nav_item);
            edit.setPadding(dp8, dp8, dp8, dp8);
            edit.setContentDescription(getString(R.string.menu_edit_name));
            edit.setFocusable(true);
            edit.setClickable(true);
            edit.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    promptRenameSaved(entry);
                }
            });
            top.addView(edit, new LinearLayout.LayoutParams(dp36, dp36));
            card.addView(top);

            LinearLayout actions = new LinearLayout(this);
            actions.setOrientation(LinearLayout.HORIZONTAL);
            actions.setGravity(Gravity.END | Gravity.CENTER_VERTICAL);
            LinearLayout.LayoutParams actionsParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            actionsParams.topMargin = dp8;

            Button select = new Button(this);
            select.setText("Select");
            select.setAllCaps(false);
            select.setTextSize(12);
            select.setPadding(dp12, 0, dp12, 0);
            select.setMinHeight(0);
            select.setMinimumHeight(0);
            select.setBackgroundResource(R.drawable.bg_btn_secondary);
            select.setStateListAnimator(null);
            select.setTextColor(0xFFF2F2F2);
            select.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    selectSavedHost(entry);
                }
            });
            actions.addView(select, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp34));

            Button remove = new Button(this);
            remove.setText("Remove");
            remove.setAllCaps(false);
            remove.setTextSize(12);
            remove.setPadding(dp12, 0, dp12, 0);
            remove.setMinHeight(0);
            remove.setMinimumHeight(0);
            remove.setBackgroundResource(R.drawable.bg_btn_danger);
            remove.setStateListAnimator(null);
            remove.setTextColor(0xFFF87171);
            remove.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    confirmRemoveSaved(entry);
                }
            });
            LinearLayout.LayoutParams removeParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT, dp34);
            removeParams.setMarginStart(dp6);
            actions.addView(remove, removeParams);

            card.addView(actions, actionsParams);
            LinearLayout.LayoutParams cardParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            cardParams.bottomMargin = dp8;
            savedHostsList.addView(card, cardParams);
        }
        savedHostsEmpty.setVisibility(savedHosts.isEmpty() ? View.VISIBLE : View.GONE);
    }

    private void promptSaveHost() {
        String raw = hostInput.getText().toString().trim();
        String lower = raw.toLowerCase(Locale.US);
        boolean looksLikeWs = lower.startsWith("wss://") || lower.startsWith("ws://");
        int parsedPort;
        try {
            parsedPort = Integer.parseInt(portInput.getText().toString().trim());
        } catch (NumberFormatException e) {
            parsedPort = looksLikeWs ? 443 : -1;
        }
        Protocol.Endpoint endpoint = Protocol.parseEndpoint(raw, looksLikeWs ? 443 : parsedPort);
        if (endpoint == null || (!looksLikeWs && (parsedPort < 1 || parsedPort > 65_535))) {
            showStatus(lower.startsWith("ws://")
                    ? "Unencrypted ws:// URLs are allowed only for loopback addresses. Use wss://…"
                    : "Enter a valid IP address, hostname or wss:// URL and port before saving.");
            return;
        }
        final String host = endpoint.displayHost();
        final int port = endpoint.port;
        final boolean remotePreset = endpoint.useWebSocket || remoteCheck.isChecked();
        final EditText labelField = new EditText(this);
        labelField.setHint(endpoint.useWebSocket ? "Label, mis. Mac Cloudflare" : "Label, mis. Mac Rumah (ZeroTier)");
        labelField.setText(endpoint.useWebSocket ? endpoint.host : host);
        labelField.setSelectAllOnFocus(true);
        new AlertDialog.Builder(this)
                .setTitle("Save host")
                .setMessage("RevDesk does not save the PIN or passphrase.")
                .setView(labelField)
                .setPositiveButton("Save", new DialogInterface.OnClickListener() {
                    @Override
                    public void onClick(DialogInterface dialog, int which) {
                        SavedHostsStore.Entry entry = new SavedHostsStore.Entry(
                                labelField.getText().toString(), host, port, remotePreset);
                        savedHosts = SavedHostsStore.upsert(savedHosts, entry);
                        prefs.edit().putString("saved_hosts", SavedHostsStore.serialize(savedHosts)).apply();
                        refreshHostViews();
                    }
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void setUpResolutionChoices() {
        String[] labels = {
                getString(R.string.res_auto),
                getString(R.string.res_1280x800),
                getString(R.string.res_1920x1200),
                getString(R.string.res_2200x1440),
                getString(R.string.res_2560x1600),
        };
        ArrayAdapter<String> adapter = new ArrayAdapter<>(this, android.R.layout.simple_spinner_item, labels);
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        resolutionSpinner.setAdapter(adapter);
    }

    private void setUpDecoderChoices() {
        List<String> labels = new ArrayList<>();
        labels.add(getString(R.string.decoder_auto));
        try {
            for (String name : H264DecoderRenderer.listAvcDecoders()) {
                decoderNames.add(name);
                labels.add(name + (H264DecoderRenderer.isSoftware(name) ? "  (software)" : "  (hardware)"));
            }
        } catch (RuntimeException e) {
            // codec list unavailable: automatic only
        }
        ArrayAdapter<String> adapter = new ArrayAdapter<>(this, android.R.layout.simple_spinner_item, labels);
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        decoderSpinner.setAdapter(adapter);
    }

    private void showPanel(String error) {
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_PAN
                | WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN);
        panel.setVisibility(View.VISIBLE);
        overlay.setVisibility(View.GONE);
        hud.setVisibility(View.GONE);
        kbdFab.setVisibility(View.GONE);
        if (error == null) {
            status.setVisibility(View.GONE);
        } else {
            showStatus(error);
        }
    }

    /** Error/problem message: dark red rounded box. */
    private void showStatus(String message) {
        status.setBackgroundResource(R.drawable.bg_status_error);
        status.setTextColor(0xFFFFCCBC);
        status.setText(message);
        status.setVisibility(View.VISIBLE);
    }

    /** Neutral guidance (not an error): dark blue rounded box, so hints are not mistaken for failures. */
    private void showInfo(String message) {
        status.setBackgroundResource(R.drawable.bg_status_info);
        status.setTextColor(0xFFB3E5FC);
        status.setText(message);
        status.setVisibility(View.VISIBLE);
    }

    private void startDiscovery() {
        hosts.clear();
        refreshHostViews();
        discovery.start(this);
    }

    @Override
    public void onServiceFound(DiscoveryClient.DiscoveredHost host) {
        hosts.put(host.name, host);
        PairedMacsStore.Entry target = pairedTarget;
        if (target != null && PairedMacsStore.matchesDiscovered(target, host.hostIdHex, host.name)) {
            if (!streaming) {
                connectPairedAt(target, host.host, host.port);
                return;
            }
            Request r = request;
            boolean elsewhere = r != null && !(host.host.equals(r.endpoint.host) && host.port == r.endpoint.port);
            if (elsewhere && !control.isAuthenticated()) {
                // Still knocking on the saved address while the Mac answers here: switch.
                stopStreaming(null, false);
                connectPairedAt(target, host.host, host.port);
                return;
            }
        }
        if (streaming) return; // listening only for the paired Mac; the panel is hidden
        refreshHostViews();
        if (!matchesAnyPaired(host) && hostInput.getText().toString().trim().isEmpty()) {
            hostInput.setText(host.host);
            portInput.setText(String.valueOf(host.port));
        }
    }

    @Override
    public void onServiceLost(String name) {
        hosts.remove(name);
        if (!streaming) refreshHostViews();
    }

    private void renderHosts() {
        hostList.removeAllViews();
        float density = getResources().getDisplayMetrics().density;
        int dp6 = Math.round(6 * density);
        int dp8 = Math.round(8 * density);
        int dp10 = Math.round(10 * density);
        int dp12 = Math.round(12 * density);
        int dp32 = Math.round(32 * density);
        int dp34 = Math.round(34 * density);
        int shown = 0;

        for (final DiscoveryClient.DiscoveredHost host : hosts.values()) {
            if (matchesAnyPaired(host)) continue;
            shown++;
            LinearLayout card = new LinearLayout(this);
            card.setOrientation(LinearLayout.HORIZONTAL);
            card.setGravity(Gravity.CENTER_VERTICAL);
            card.setBackgroundResource(R.drawable.bg_card_row);
            card.setPadding(dp12, dp10, dp12, dp10);
            card.setClickable(true);
            card.setFocusable(true);
            card.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    showHomeTab(false);
                    fillHost(host);
                }
            });
            card.addView(makeIconTile(R.drawable.ic_monitor, dp32, dp6));

            LinearLayout info = new LinearLayout(this);
            info.setOrientation(LinearLayout.VERTICAL);
            info.setPadding(dp10, 0, dp8, 0);

            LinearLayout titleRow = new LinearLayout(this);
            titleRow.setOrientation(LinearLayout.HORIZONTAL);
            titleRow.setGravity(Gravity.CENTER_VERTICAL);
            TextView title = new TextView(this);
            title.setText(host.name);
            title.setTextSize(13.5f);
            title.setTextColor(0xFFF2F2F2);
            title.setTypeface(null, android.graphics.Typeface.BOLD);
            title.setSingleLine(true);
            title.setEllipsize(TextUtils.TruncateAt.END);
            titleRow.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
            titleRow.addView(makeStatusPill(HostDirectory.STATUS_ONLINE));
            info.addView(titleRow);

            TextView detail = new TextView(this);
            detail.setText(host.host + ":" + host.port);
            detail.setTextSize(11.5f);
            detail.setTextColor(0xFFA3A3A3);
            detail.setSingleLine(true);
            detail.setEllipsize(TextUtils.TruncateAt.END);
            info.addView(detail);
            card.addView(info, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            Button select = new Button(this);
            select.setText("Select");
            select.setAllCaps(false);
            select.setTextSize(12);
            select.setPadding(dp12, 0, dp12, 0);
            select.setMinHeight(0);
            select.setMinimumHeight(0);
            select.setBackgroundResource(R.drawable.bg_btn_secondary);
            select.setStateListAnimator(null);
            select.setTextColor(0xFFF2F2F2);
            select.setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    showHomeTab(false);
                    fillHost(host);
                }
            });
            card.addView(select, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp34));

            LinearLayout.LayoutParams cardParams = new LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
            cardParams.bottomMargin = dp8;
            hostList.addView(card, cardParams);
        }
        hostEmpty.setVisibility(shown == 0 ? View.VISIBLE : View.GONE);
    }

    private void fillHost(DiscoveryClient.DiscoveredHost host) {
        hostInput.setText(host.host);
        portInput.setText(String.valueOf(host.port));
        pinInput.requestFocus();
    }

    // The compose bar lives in its own bottom-gravity ADJUST_RESIZE Dialog so the fullscreen
    // SurfaceView here never pans, resizes, or flickers when the soft keyboard opens.
    private void setStreamingSoftInputMode() {
        getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING
                | WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN);
    }

    private void startStreaming(Request r) {
        // A connect that arrives late (the auto-connect delay, a Bonjour answer) on a screen Android
        // already closed would run a session nothing can end. With the next screen's own session the
        // two take turns replacing each other at the Mac every second. Seen when Android relaunches
        // RevDesk right after an update.
        if (isFinishing() || isDestroyed()) return;
        hideKeyboard();
        request = r;
        streaming = true;
        firstFrameShown = false;
        currentFps = r.fps;
        currentBitrate = r.bitrateKbps;
        rttMs = -1;
        videoConfigAtNs = 0;
        tcpBytes = 0;
        inputState = Protocol.INPUT_UNAVAILABLE;
        audioState = Protocol.AUDIO_UNAVAILABLE;
        lockState = Protocol.LOCK_UNAVAILABLE;
        updateLockBadge();
        gestures.setSwipeTracking(false);
        hostTakesHardwareKeys = false;
        hostTakesMouseRel = false;
        hostIsWindows = false;
        setVideoPointerHidden(true);
        audioPlayer.stop();
        stopMic(false);
        stopCamera(false);
        discovery.stop();
        dismissHostMenu();
        panel.setVisibility(View.GONE);
        hud.setVisibility(View.GONE);
        showOverlay("Connecting to " + r.host + "…");
        setStreamingSoftInputMode();
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        enterImmersive();
        updateKeyboardControlsVisibility();
        if (wifiLock != null && !inBackground) wifiLock.acquire();
        linkUp = false;
        macClipboard.setLinkUp(false);
        videoPauseSent = false;
        linkDownAtMs = SystemClock.elapsedRealtime();
        if (!sessionServiceOn) sessionMacName = r.host; // the Mac's own name replaces it once it answers
        startSessionService();
        updateBackgroundLocks();
        decoder.setPreferredCodec(r.decoder);

        int udpPort = 0;
        boolean tcp = r.tcp;
        if (!tcp) {
            try {
                udpPort = receiver.bind();
            } catch (SocketException e) {
                tcp = true;
            }
        }
        DisplayMetrics metrics = displayMetrics();
        int[] targetSize = DisplayPreset.resolve(
                DisplayPreset.keyAt(resolutionSpinner.getSelectedItemPosition()),
                metrics.widthPixels, metrics.heightPixels);
        if (sessionRoutes != null) {
            List<ControlClient.Route> routes = new ArrayList<>();
            for (ControlClient.Route route : sessionRoutes) {
                // UDP unavailable (or TCP chosen for the first route): every LAN route uses TCP too.
                routes.add(tcp && !route.tcp ? new ControlClient.Route(route.endpoint, true, route.remote) : route);
            }
            control.connect(routes, sessionPin, udpPort, targetSize[0], targetSize[1], r.fps, r.bitrateKbps, r.touch, true, this);
        } else {
            control.connect(r.endpoint, sessionPin, udpPort, targetSize[0], targetSize[1], r.fps, r.bitrateKbps, tcp, r.touch, true, r.remoteMode, this);
        }
        hudLastNs = System.nanoTime();
        hudLastRendered = 0;
        hudLastBytes = 0;
        ui.removeCallbacks(hudTicker);
        ui.postDelayed(hudTicker, 1_000);
    }

    private void stopStreaming(String error, boolean showPanel) {
        boolean wasStreaming = streaming;
        if (remotePanel.isShowing()) remotePanel.hide();
        remotePanel.onSessionEnded();
        pairedTarget = null;
        pairedSession = null;
        activePairedHostId = null;
        ui.removeCallbacks(pairedFallback);
        closeKeyboardBar();
        stopTouch(); // releases anything held on the Mac before DISCONNECT goes out
        releaseHardwareInput();
        streaming = false;
        hostTakesHardwareKeys = false;
        hostTakesMouseRel = false;
        hostIsWindows = false;
        updateFullControl(); // releases the grab before DISCONNECT goes out
        setVideoPointerHidden(false);
        inputState = Protocol.INPUT_UNAVAILABLE;
        audioState = Protocol.AUDIO_UNAVAILABLE;
        lockState = Protocol.LOCK_UNAVAILABLE; // the host unlocks the Mac when the tablet leaves
        updateLockBadge();
        gestures.setSwipeTracking(false);
        audioPlayer.stop();
        stopMic(false);
        stopCamera(false);
        resetZoom();
        kbdFab.setVisibility(View.GONE);
        ui.removeCallbacks(hudTicker);
        ui.removeCallbacks(returnHint);
        micAskOnReturn = false;
        cameraAskOnReturn = false;
        control.disconnect();
        receiver.stop();
        decoder.release();
        if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
        linkUp = false;
        macClipboard.setLinkUp(false);
        updateBackgroundLocks(); // releases them: no session left to keep
        ui.post(stopSessionServiceIfIdle);
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        exitImmersive();
        if (showPanel) {
            showPanel(error);
            if (wasStreaming && !inBackground) startDiscovery(); // onResume starts it otherwise
        }
    }

    private void changeParams(int fps, int bitrate) {
        currentFps = fps;
        currentBitrate = bitrate;
        control.updateParams(fps, bitrate);
        prefs.edit().putInt("fps", fps).putInt("bitrate", bitrate).apply();
        if (request != null) request = request.withParams(fps, bitrate);
        updateHud();
    }

    private void showOverlay(String message) {
        overlay.setText(message);
        overlay.setVisibility(View.VISIBLE);
    }

    private final Runnable hudTicker = new Runnable() {
        @Override
        public void run() {
            // A restart schedules its own ticker; coming back from the background does too.
            if (!streaming || inBackground || checkUdpSilence()) return;
            updateHud();
            ui.postDelayed(this, 1_000);
        }
    };

    /**
     * VIDEO_CONFIG arrived over TCP but no UDP datagram followed: UDP is blocked (on a Mac, often
     * Local Network privacy), so reconnect over TCP. Returns true if it restarted the stream.
     */
    private boolean checkUdpSilence() {
        long configAt = videoConfigAtNs;
        if (request == null || request.tcp || transport != Protocol.TRANSPORT_UDP || configAt == 0) return false;
        if (remotePanel.isShowing()) return false; // video is paused behind the page: silence is expected
        long silenceLimit = request.remoteMode ? REMOTE_UDP_SILENCE_FALLBACK_NS : UDP_SILENCE_FALLBACK_NS;
        if (System.nanoTime() - configAt < silenceLimit || receiver.bytesReceived() > udpBytesAtVideoConfig) return false;
        Toast.makeText(this, "UDP packets did not reach the tablet. Switching to TCP.", Toast.LENGTH_LONG).show();
        restartStreaming(request.withTcp());
        return true;
    }

    /** Internal restart (UDP → TCP fallback): the same session, so it stays tied to its paired Mac. */
    private void restartStreaming(Request next) {
        PairedMacsStore.Entry paired = pairedSession;
        stopStreaming(null, false);
        startStreaming(next);
        pairedSession = paired;
    }

    private void updateHud() {
        long now = System.nanoTime();
        long rendered = decoder.framesRendered();
        long bytes = transport == Protocol.TRANSPORT_UDP ? receiver.bytesReceived() : tcpBytes;
        double seconds = Math.max(0.001, (now - hudLastNs) / 1e9);
        double shownFps = (rendered - hudLastRendered) / seconds;
        double mbps = (bytes - hudLastBytes) * 8 / seconds / 1e6;
        hudLastNs = now;
        hudLastRendered = rendered;
        hudLastBytes = bytes;
        long decodeUs = decoder.takeAverageDecodeLatencyUs();
        String codec = decoder.codecName();
        String transportLabel = (request != null && request.endpoint.useWebSocket) ? "WSS"
                : (transport == Protocol.TRANSPORT_UDP ? "UDP" : "TCP");
        hudText.setText(String.format(Locale.US,
                "%s  %d fps requested  %.1f Mbps\nRTT %s  decode %.1f ms (hold %.1f)  display %.0f fps\n%s%s\nlost %d  skipped %d  input full %d\ntouch: %s  |  audio: %s  |  mic: %s  |  BT: %s",
                transportLabel, currentFps, mbps,
                rttMs < 0 ? "-" : rttMs + " ms", decodeUs / 1000.0, decoder.lastAverageDecodeDepth(), shownFps,
                codec.isEmpty() ? "decoder inactive" : codec, codec.isEmpty() ? "" : decoder.isHardware() ? " (HW)" : " (SW)",
                receiver.gapCount(), decoder.framesSkipped(), decoder.inputDrops(), touchLabel(), audioLabel(), micLabel(), bluetoothLabel()));
        if (++hudTicks % 5 == 0) Log.i("RevDesk", hudText.getText().toString().replace("\n", " | ")); // adb logcat -s RevDesk
        hudMode.setText(trackpadMode ? R.string.hud_mode_trackpad : R.string.hud_mode_touch);
        hudMode.setVisibility(touchControlsMac() ? View.VISIBLE : View.GONE);
        hudKeyboard.setText(keyboardEnabled ? R.string.hud_kbd_on : R.string.hud_kbd_off);
        hudKeyboard.setVisibility(touchControlsMac() ? View.VISIBLE : View.GONE);
        hudRemote.setVisibility(remotePanel.hostOffersRemote() ? View.VISIBLE : View.GONE);
        hudAudio.setText(audioEnabled ? R.string.hud_audio_on : R.string.hud_audio_off);
        hudAudio.setVisibility(audioSupported() ? View.VISIBLE : View.GONE);
        hudLock.setText(Protocol.isLocked(lockState) ? R.string.hud_lock_off : R.string.hud_lock_on);
        hudLock.setVisibility(lockSupported() ? View.VISIBLE : View.GONE);
        updateLockBadge();
        hudZoomToggle.setText(zoomEnabled ? R.string.hud_zoom_on : R.string.hud_zoom_off);
        hudZoomOut.setEnabled(zoomEnabled && zoomScale > ZOOM_MIN);
        hudZoomIn.setEnabled(zoomEnabled && zoomScale < ZOOM_MAX);
        hudZoomReset.setText(String.format(Locale.US, "%.1f×", zoomScale));
        hudZoomReset.setEnabled(zoomScale > ZOOM_MIN);
        updateKeyboardControlsVisibility();
        hudFps.setText(currentFps + " fps");
        hudBitrate.setText(String.format(Locale.US, "%.1f Mbps", currentBitrate / 1000.0));
    }

    private void toggleHud() {
        if (streaming) hud.setVisibility(hud.getVisibility() == View.VISIBLE ? View.GONE : View.VISIBLE);
    }

    // ---- Bluetooth / USB keyboard and mouse (main thread) ----

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        // On the File & Terminal page keys belong to the page (the terminal), not the Mac's screen.
        if (!remotePanel.isShowing() && forwardHardwareKey(event)) return true;
        return super.dispatchKeyEvent(event);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent event) {
        if (forwardMouse(event)) return true;
        return super.dispatchGenericMotionEvent(event);
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        if (forwardMouse(event)) return true;
        return super.dispatchTouchEvent(event);
    }

    /** Keys from a physical keyboard go to the Mac key by key, unless the compose bar is open to type into. */
    private boolean forwardHardwareKey(KeyEvent e) {
        if (!streaming) return false;
        // A mouse's right button arrives as Back when nothing takes it: never end the stream for it.
        if (e.getKeyCode() == KeyEvent.KEYCODE_BACK && e.isFromSource(InputDevice.SOURCE_MOUSE)) return true;
        if (!hostTakesHardwareKeys || !touchControlsMac() || kbdOpen) return false;
        if ((e.getFlags() & KeyEvent.FLAG_SOFT_KEYBOARD) != 0 || !isTypingKeyboard(e)) return false;
        int action = e.getAction();
        if (action != KeyEvent.ACTION_DOWN && action != KeyEvent.ACTION_UP) return false;
        boolean swap = prefs.getBoolean(BluetoothActivity.PREF_SWAP_CTRL_CMD, BluetoothActivity.SWAP_CTRL_CMD_DEFAULT);
        int mac = HardwareKeys.macKeyCode(e.getKeyCode(), swap);
        if (mac < 0) return false; // volume, media, Home…: the tablet's
        boolean down = action == KeyEvent.ACTION_DOWN;
        if (down) heldMacKeys.add(mac);
        else heldMacKeys.remove(mac);
        control.sendHardwareKey(down, down && e.getRepeatCount() > 0, mac, HardwareKeys.modifiers(e.getMetaState(), swap));
        return true;
    }

    /** A full keyboard (Bluetooth / USB), or adb's virtual one; not the tablet's own buttons. */
    private static boolean isTypingKeyboard(KeyEvent e) {
        if (!e.isFromSource(InputDevice.SOURCE_KEYBOARD)) return false;
        if (e.getDeviceId() == KeyCharacterMap.VIRTUAL_KEYBOARD) return true;
        InputDevice device = e.getDevice();
        return device != null && !device.isVirtual() && device.getKeyboardType() == InputDevice.KEYBOARD_TYPE_ALPHABETIC;
    }

    /** A physical mouse points, clicks and scrolls on the Mac where it is over the picture. */
    private boolean forwardMouse(MotionEvent e) {
        if (remotePanel.isShowing()) return false;
        if (!streaming || !touchControlsMac() || !e.isFromSource(InputDevice.SOURCE_MOUSE)) return false;
        // Clicks on the HUD, the keyboard button or the lock badge still work them on the tablet.
        if (!mouse.isPressed() && hitsTabletControl(e.getX(), e.getY())) return false;
        int x = mapScreenWireX(Protocol.toInputPosition(e.getX(), root.getWidth()));
        int y = mapScreenWireY(Protocol.toInputPosition(e.getY(), root.getHeight()));
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_SCROLL:
                mouse.onWheel(x, y, e.getAxisValue(MotionEvent.AXIS_VSCROLL), e.getAxisValue(MotionEvent.AXIS_HSCROLL));
                break;
            case MotionEvent.ACTION_HOVER_EXIT:
                break;
            case MotionEvent.ACTION_CANCEL:
                mouse.cancel();
                break;
            default:
                int buttons = e.getButtonState();
                int action = e.getActionMasked();
                // Some mice (and adb's injected ones) report contact without a button: a left press.
                if (buttons == 0 && (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_MOVE)) {
                    buttons = MouseInput.BUTTON_PRIMARY;
                }
                mouse.onSample(x, y, buttons);
        }
        return true;
    }

    private boolean hitsTabletControl(float x, float y) {
        return hits(hud, x, y) || hits(kbdFab, x, y) || hits(lockBadge, x, y);
    }

    private final int[] hitLoc = new int[2];
    private final int[] rootLoc = new int[2];

    private boolean hits(View v, float x, float y) {
        if (v == null || v.getVisibility() != View.VISIBLE) return false;
        v.getLocationInWindow(hitLoc);
        root.getLocationInWindow(rootLoc);
        float left = hitLoc[0] - rootLoc[0];
        float top = hitLoc[1] - rootLoc[1];
        return x >= left && x < left + v.getWidth() && y >= top && y < top + v.getHeight();
    }

    /** The Mac draws its own cursor in the picture: Android's arrow on top would be a second one. */
    private void setVideoPointerHidden(boolean hidden) {
        if (Build.VERSION.SDK_INT < 24) return;
        video.setPointerIcon(hidden ? PointerIcon.getSystemIcon(this, PointerIcon.TYPE_NULL) : null);
    }

    /** Lifts every key and mouse button still held on the Mac. */
    private void releaseHardwareInput() {
        if (mouse != null) mouse.cancel();
        if (heldMacKeys.isEmpty()) return;
        for (Integer code : heldMacKeys) control.sendHardwareKey(false, false, code, 0);
        heldMacKeys.clear();
    }

    private final MouseInput.Sink mouseSink = new MouseInput.Sink() {
        @Override
        public void pointer(int action, int button, int x, int y) {
            control.sendPointer(action, button, x, y);
        }

        @Override
        public void scroll(int phase, int dx, int dy, int x, int y) {
            control.sendScroll(phase, dx, dy, x, y);
        }
    };

    // ---- "Full Mac control": grabbed Bluetooth mouse / keyboard via revdesk-inputd ----

    /** Grabs the tablet's Bluetooth mice and keyboards exactly while they can drive the Mac. */
    private void updateFullControl() {
        fullControlSwap = prefs.getBoolean(BluetoothActivity.PREF_FULL_SWAP_CTRL_CMD, false);
        boolean want = streaming && windowFocused && !inBackground && touchControlsMac() && hostTakesMouseRel
                && !(remotePanel != null && remotePanel.isShowing())
                && prefs.getBoolean(BluetoothActivity.PREF_FULL_CONTROL, true)
                && daemonConnected && !daemonDevices.isEmpty();
        if (want == fullControl) return;
        if (want) {
            fullControl = true;
            inputDaemon.setGrab(true);
        } else {
            inputDaemon.setGrab(false);
            fullControl = false;
            releaseFullControl();
        }
        if (streaming && hud.getVisibility() == View.VISIBLE) updateHud();
    }

    /** Lifts every key and button the grabbed devices still hold on the Mac. */
    private void releaseFullControl() {
        LinuxKeyboard.Press[] held;
        synchronized (linuxKeyboard) {
            held = linuxKeyboard.releaseAll();
        }
        for (LinuxKeyboard.Press p : held) control.sendHardwareKey(false, false, p.macKeyCode, 0);
        if (rawButtonsHeld != 0) {
            rawButtonsHeld = 0;
            control.sendMouseRel(0, 0, 0, 0, 0);
        }
    }

    private String bluetoothLabel() {
        if (!daemonConnected) return "tablet screen";
        if (fullControl) return "Full Mac control (" + daemonDevices.size() + ")";
        return daemonDevices.isEmpty() ? "none" : "tablet screen";
    }

    private final InputDaemonClient.Listener daemonListener = new InputDaemonClient.Listener() {
        @Override
        public void onDaemonDevices(boolean connected, List<InputDaemonClient.Device> devices) {
            daemonConnected = connected;
            daemonDevices = devices;
            ui.post(new Runnable() {
                @Override
                public void run() {
                    updateFullControl();
                }
            });
        }

        @Override
        public void onDaemonMouse(int dx, int dy, int buttons, int wheelV, int wheelH) {
            if (!fullControl) return;
            rawButtonsHeld = buttons;
            control.sendMouseRel(dx, dy, buttons, wheelV, wheelH);
        }

        @Override
        public void onDaemonKey(int linuxCode, int value) {
            if (!fullControl || !hostTakesHardwareKeys) return;
            LinuxKeyboard.Press p;
            synchronized (linuxKeyboard) {
                p = linuxKeyboard.onKey(linuxCode, value, fullControlSwap);
            }
            if (p != null) control.sendHardwareKey(p.down, p.repeat, p.macKeyCode, p.modifiers);
        }
    };

    // ---- Touch control (main thread) ----

    /** Touches on the video steer the Mac while the host accepts them (in test mode it only logs them). */
    private boolean touchControlsMac() {
        return streaming && request != null && request.touch
                && (inputState == Protocol.INPUT_ACTIVE || inputState == Protocol.INPUT_DRY_RUN);
    }

    private boolean onVideoTouch(View v, MotionEvent event) {
        if (!touchControlsMac()) return false; // falls through to the root: double tap shows the HUD
        // Deliver every touch sample as it arrives: by default Android batches them to the next
        // display frame (up to 16 ms later) and extrapolates their positions.
        if (event.getActionMasked() == MotionEvent.ACTION_DOWN) v.requestUnbufferedDispatch(event);
        int count = Math.min(event.getPointerCount(), MAX_TOUCH_POINTERS);
        for (int i = 0; i < count; i++) {
            touchIds[i] = event.getPointerId(i);
            touchXs[i] = event.getX(i);
            touchYs[i] = event.getY(i);
        }
        gestures.setViewSize(v.getWidth(), v.getHeight());
        gestures.onTouch(event.getActionMasked(), event.getActionIndex(), count, touchIds, touchXs, touchYs,
                event.getEventTime());
        scheduleGestureWork();
        return true;
    }

    /** Arms the long-press timer and, while a flick glides, the per-frame callback. */
    private void scheduleGestureWork() {
        ui.removeCallbacks(gestureDeadline);
        long deadline = gestures.nextDeadline();
        if (deadline >= 0) ui.postAtTime(gestureDeadline, deadline); // MotionEvent times are uptimeMillis
        if (gestures.isAnimating() && !gestureFrameScheduled) {
            gestureFrameScheduled = true;
            Choreographer.getInstance().postFrameCallback(gestureFrame);
        }
    }

    private final Runnable gestureDeadline = new Runnable() {
        @Override
        public void run() {
            gestures.onDeadline(SystemClock.uptimeMillis());
            scheduleGestureWork();
        }
    };

    private final Choreographer.FrameCallback gestureFrame = new Choreographer.FrameCallback() {
        @Override
        public void doFrame(long frameTimeNanos) {
            gestureFrameScheduled = false;
            gestures.onFrame(SystemClock.uptimeMillis());
            scheduleGestureWork();
        }
    };

    /** Ends whatever gesture is open on the Mac and stops the timers. */
    private void stopTouch() {
        gestures.cancel();
        ui.removeCallbacks(gestureDeadline);
        if (gestureFrameScheduled) {
            Choreographer.getInstance().removeFrameCallback(gestureFrame);
            gestureFrameScheduled = false;
        }
    }

    private final TouchGestures.Sink touchSink = new TouchGestures.Sink() {
        @Override
        public void pointer(int action, int button, int x, int y) {
            if (action == Protocol.POINTER_DOWN || action == Protocol.POINTER_UP || action == Protocol.POINTER_MOVE) {
                int wireY = mapScreenWireY(y);
                if (action != Protocol.POINTER_MOVE) {
                    lastTouchWireY = wireY;
                    lastTouchAt = SystemClock.uptimeMillis();
                }
                control.sendPointer(action, button, mapScreenWireX(x), wireY);
            } else {
                control.sendPointer(action, button, x, y);
            }
        }

        @Override
        public void moveRel(int dx, int dy) {
            control.sendMoveRel(dx, dy);
        }

        @Override
        public void scroll(int phase, int dx, int dy, int x, int y) {
            int rest = consumeKeyboardPan(dy);
            control.sendScroll(phase, dx, rest, mapScreenWireX(x), mapScreenWireY(y));
        }

        @Override
        public void swipe(int fingers, int direction, int x, int y) {
            control.sendSwipe(fingers, direction, x, y);
        }

        @Override
        public void swipeTrack(int phase, int axis, int travel, int velocity, int x, int y) {
            control.sendSwipeTrack(phase, axis, travel, velocity, mapScreenWireX(x), mapScreenWireY(y));
        }

        @Override
        public void toggleHud() {
            MainActivity.this.toggleHud();
        }

        @Override
        public void longPressed() {
            video.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS);
        }

        @Override
        public void dragStarted() {
            video.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY);
        }

        @Override
        public void pinchZoom(float scaleFactor, float focusX, float focusY, float panDx, float panDy) {
            if (!zoomEnabled) return;
            applyPinchZoom(scaleFactor, focusX, focusY, panDx, panDy);
        }

        @Override
        public void pinchZoomEnd() {
            if (zoomScale < ZOOM_SNAP) resetZoom();
        }
    };

    private void setZoomEnabled(boolean enabled) {
        zoomEnabled = enabled;
        prefs.edit().putBoolean("zoom_enabled", enabled).apply();
        gestures.setZoomEnabled(enabled);
        if (!enabled) resetZoom();
    }

    private void stepZoom(float delta) {
        if (!zoomEnabled) return;
        float next = Math.max(ZOOM_MIN, Math.min(ZOOM_MAX, zoomScale + delta));
        if (next < ZOOM_SNAP) {
            resetZoom();
            return;
        }
        zoomScale = next;
        applyZoomTransform();
        updateHud();
    }

    private void resetZoom() {
        zoomScale = ZOOM_MIN;
        zoomPanX = 0f;
        zoomPanY = 0f;
        applyZoomTransform();
        if (streaming && hud.getVisibility() == View.VISIBLE) updateHud();
    }

    private int mapScreenWireX(int screenWireX) {
        if (zoomScale <= ZOOM_MIN) return screenWireX;
        float rootW = Math.max(1, root.getWidth());
        float baseW = Math.max(1, video.getWidth());
        float screenX = screenWireX / (float) Protocol.INPUT_FULL_SCALE * rootW;
        float videoX = (screenX - rootW / 2f - zoomPanX) / zoomScale + baseW / 2f;
        return Protocol.toInputPosition(videoX, baseW);
    }

    private int mapScreenWireY(int screenWireY) {
        if (zoomScale <= ZOOM_MIN && kbdPanY == 0f) return screenWireY;
        float rootH = Math.max(1, root.getHeight());
        float baseH = Math.max(1, video.getHeight());
        float screenY = screenWireY / (float) Protocol.INPUT_FULL_SCALE * rootH;
        float videoY = (screenY - rootH / 2f - zoomPanY - kbdPanY) / zoomScale + baseH / 2f;
        return Protocol.toInputPosition(videoY, baseH);
    }

    private void applyPinchZoom(float scaleFactor, float focusX, float focusY, float panDx, float panDy) {
        float rootW = Math.max(1, root.getWidth());
        float rootH = Math.max(1, root.getHeight());
        float oldScale = zoomScale;
        float newScale = Math.max(ZOOM_MIN, Math.min(ZOOM_MAX, oldScale * scaleFactor));
        if (newScale < ZOOM_SNAP && scaleFactor < 1f) {
            zoomScale = ZOOM_MIN;
            zoomPanX = 0f;
            zoomPanY = 0f;
        } else {
            // Focus and pan are already in stationary `root` screen pixels.
            float fx = focusX - rootW / 2f - zoomPanX;
            float fy = focusY - rootH / 2f - zoomPanY - kbdPanY;
            float ratio = newScale / oldScale;
            zoomPanX = zoomPanX + panDx - fx * (ratio - 1f);
            zoomPanY = zoomPanY + panDy - fy * (ratio - 1f);
            zoomScale = newScale;
        }
        applyZoomTransform();
        if (hud.getVisibility() == View.VISIBLE) {
            hudZoomReset.setText(String.format(Locale.US, "%.1f×", zoomScale));
            hudZoomReset.setEnabled(zoomScale > ZOOM_MIN);
            hudZoomOut.setEnabled(zoomEnabled && zoomScale > ZOOM_MIN);
            hudZoomIn.setEnabled(zoomEnabled && zoomScale < ZOOM_MAX);
        }
    }

    private void applyZoomTransform() {
        float baseW = video.getWidth();
        float baseH = video.getHeight();
        float rootW = root.getWidth();
        float rootH = root.getHeight();
        float maxPanX = Math.max(0f, (baseW * zoomScale - rootW) / 2f);
        float maxPanY = Math.max(0f, (baseH * zoomScale - rootH) / 2f);
        zoomPanX = Math.max(-maxPanX, Math.min(maxPanX, zoomPanX));
        zoomPanY = Math.max(-maxPanY, Math.min(maxPanY, zoomPanY));
        kbdPanY = KeyboardPan.clamp(kbdPanY, keyboardPanLimit());
        video.setPivotX(baseW / 2f);
        video.setPivotY(baseH / 2f);
        video.setScaleX(zoomScale);
        video.setScaleY(zoomScale);
        video.setTranslationX(zoomPanX);
        video.setTranslationY(zoomPanY + kbdPanY);
    }

    // ---- Sliding the picture out from behind the soft keyboard ----

    /** Picture height hidden behind the compose bar and keyboard: how far it may slide up. */
    private float keyboardPanLimit() {
        if (!kbdOpen) return 0f;
        float rootH = root.getHeight();
        float pictureBottom = rootH / 2f + zoomPanY + video.getHeight() * zoomScale / 2f;
        return KeyboardPan.maxOffset(pictureBottom, rootH, kbdTop);
    }

    /** Two-finger scroll: slide the picture first, return what is left for the Mac (wire units). */
    private int consumeKeyboardPan(int dy) {
        float limit = keyboardPanLimit();
        if (limit <= 0f && kbdPanY == 0f) return dy;
        float rootH = Math.max(1, root.getHeight());
        float dyPx = dy * rootH / Protocol.INPUT_FULL_SCALE;
        cancelKeyboardPanAnimation();
        kbdFollow = false; // the user is steering now
        float[] r = KeyboardPan.scroll(kbdPanY, limit, dyPx);
        if (r[0] != kbdPanY) {
            kbdPanY = r[0];
            applyZoomTransform();
        }
        return Math.round(r[1] * Protocol.INPUT_FULL_SCALE / rootH);
    }

    /**
     * Watches where the compose bar sits while it is open. Its window moves when the soft keyboard
     * shows or hides, and opening it again finds it already in place, neither of which runs a layout
     * pass a listener would see, so it is read a few times a second instead.
     */
    private final Runnable kbdTopWatch = new Runnable() {
        private final int[] barLoc = new int[2];
        private final int[] rootLoc = new int[2];

        @Override
        public void run() {
            if (!kbdOpen || kbdDialog == null) return;
            Window window = kbdDialog.getWindow();
            View decor = window != null ? window.peekDecorView() : null;
            if (decor != null && decor.isShown()) {
                decor.getLocationOnScreen(barLoc);
                root.getLocationOnScreen(rootLoc);
                onKeyboardTopChanged(barLoc[1] - rootLoc[1]);
            }
            ui.postDelayed(this, KBD_WATCH_MS);
        }
    };

    /** Keyboard bar moved (opened, keyboard shown or hidden): re-clamp and follow the touched point. */
    private void onKeyboardTopChanged(float top) {
        if (!kbdOpen || top == kbdTop) return;
        kbdTop = top;
        float limit = keyboardPanLimit();
        if (kbdFollow && lastTouchWireY >= 0 && SystemClock.uptimeMillis() - lastTouchAt < KBD_FOLLOW_TOUCH_MS) {
            float rootH = root.getHeight();
            float videoY = lastTouchWireY / (float) Protocol.INPUT_FULL_SCALE * video.getHeight();
            float pointY = rootH / 2f + zoomPanY + kbdPanY + (videoY - video.getHeight() / 2f) * zoomScale;
            float margin = KBD_FOLLOW_MARGIN_DP * getResources().getDisplayMetrics().density;
            animateKeyboardPan(KeyboardPan.follow(kbdPanY, limit, pointY, kbdTop, margin));
        } else {
            applyZoomTransform();
        }
        if (!kbdHintShown && limit > 0f) {
            kbdHintShown = true;
            Toast.makeText(this, "Swipe with two fingers to see the screen behind the keyboard", Toast.LENGTH_SHORT).show();
        }
    }

    private void animateKeyboardPan(float target) {
        cancelKeyboardPanAnimation();
        if (target == kbdPanY) {
            applyZoomTransform();
            return;
        }
        ValueAnimator animator = ValueAnimator.ofFloat(kbdPanY, target);
        animator.setDuration(180);
        animator.addUpdateListener(new ValueAnimator.AnimatorUpdateListener() {
            @Override
            public void onAnimationUpdate(ValueAnimator a) {
                kbdPanY = (Float) a.getAnimatedValue();
                applyZoomTransform();
            }
        });
        kbdPanAnimator = animator;
        animator.start();
    }

    private void cancelKeyboardPanAnimation() {
        if (kbdPanAnimator != null) {
            kbdPanAnimator.cancel();
            kbdPanAnimator = null;
        }
    }

    private void applyInputState(int state) {
        if (!streaming) return;
        int previous = inputState;
        inputState = state;
        if (!touchControlsMac()) {
            stopTouch();
            closeKeyboardBar();
        }
        updateKeyboardControlsVisibility();
        updateFullControl();
        if (request == null || !request.touch || state == announcedInputState) return;
        announcedInputState = state;
        String message;
        switch (state) {
            case Protocol.INPUT_ACTIVE:
                message = (previous == Protocol.INPUT_NEEDS_PERMISSION ? "Permission granted. " : "")
                        + "Touch is on. Tap to click, hold or tap with two fingers to right-click, and swipe with two fingers to scroll. "
                        + "Swipe with three fingers for Mission Control, App Exposé or Spaces. Tap with three fingers for session controls.";
                break;
            case Protocol.INPUT_DRY_RUN:
                message = "Test mode: Touch events are logged on the Mac. Tap with three fingers for session controls.";
                break;
            case Protocol.INPUT_NEEDS_PERMISSION:
                message = "To enable touch, open System Settings > Privacy & Security > Accessibility on the Mac "
                        + "and allow the app running revdesk-host, such as Terminal.";
                break;
            default:
                message = "The Mac is not accepting touch input. Update revdesk-host or check whether it was started with --no-input.";
                break;
        }
        Toast.makeText(this, message, Toast.LENGTH_LONG).show();
    }

    private boolean audioSupported() {
        return streaming && audioState != Protocol.AUDIO_UNAVAILABLE;
    }

    private void setAudioEnabled(boolean enabled) {
        audioEnabled = enabled;
        audioCheck.setChecked(enabled);
        prefs.edit().putBoolean("audio_enabled", enabled).apply();
        if (!streaming) return;
        if (!enabled) {
            audioPlayer.stop();
            if (audioSupported()) control.sendSetAudio(false);
        } else if (audioSupported()) {
            audioPlayer.start();
            control.sendSetAudio(true);
        }
    }

    @Override
    public void onMicRequest(final boolean enabled) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                micWanted = enabled;
                if (enabled) {
                    applyMicWanted();
                } else {
                    stopMic(true);
                }
            }
        });
    }

    /** The Mac wants the microphone: start it, or ask for the permission (only with RevDesk in front). */
    private void applyMicWanted() {
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            startMic();
        } else if (micPermissionAsked) {
            setMicState(Protocol.MIC_DENIED);
        } else if (inBackground) {
            micAskOnReturn = true; // asking now would pull RevDesk over the app in front
        } else {
            micPermissionAsked = true;
            Toast.makeText(MainActivity.this, "The Mac wants to use the tablet microphone as \"RevDesk Mic\".",
                    Toast.LENGTH_LONG).show();
            requestPermissions(new String[] {android.Manifest.permission.RECORD_AUDIO}, REQ_MIC_PERMISSION);
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        boolean granted = grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED;
        if (granted) refreshSessionService(); // from Android 11, mic and camera work out of sight only under its type
        if (requestCode == REQ_CAMERA_PERMISSION) {
            if (!streaming || cameraWanted == null) return;
            if (granted) {
                startCamera(cameraWanted);
            } else {
                sendCameraState(Protocol.CAMERA_DENIED, cameraWanted.facing, 0, 0, 0);
                Toast.makeText(this, "Camera permission denied. The Mac cannot use the tablet camera.",
                        Toast.LENGTH_LONG).show();
            }
            return;
        }
        if (requestCode != REQ_MIC_PERMISSION) return;
        if (!streaming || !micWanted) return;
        if (granted) {
            startMic();
        } else {
            setMicState(Protocol.MIC_DENIED);
            Toast.makeText(this, "Microphone permission denied. The Mac cannot use the tablet microphone.", Toast.LENGTH_LONG).show();
        }
    }

    private void startMic() {
        boolean ok = micCapture.start(new MicCapture.Sink() {
            @Override
            public void onMicFrame(byte[] frame) {
                control.sendMicFrame(frame);
            }

            @Override
            public void onMicFailed() {
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        if (streaming && micWanted) setMicState(Protocol.MIC_UNAVAILABLE);
                    }
                });
            }
        });
        setMicState(ok ? Protocol.MIC_ACTIVE : Protocol.MIC_UNAVAILABLE);
    }

    @Override
    public void onCameraRequest(final Protocol.CameraRequest request) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                if (!request.enabled) {
                    stopCamera(true);
                    return;
                }
                cameraWanted = request;
                applyCameraWanted(request);
            }
        });
    }

    /** The Mac wants the camera: start it, or ask for the permission (only with RevDesk in front). */
    private void applyCameraWanted(Protocol.CameraRequest request) {
        if (checkSelfPermission(android.Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startCamera(request);
        } else if (cameraPermissionAsked) {
            sendCameraState(Protocol.CAMERA_DENIED, request.facing, 0, 0, 0);
        } else if (inBackground) {
            cameraAskOnReturn = true; // asking now would pull RevDesk over the app in front
        } else {
            cameraPermissionAsked = true;
            Toast.makeText(MainActivity.this, "The Mac wants to use the tablet camera.", Toast.LENGTH_LONG).show();
            requestPermissions(new String[] {android.Manifest.permission.CAMERA}, REQ_CAMERA_PERMISSION);
        }
    }

    @SuppressWarnings("deprecation") // getDefaultDisplay(): getDisplay() needs API 30
    private void startCamera(final Protocol.CameraRequest request) {
        if (cameraStreamer == null) cameraStreamer = new CameraStreamer(this);
        int rotation = getWindowManager().getDefaultDisplay().getRotation() * 90;
        cameraStreamer.start(request, rotation, new CameraStreamer.Sink() {
            @Override
            public boolean onCameraFrame(byte[] payload) {
                return control.sendCameraFrame(payload);
            }

            @Override
            public void onCameraStarted(int width, int height, int rotationDegrees) {
                sendCameraState(Protocol.CAMERA_ACTIVE, request.facing, width, height, rotationDegrees);
            }

            @Override
            public void onCameraFailed() {
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        if (streaming && cameraWanted == request) {
                            sendCameraState(Protocol.CAMERA_UNAVAILABLE, request.facing, 0, 0, 0);
                        }
                    }
                });
            }
        });
    }

    /** report: tell the Mac (only when it asked, i.e. it knows CAMERA_STATUS). */
    private void stopCamera(boolean report) {
        if (cameraStreamer != null) cameraStreamer.stop();
        Protocol.CameraRequest was = cameraWanted;
        cameraWanted = null;
        if (report && streaming) {
            sendCameraState(Protocol.CAMERA_OFF, was != null ? was.facing : Protocol.CAMERA_FACING_FRONT, 0, 0, 0);
        }
    }

    private void sendCameraState(int state, int facing, int width, int height, int rotationDegrees) {
        control.sendCameraStatus(Protocol.encodeCameraStatus(state, facing, width, height, rotationDegrees));
    }

    /** report: tell the Mac (only when it asked, i.e. it knows MIC_STATUS). */
    private void stopMic(boolean report) {
        micCapture.stop();
        if (report && streaming) {
            setMicState(Protocol.MIC_OFF);
        } else {
            micState = Protocol.MIC_OFF;
        }
        if (!report) micWanted = false;
    }

    private void setMicState(int state) {
        micState = state;
        control.sendMicStatus(state);
        updateHud();
    }

    private String micLabel() {
        switch (micState) {
            case Protocol.MIC_ACTIVE: return "on";
            case Protocol.MIC_DENIED: return "permission denied";
            case Protocol.MIC_UNAVAILABLE: return "could not open";
            default: return micWanted ? "waiting" : "off";
        }
    }

    private String audioLabel() {
        if (!audioSupported()) return "not supported by host";
        return audioEnabled ? "on" : "off";
    }

    private String touchLabel() {
        if (request == null || !request.touch) return "off (tablet setting)";
        switch (inputState) {
            case Protocol.INPUT_ACTIVE: return trackpadMode ? "on (Trackpad)" : "on (Touch)";
            case Protocol.INPUT_DRY_RUN: return "test mode (logged only)";
            case Protocol.INPUT_NEEDS_PERMISSION: return "waiting for Accessibility permission on the Mac";
            default: return "not supported by host";
        }
    }

    // ---- ControlClient.Listener (control thread) ----

    @Override
    public void onStateChanged(final int state, final String detail) {
        android.util.Log.i("RevDesk", "connection: state " + state + " · " + detail);
        // Here on the connection's thread, not in the posted part: the panel must hear of the drop
        // before it hears of the next connection (onAuthenticated, also on this thread).
        if (state == ControlClient.STATE_RECONNECTING) remotePanel.onDisconnected();
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                setLinkUp(state == ControlClient.STATE_CONNECTED);
                switch (state) {
                    case ControlClient.STATE_CONNECTING:
                        showOverlay("Connecting to " + detail + "…");
                        break;
                    case ControlClient.STATE_AUTHENTICATING:
                        showOverlay("Verifying PIN…");
                        break;
                    case ControlClient.STATE_CONNECTED:
                        if (!firstFrameShown) {
                            showOverlay("Connected (" + detail + "). Waiting for video from the Mac…\n"
                                    + "If macOS asks how to use the 'RevDesk' display, choose Extend.");
                        } else {
                            overlay.setVisibility(View.GONE);
                        }
                        break;
                    case ControlClient.STATE_RECONNECTING:
                        showOverlay("Connection lost: " + detail);
                        if (pairedSession != null && pairedTarget == null) {
                            // The Mac app may come back on a new address (restart, new DHCP lease).
                            pairedTarget = pairedSession;
                            if (!discovery.isRunning()) discovery.start(MainActivity.this);
                        }
                        break;
                    default:
                        stopStreaming("Disconnected.", true);
                        break;
                }
            }
        });
    }

    @Override
    public void onAuthenticated(final Protocol.AuthOk session, InetAddress hostAddress) {
        remotePanel.onConnected();
        ControlClient.Route used = sessionRoutes != null ? control.currentRoute() : null;
        if (used != null && used.remote && request != null && !request.remoteMode && request.fps > 30) {
            // An all-in-one QR fell through to VPN/WSS: 30 fps at <= 1.5 Mbps suits a WAN path.
            control.updateParams(30, Math.min(request.bitrateKbps, 1_500));
        }
        videoWidth = session.width;
        videoHeight = session.height;
        transport = session.transport;
        videoConfigAtNs = 0;
        decoder.setStreamFormat(session.width, session.height, session.fps);
        if (session.transport == Protocol.TRANSPORT_UDP) {
            try {
                receiver.start(session.sessionId, hostAddress, this, udpAudioCallback);
            } catch (SocketException e) {
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        if (streaming && request != null) restartStreaming(request.withTcp());
                    }
                });
                return;
            }
        } else {
            receiver.stop();
        }
        ui.post(new Runnable() {
            @Override
            public void run() {
                videoPauseSent = false; // a new session on the Mac starts with video on
                video.getHolder().setFixedSize(session.width, session.height);
                layoutVideo();
                if (pairedTarget != null) {
                    pairedTarget = null;
                    discovery.stop(); // found it: no more listening while streaming
                }
                applyInputState(session.inputState);
                if (Protocol.isLocked(lockState)) {
                    // A reconnect is a new session: the host released the lock when the old one dropped.
                    Toast.makeText(MainActivity.this, "The connection dropped and the Mac unlocked automatically.",
                            Toast.LENGTH_LONG).show();
                }
                lockState = Protocol.LOCK_UNAVAILABLE; // until the host offers the lock (INPUT_LOCK_STATUS)
                updateLockBadge();
                gestures.setSwipeTracking(false); // until the host says it follows swipes (INPUT_FEATURES)
                stopMic(false); // a new session: the Mac asks again if it still wants the microphone
                stopCamera(false);
                audioState = session.audioState;
                if (audioSupported() && audioEnabled) {
                    audioPlayer.start();
                    control.sendSetAudio(true);
                } else {
                    audioPlayer.stop();
                }
            }
        });
    }

    @Override
    public void onInputState(final int state) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                applyInputState(state);
            }
        });
    }

    @Override
    public void onAudioStatus(final int state) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                audioState = state;
                if (state == Protocol.AUDIO_UNAVAILABLE || !audioEnabled) {
                    audioPlayer.stop();
                } else if (state == Protocol.AUDIO_ACTIVE) {
                    audioPlayer.start();
                }
                updateHud();
            }
        });
    }

    @Override
    public void onRemoteMessage(int type, byte[] payload, int length) {
        remotePanel.onRemoteMessage(type, payload, length);
        if (type != Protocol.MSG_REMOTE_STATUS) return;
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                updateHud();
                // A new session (first, or back after a drop) starts with video on: pause it again if
                // the page is open or RevDesk is out of sight.
                syncVideoPause();
            }
        });
    }

    @Override
    public void onClipboardStatus(final boolean fromTablet) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                macClipboard.onStatus(fromTablet);
            }
        });
    }

    @Override
    public void onHostRoutes(final List<Protocol.HostRoute> advertised) {
        final String hostIdHex = activePairedHostId;
        if (hostIdHex == null || advertised == null || advertised.isEmpty()) return;
        final List<ControlClient.Route> incoming = new ArrayList<>();
        for (Protocol.HostRoute hr : advertised) {
            Protocol.Endpoint ep = Protocol.parseEndpoint(hr.host, hr.port);
            if (ep == null) continue;
            boolean usb = hr.kind == Protocol.ROUTE_USB;
            boolean remote = hr.kind == Protocol.ROUTE_REMOTE || hr.kind == Protocol.ROUTE_WSS;
            incoming.add(new ControlClient.Route(ep, usb || remote, remote));
        }
        if (incoming.isEmpty()) return;
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming || !hostIdHex.equals(activePairedHostId)) return;
                PairedMacsStore.Entry e = PairedMacsStore.find(pairedMacs, hostIdHex);
                if (e == null) return;
                String merged = PairedMacsStore.mergeRoutes(e.routes, incoming, true);
                if (merged.equals(e.routes)) return;
                pairedMacs = PairedMacsStore.upsert(pairedMacs, e.withRoutes(merged));
                savePairedMacs();
                refreshHostViews();
            }
        });
    }

    /** "File & Terminal" in the three-finger menu: leave the screen for the Mac's files and a shell. */
    private void openRemotePanel() {
        if (!streaming || !remotePanel.hostOffersRemote()) return;
        hud.setVisibility(View.GONE);
        closeKeyboardBar();
        releaseHardwareInput();
        remotePanel.show();
        syncVideoPause();
        updateFullControl(); // a grabbed Bluetooth keyboard goes back to Android, so it types here
    }

    private void closeRemotePanel() {
        if (!remotePanel.isShowing()) return;
        remotePanel.hide();
        syncVideoPause();
        updateFullControl();
    }

    @Override
    public void onInputFeatures(final int features) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                // Spaces and Mission Control now follow three fingers instead of jumping once.
                gestures.setSwipeTracking((features & Protocol.FEATURE_SWIPE_TRACKING) != 0);
                // A Bluetooth keyboard on the tablet may now type on the host key by key.
                hostTakesHardwareKeys = (features & Protocol.FEATURE_HARDWARE_KEYBOARD) != 0;
                hostTakesMouseRel = (features & Protocol.FEATURE_MOUSE_REL) != 0;
                hostIsWindows = (features & Protocol.FEATURE_WINDOWS_HOST) != 0;
                updateMacKeyRow();
                updateFullControl();
            }
        });
    }

    @Override
    public void onInputLockStatus(final int state, final int reason) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming) return;
                int previous = lockState;
                lockState = state;
                String message = lockMessage(previous, state, reason);
                if (message != null) Toast.makeText(MainActivity.this, message, Toast.LENGTH_LONG).show();
                updateHud();
            }
        });
    }

    private boolean lockSupported() {
        return streaming && lockState != Protocol.LOCK_UNAVAILABLE;
    }

    private void updateLockBadge() {
        boolean locked = streaming && Protocol.isLocked(lockState);
        lockBadge.setText(lockState == Protocol.LOCK_LOCKED_KEYBOARD_OPEN ? R.string.lock_badge_keyboard_open : R.string.lock_badge);
        lockBadge.setVisibility(locked ? View.VISIBLE : View.GONE);
    }

    /** What to tell the user about a lock change, or null when nothing changed for them. */
    static String lockMessage(int previous, int state, int reason) {
        boolean wasLocked = Protocol.isLocked(previous);
        switch (state) {
            case Protocol.LOCK_LOCKED:
                if (previous == Protocol.LOCK_LOCKED_KEYBOARD_OPEN) return "Secure Input ended. The Mac keyboard is locked again.";
                if (wasLocked) return null;
                return "Mac locked: The Mac keyboard and trackpad are disabled. You can still control the Mac from the tablet. "
                        + "Press Ctrl+C on the Mac keyboard or tap the 🔒 badge to unlock.";
            case Protocol.LOCK_LOCKED_KEYBOARD_OPEN:
                if (previous == Protocol.LOCK_LOCKED_KEYBOARD_OPEN) return null;
                return "Mac locked with Secure Input active. The Mac keyboard still works, and Ctrl+C cannot unlock it. "
                        + "The trackpad stays locked. Unlock from the tablet or click the Mac trackpad 5 times quickly.";
            case Protocol.LOCK_UNLOCKED:
                if (reason == Protocol.LOCK_REASON_TAP_FAILED) {
                    return "Could not lock the Mac or keep it locked because macOS rejected the event tap. Check RevDesk's Accessibility permission on the Mac.";
                }
                if (!wasLocked) return null;
                switch (reason) {
                    case Protocol.LOCK_REASON_MAC_SHORTCUT: return "Mac unlocked from the Mac (Ctrl+C).";
                    case Protocol.LOCK_REASON_MAC_CLICKS: return "Mac unlocked from the Mac (5 trackpad clicks).";
                    case Protocol.LOCK_REASON_MENU_BAR: return "Mac unlocked from the RevDesk menu bar.";
                    default: return "Mac unlocked.";
                }
            default:
                // Only once the lock had been offered: at connect the touch-permission toast already explains it.
                if (wasLocked || previous == Protocol.LOCK_UNLOCKED) {
                    return "Locking the Mac requires tablet touch control.";
                }
                return null;
        }
    }

    @Override
    public void onTcpAudioFrame(byte[] data, int offset, int length) {
        if (audioEnabled && audioPlayer != null) audioPlayer.enqueue(data, offset, length);
    }

    private final UdpVideoReceiver.AudioCallback udpAudioCallback = new UdpVideoReceiver.AudioCallback() {
        @Override
        public void onAudioPacket(byte[] data, int offset, int length) {
            if (audioEnabled && audioPlayer != null) audioPlayer.enqueue(data, offset, length);
        }
    };

    @Override
    public void onShowKeyboard() {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (streaming && touchControlsMac() && keyboardEnabled && !kbdOpen) {
                    openKeyboardBar();
                }
            }
        });
    }

    @Override
    public void onVideoConfig(Protocol.VideoConfig config) {
        udpBytesAtVideoConfig = receiver.bytesReceived();
        videoConfigAtNs = System.nanoTime();
    }

    @Override
    public void onTcpVideoFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
        tcpBytes += length;
        // Out of sight there is no surface: an older Mac that cannot pause video gets no keyframe requests.
        if (inBackground) return;
        if (!decoder.submitFrame(data, offset, length, ptsUs, keyframe)) control.requestIdr(frameSeq);
    }

    @Override
    public void onRtt(int rtt) {
        rttMs = rtt;
    }

    @Override
    public void onFatalError(final int authFailReason, final String message) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (authFailReason == Protocol.AUTH_FAIL_BAD_PIN) {
                    sessionPin = null;
                    pinInput.setText("");
                }
                stopStreaming(message, true);
            }
        });
    }

    // ---- UdpVideoReceiver.FrameCallback (receiver thread) ----

    @Override
    public void onFrame(byte[] data, int offset, int length, long frameSeq, long ptsUs, boolean keyframe) {
        if (inBackground) return; // see onTcpVideoFrame
        if (!decoder.submitFrame(data, offset, length, ptsUs, keyframe)) control.requestIdr(frameSeq);
    }

    @Override
    public void onKeyframeNeeded(long lastGoodSeq) {
        if (!inBackground) control.requestIdr(lastGoodSeq);
    }

    // ---- H264DecoderRenderer.Callback ----

    @Override
    public void onKeyframeNeeded() {
        control.requestIdr(0);
    }

    @Override
    public void onDecoderStarted(String codecName, boolean hardware) {}

    @Override
    public void onFirstFrameRendered() {
        ui.post(new Runnable() {
            @Override
            public void run() {
                firstFrameShown = true;
                if (streaming) overlay.setVisibility(View.GONE);
            }
        });
    }

    @Override
    public void onFpsFallbackSuggested(final int fps) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (!streaming || currentFps <= fps) return;
                Toast.makeText(MainActivity.this, "The tablet decoder cannot keep up at " + currentFps + " fps. Switching to " + fps + " fps.",
                        Toast.LENGTH_LONG).show();
                changeParams(fps, currentBitrate);
            }
        });
    }

    @Override
    public void onDecoderError(final String message) {
        ui.post(new Runnable() {
            @Override
            public void run() {
                if (streaming) showOverlay(message);
            }
        });
    }

    // ---- Surface ----

    @Override
    public void surfaceCreated(SurfaceHolder holder) {}

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        decoder.setSurface(holder.getSurface());
        if (streaming) control.requestIdr(0);
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        stopTouch();
        decoder.setSurface(null); // must finish before the surface goes away
    }

    /** Fit the stream's aspect ratio inside the screen, centred (letterbox if they differ). */
    private void layoutVideo() {
        DisplayMetrics metrics = displayMetrics();
        int width = Math.max(metrics.widthPixels, metrics.heightPixels);
        int height = Math.min(metrics.widthPixels, metrics.heightPixels);
        if (width == 0 || height == 0) return;
        float scale = Math.min(width / (float) videoWidth, height / (float) videoHeight);
        int w = Math.round(videoWidth * scale);
        int h = Math.round(videoHeight * scale);
        FrameLayout.LayoutParams params = (FrameLayout.LayoutParams) video.getLayoutParams();
        if (params.width != w || params.height != h || params.gravity != Gravity.CENTER) {
            params.width = w;
            params.height = h;
            params.gravity = Gravity.CENTER;
            video.setLayoutParams(params);
        }
        applyZoomTransform();
    }

    // ---- Platform helpers ----

    // WIFI_MODE_FULL_HIGH_PERF is deprecated from API 29, where LOW_LATENCY replaces it; the SM-T285
    // runs API 25, where HIGH_PERF is what turns the radio's power saving off.
    @SuppressWarnings("deprecation")
    private WifiManager.WifiLock createWifiLock() {
        WifiManager wifi = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        if (wifi == null) return null;
        int mode = Build.VERSION.SDK_INT >= 29 ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
        WifiManager.WifiLock lock = wifi.createWifiLock(mode, "RevDesk:stream");
        lock.setReferenceCounted(false);
        return lock;
    }

    // WIFI_MODE_FULL is deprecated (a no-op) from API 29; below that it keeps Wi-Fi associated with
    // the screen off whatever the "Wi-Fi during sleep" setting says, without the high-perf radio cost.
    @SuppressWarnings("deprecation")
    private WifiManager.WifiLock createBackgroundWifiLock() {
        WifiManager wifi = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
        if (wifi == null) return null;
        WifiManager.WifiLock lock = wifi.createWifiLock(WifiManager.WIFI_MODE_FULL, "RevDesk:session");
        lock.setReferenceCounted(false);
        return lock;
    }

    @SuppressWarnings("deprecation")
    private DisplayMetrics displayMetrics() {
        DisplayMetrics metrics = new DisplayMetrics();
        getWindowManager().getDefaultDisplay().getRealMetrics(metrics);
        return metrics;
    }

    @SuppressWarnings("deprecation")
    private void enterImmersive() {
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY);
    }

    @SuppressWarnings("deprecation")
    private void exitImmersive() {
        getWindow().getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
    }

    // ---- Virtual keyboard compose bar (tablet only, above soft keyboard) ----

    private void setKeyboardEnabled(boolean enabled) {
        keyboardEnabled = enabled;
        prefs.edit().putBoolean("keyboard_enabled", enabled).apply();
        if (!enabled) closeKeyboardBar();
        updateKeyboardControlsVisibility();
    }

    private void updateKeyboardControlsVisibility() {
        boolean canUse = touchControlsMac() && keyboardEnabled;
        kbdFab.setVisibility(canUse && !kbdOpen ? View.VISIBLE : View.GONE);
        if (!canUse && kbdOpen) closeKeyboardBar();
    }

    @SuppressWarnings("deprecation")
    private void openKeyboardBar() {
        if (!touchControlsMac() || !keyboardEnabled) return;
        if (kbdDialog == null) {
            final Dialog dialog = new Dialog(this);
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
            dialog.setContentView(R.layout.keyboard_bar);
            dialog.setCanceledOnTouchOutside(false);
            Window window = dialog.getWindow();
            if (window != null) {
                window.setBackgroundDrawable(new ColorDrawable(Color.TRANSPARENT));
                window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
                window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL);
                window.setGravity(Gravity.BOTTOM);
                window.setLayout(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.WRAP_CONTENT);
                window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE
                        | WindowManager.LayoutParams.SOFT_INPUT_STATE_HIDDEN);
            }
            kbdInput = (EditText) dialog.findViewById(R.id.kbdInput);
            dialog.findViewById(R.id.kbdSend).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    sendComposedText();
                }
            });
            dialog.findViewById(R.id.kbdEnter).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    if (!touchControlsMac()) return;
                    if (hostTakesHardwareKeys) sendMacKey(MacKeyRow.KEY_RETURN, 0);
                    else control.sendKey(Protocol.KEY_RETURN);
                }
            });
            dialog.findViewById(R.id.kbdBackspace).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    if (!touchControlsMac()) return;
                    if (hostTakesHardwareKeys) sendMacKey(MacKeyRow.KEY_DELETE, 0);
                    else control.sendKey(Protocol.KEY_BACKSPACE);
                }
            });
            setUpMacKeyRow(dialog);
            dialog.findViewById(R.id.kbdClose).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    closeKeyboardBar();
                }
            });
            kbdInput.setOnEditorActionListener(new TextView.OnEditorActionListener() {
                @Override
                public boolean onEditorAction(TextView v, int actionId, KeyEvent event) {
                    // A hardware Enter (a physical keyboard, or a keyboard that sends key events)
                    // comes as IME_NULL, once for down and once for up: act on the down only.
                    boolean hardEnter = actionId == EditorInfo.IME_NULL && event != null
                            && event.getKeyCode() == KeyEvent.KEYCODE_ENTER;
                    if (hardEnter && event.getAction() != KeyEvent.ACTION_DOWN) return true;
                    if (actionId == EditorInfo.IME_ACTION_SEND || hardEnter) {
                        if (kbdRawInput) sendMacKey(MacKeyRow.KEY_RETURN, 0);
                        else sendComposedText();
                        return true;
                    }
                    return false;
                }
            });
            dialog.setOnDismissListener(new DialogInterface.OnDismissListener() {
                @Override
                public void onDismiss(DialogInterface d) {
                    if (kbdOpen) closeKeyboardBar();
                }
            });
            kbdDialog = dialog;
        }
        kbdOpen = true;
        kbdTop = -1f;
        kbdFollow = touchControlsMac() && !trackpadMode;
        ui.removeCallbacks(kbdTopWatch);
        ui.post(kbdTopWatch);
        kbdFab.setVisibility(View.GONE);
        kbdMacRow.setVisibility(hostTakesHardwareKeys ? View.VISIBLE : View.GONE);
        updateMacKeyRow();
        kbdDialog.show();
        kbdInput.requestFocus();
        // Open the IME explicitly once the dialog window is attached; using STATE_HIDDEN on the
        // window lets hideSoftInputFromWindow close it reliably when the user taps ×.
        kbdInput.post(new Runnable() {
            @Override
            public void run() {
                if (!kbdOpen || kbdInput == null) return;
                InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
                if (imm != null) imm.showSoftInput(kbdInput, InputMethodManager.SHOW_IMPLICIT);
            }
        });
    }

    private void closeKeyboardBar() {
        kbdOpen = false;
        ui.removeCallbacks(kbdTopWatch);
        kbdTop = -1f;
        kbdFollow = false;
        cancelKeyboardPanAnimation();
        if (kbdPanY != 0f) {
            kbdPanY = 0f; // the keyboard drops away at once; the picture goes back with it
            applyZoomTransform();
        }
        InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        if (kbdInput != null) {
            // Hide using the dialog EditText's own window token BEFORE dismissing the dialog,
            // otherwise Android ignores the request and leaves the soft keyboard stuck open.
            if (imm != null && kbdInput.getWindowToken() != null) {
                imm.hideSoftInputFromWindow(kbdInput.getWindowToken(), 0);
            }
            kbdEditing = true;
            kbdInput.setText(""); // never keep typed text around after closing
            kbdInput.setInputType(KBD_INPUT_COMPOSE);
            kbdInput.setHint(R.string.kbd_hint);
            kbdEditing = false;
            kbdInput.clearFocus();
        }
        // Modifiers never outlive the bar; typing directly is set up again when it reopens.
        macKeys.clear();
        kbdRawInput = false;
        kbdInputDirect = false;
        if (kbdDialog != null && kbdDialog.isShowing()) {
            kbdDialog.dismiss();
        }
        if (imm != null && root.getWindowToken() != null) {
            imm.hideSoftInputFromWindow(root.getWindowToken(), 0);
        }
        if (streaming) enterImmersive();
        updateKeyboardControlsVisibility();
    }

    private void sendComposedText() {
        if (!touchControlsMac()) return;
        String text = kbdInput.getText().toString().replace(KBD_SENTINEL, "");
        if (text.isEmpty()) return;
        control.sendText(text, false);
        kbdEditing = true;
        kbdInput.setText(kbdRawInput && kbdDirect ? KBD_SENTINEL : ""); // never retain sent text in the input bar
        kbdInput.setSelection(kbdInput.length());
        kbdEditing = false;
    }

    // ---- Mac key row (sticky ⌃ ⌥ ⇧ ⌘, esc, tab, arrows, shortcuts, typing directly) ----

    private void setUpMacKeyRow(Dialog dialog) {
        kbdMacRow = dialog.findViewById(R.id.kbdMacRow);
        kbdSendButton = (Button) dialog.findViewById(R.id.kbdSend);
        kbdDirectButton = (Button) dialog.findViewById(R.id.kbdDirect);
        int[] modifierIds = {R.id.kbdCtrl, R.id.kbdOpt, R.id.kbdShift, R.id.kbdCmd};
        int[] modifiers = {MacKeyRow.CONTROL, MacKeyRow.OPTION, MacKeyRow.SHIFT, MacKeyRow.COMMAND};
        for (int i = 0; i < modifierIds.length; i++) {
            final int modifier = modifiers[i];
            kbdModifierButtons[modifier] = (Button) dialog.findViewById(modifierIds[i]);
            kbdModifierButtons[modifier].setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    macKeys.tapModifier(modifier);
                    updateMacKeyRow();
                }
            });
        }
        int[][] keys = {
                {R.id.kbdEsc, MacKeyRow.KEY_ESCAPE, 0},
                {R.id.kbdTab, MacKeyRow.KEY_TAB, 0},
                {R.id.kbdLeft, MacKeyRow.KEY_LEFT, 0},
                {R.id.kbdUp, MacKeyRow.KEY_UP, 0},
                {R.id.kbdDown, MacKeyRow.KEY_DOWN, 0},
                {R.id.kbdRight, MacKeyRow.KEY_RIGHT, 0},
        };
        for (final int[] key : keys) {
            dialog.findViewById(key[0]).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    sendMacKey(key[1], key[2]);
                }
            });
        }
        kbdCopyButton = (Button) dialog.findViewById(R.id.kbdCopy);
        kbdPasteButton = (Button) dialog.findViewById(R.id.kbdPaste);
        kbdUndoButton = (Button) dialog.findViewById(R.id.kbdUndo);
        kbdSelectAllButton = (Button) dialog.findViewById(R.id.kbdSelectAll);
        Object[][] shortcuts = {
                {kbdCopyButton, MacKeyRow.KEY_C},
                {kbdPasteButton, MacKeyRow.KEY_V},
                {kbdUndoButton, MacKeyRow.KEY_Z},
                {kbdSelectAllButton, MacKeyRow.KEY_A},
        };
        for (final Object[] shortcut : shortcuts) {
            final int keyCode = (Integer) shortcut[1];
            ((Button) shortcut[0]).setOnClickListener(new View.OnClickListener() {
                @Override
                public void onClick(View v) {
                    int mod = hostIsWindows ? HardwareKeys.MOD_CONTROL : HardwareKeys.MOD_COMMAND;
                    sendMacKey(keyCode, mod);
                }
            });
        }
        kbdDirectButton.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (!kbdDirect) sendComposedText(); // what was typed so far goes first
                kbdDirect = !kbdDirect;
                prefs.edit().putBoolean("keyboard_direct", kbdDirect).apply();
                updateMacKeyRow();
            }
        });
        kbdInput.addTextChangedListener(new TextWatcher() {
            private int start;
            private int before;
            private int count;

            @Override
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}

            @Override
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                this.start = start;
                this.before = before;
                this.count = count;
            }

            @Override
            public void afterTextChanged(Editable s) {
                if (kbdEditing || !kbdRawInput) return;
                if (kbdDirect) {
                    String now = s.toString();
                    String typed = now.replace(KBD_SENTINEL, "");
                    if (typed.isEmpty() && !now.contains(KBD_SENTINEL)) {
                        sendMacKey(MacKeyRow.KEY_DELETE, 0); // ⌫ on the soft keyboard
                    } else if (!typed.isEmpty()) {
                        sendTypedToMac(typed);
                    }
                    resetDirectInput();
                } else if (before == 0 && count > 0) {
                    // A modifier waits: the character just typed is a shortcut, not part of the draft.
                    String typed = s.subSequence(start, start + count).toString();
                    kbdEditing = true;
                    s.delete(start, start + count);
                    kbdEditing = false;
                    sendTypedToMac(typed);
                }
            }
        });
    }

    /** Presses a Mac key with the modifiers that are on, plus extraBits; ONCE modifiers are used up. */
    private void sendMacKey(int macKeyCode, int extraBits) {
        if (!touchControlsMac() || !hostTakesHardwareKeys) return;
        for (MacKeyRow.Press p : macKeys.tap(macKeyCode, extraBits)) {
            control.sendHardwareKey(p.down, false, p.macKeyCode, p.modifiers);
        }
        updateMacKeyRow();
    }

    /** Characters typed while typing directly or with a modifier on. */
    private void sendTypedToMac(String typed) {
        if (!touchControlsMac()) return;
        StringBuilder plain = new StringBuilder();
        for (int i = 0; i < typed.length(); i++) {
            char c = typed.charAt(i);
            int key = macKeys.anyArmed() ? MacKeyRow.keyForChar(c) : -1;
            if (key < 0) {
                plain.append(c);
                continue;
            }
            if (plain.length() > 0) {
                control.sendText(plain.toString(), false);
                plain.setLength(0);
            }
            boolean shift = (key & MacKeyRow.NEEDS_SHIFT) != 0;
            sendMacKey(key & 0xFF, shift ? HardwareKeys.MOD_SHIFT : 0);
        }
        // Text keeps every character as typed (accents, emoji); a newline becomes Return.
        if (plain.length() > 0) control.sendText(plain.toString(), false);
    }

    private void resetDirectInput() {
        kbdEditing = true;
        kbdInput.setText(KBD_SENTINEL);
        kbdInput.setSelection(kbdInput.length());
        kbdEditing = false;
    }

    /** Shows the modifiers' states and switches the input box between drafting and raw keystrokes. */
    private void updateMacKeyRow() {
        if (kbdInput == null || kbdMacRow == null) return;
        boolean win = hostIsWindows;
        if (kbdModifierButtons[MacKeyRow.CONTROL] != null) {
            kbdModifierButtons[MacKeyRow.CONTROL].setText(win ? R.string.kbd_ctrl_win : R.string.kbd_ctrl);
            kbdModifierButtons[MacKeyRow.CONTROL].setTextSize(win ? 13f : 22f);
            kbdModifierButtons[MacKeyRow.OPTION].setText(win ? R.string.kbd_alt_win : R.string.kbd_opt);
            kbdModifierButtons[MacKeyRow.OPTION].setTextSize(win ? 13f : 17f);
            kbdModifierButtons[MacKeyRow.SHIFT].setText(win ? R.string.kbd_shift_win : R.string.kbd_shift);
            kbdModifierButtons[MacKeyRow.SHIFT].setTextSize(win ? 13f : 22f);
            kbdModifierButtons[MacKeyRow.COMMAND].setText(win ? R.string.kbd_win : R.string.kbd_cmd);
            kbdModifierButtons[MacKeyRow.COMMAND].setTextSize(win ? 13f : 17f);
        }
        if (kbdCopyButton != null) {
            kbdCopyButton.setText(win ? R.string.kbd_copy_win : R.string.kbd_copy);
            kbdPasteButton.setText(win ? R.string.kbd_paste_win : R.string.kbd_paste);
            kbdUndoButton.setText(win ? R.string.kbd_undo_win : R.string.kbd_undo);
            kbdSelectAllButton.setText(win ? R.string.kbd_select_all_win : R.string.kbd_select_all);
        }
        boolean keys = hostTakesHardwareKeys;
        for (int i = 0; i < kbdModifierButtons.length; i++) {
            int state = macKeys.state(i);
            Button b = kbdModifierButtons[i];
            b.setBackgroundColor(state == MacKeyRow.LOCKED ? 0xFF01579B : state == MacKeyRow.ONCE ? 0xFF0288D1 : Color.TRANSPARENT);
            b.setPaintFlags(state == MacKeyRow.LOCKED
                    ? b.getPaintFlags() | android.graphics.Paint.UNDERLINE_TEXT_FLAG
                    : b.getPaintFlags() & ~android.graphics.Paint.UNDERLINE_TEXT_FLAG);
        }
        kbdDirectButton.setBackgroundColor(kbdDirect ? 0xFF2E7D32 : Color.TRANSPARENT);
        boolean direct = keys && kbdDirect;
        kbdSendButton.setVisibility(direct ? View.GONE : View.VISIBLE);
        boolean raw = keys && (kbdDirect || macKeys.anyArmed());
        kbdInput.setHint(direct
                ? (win ? R.string.kbd_hint_direct_win : R.string.kbd_hint_direct)
                : (win ? R.string.kbd_hint_win : R.string.kbd_hint));
        if (raw == kbdRawInput && direct == kbdInputDirect) return;
        kbdEditing = true;
        if (direct != kbdInputDirect) {
            kbdInput.setText(direct ? KBD_SENTINEL : "");
        }
        if (raw != kbdRawInput) kbdInput.setInputType(raw ? KBD_INPUT_RAW : KBD_INPUT_COMPOSE);
        kbdRawInput = raw;
        kbdInputDirect = direct;
        kbdInput.setSelection(kbdInput.length());
        kbdEditing = false;
    }

    private void hideKeyboard() {
        InputMethodManager imm = (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) imm.hideSoftInputFromWindow(root.getWindowToken(), 0);
    }
}
