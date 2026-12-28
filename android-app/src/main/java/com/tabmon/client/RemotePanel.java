package com.tabmon.client;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.text.InputType;
import android.text.format.DateFormat;
import android.text.format.Formatter;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.MimeTypeMap;
import android.widget.BaseAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.ProgressBar;
import android.widget.TextView;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * The "File & Terminal" page shown over the video: the Mac's home folder (browse, download to the
 * tablet, upload, new folder, rename, move to Trash, open on the Mac) and a terminal attached to a
 * login shell on the Mac. Built in code; lives in MainActivity so the connection stays up.
 *
 * Remote messages arrive on the connection's reader thread ({@link #onRemoteMessage}); downloads
 * are written there, everything that touches views is posted to the UI thread.
 */
final class RemotePanel {
    interface Host {
        void sendRemote(int type, byte[] payload);

        /** Opens a system file picker; the result comes back through {@link #onActivityResult}. */
        void startPicker(Intent intent, int requestCode);

        /** "← Layar": back to the Mac's screen. */
        void closePanel();
    }

    static final int REQUEST_DOWNLOAD = 0x7A01;
    static final int REQUEST_UPLOAD = 0x7A02;

    private static final int BG = 0xFF101418;
    private static final int BAR = 0xFF1B2329;
    private static final int TEXT = 0xFFECEFF1;
    private static final int DIM = 0xFF90A4AE;
    private static final int ACCENT = 0xFF4DB6AC;

    private final Activity activity;
    private final Host host;
    private final Handler ui = new Handler(Looper.getMainLooper());
    private final AtomicInteger nextRequest = new AtomicInteger(1);

    final FrameLayout view;
    private final TextView title;
    private final Button filesTab;
    private final Button terminalTab;
    private final View filesPage;
    private final View terminalPage;
    private final TextView notAllowed;
    private final TextView pathText;
    private final CheckBox hiddenCheck;
    private final ListView list;
    private final EntryAdapter adapter = new EntryAdapter();
    private final TextView emptyText;
    private final LinearLayout transferBar;
    private final TextView transferText;
    private final ProgressBar transferProgress;
    private final RemoteTerminalView terminal;
    private final List<Button> latchButtons = new ArrayList<>();

    private boolean showing;
    private boolean allowed;
    private boolean statusKnown;
    private String reason = "";
    private String currentPath = "";
    private boolean terminalTabActive;

    // Terminal state (UI thread).
    private int terminalId;
    private boolean terminalOpening;
    private boolean terminalExited;

    /** File requests waiting for an answer, by request id (callbacks run on the UI thread). */
    private final Map<Integer, Callback> pending = new ConcurrentHashMap<>();
    /** Downloads waiting for their transfer id (by request id), then running (by transfer id). */
    private final Map<Integer, Download> downloadRequests = new ConcurrentHashMap<>();
    private final Map<Integer, Download> downloads = new ConcurrentHashMap<>();
    /** Running uploads by the Mac's transfer id (for acks) and by request id (for the Mac's answers). */
    private final Map<Integer, Upload> uploads = new ConcurrentHashMap<>();
    private final Map<Integer, Upload> uploadRequests = new ConcurrentHashMap<>();
    private final RemoteProtocol.Chunk chunk = new RemoteProtocol.Chunk();
    private String pendingDownloadPath;
    private String pendingDownloadName;
    private Thread uploader;
    private final List<Uri> uploadQueue = new ArrayList<>();
    private volatile boolean connected;

    private interface Callback {
        void done(boolean ok, JSONObject json);
    }

    private static final class Entry {
        String name;
        boolean dir;
        long size;
        long mtime;
    }

    private static final class Download {
        final String name;
        final Uri uri;
        final OutputStream out;
        long size;
        long stored;
        int transferId;
        boolean cancelled;

        Download(String name, Uri uri, OutputStream out) {
            this.name = name;
            this.uri = uri;
            this.out = out;
        }
    }

    private static final class Upload {
        final String name;
        final long size;
        final Object lock = new Object();
        int transferId;
        String finalName;
        long acked;
        boolean failed;
        boolean answered;
        boolean done;
        String error;

        Upload(String name, long size) {
            this.name = name;
            this.size = size;
        }
    }

    RemotePanel(Activity activity, Host host) {
        this.activity = activity;
        this.host = host;
        Context c = activity;

        view = new FrameLayout(c);
        view.setBackgroundColor(BG);
        view.setClickable(true); // nothing under the page reacts to touches
        view.setVisibility(View.GONE);

        LinearLayout column = new LinearLayout(c);
        column.setOrientation(LinearLayout.VERTICAL);
        view.addView(column, new FrameLayout.LayoutParams(-1, -1));

        // Top bar: back to the screen, title, tabs.
        LinearLayout top = new LinearLayout(c);
        top.setOrientation(LinearLayout.HORIZONTAL);
        top.setGravity(Gravity.CENTER_VERTICAL);
        top.setBackgroundColor(BAR);
        top.setPadding(dp(8), dp(4), dp(8), dp(4));
        Button back = button("← Layar Mac");
        back.setOnClickListener(v -> host.closePanel());
        top.addView(back);
        title = text("File & Terminal", 17, TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setPadding(dp(12), 0, dp(12), 0);
        top.addView(title, new LinearLayout.LayoutParams(0, -2, 1f));
        filesTab = button("File");
        filesTab.setOnClickListener(v -> showTab(false));
        top.addView(filesTab);
        terminalTab = button("Terminal");
        terminalTab.setOnClickListener(v -> showTab(true));
        top.addView(terminalTab);
        column.addView(top, new LinearLayout.LayoutParams(-1, -2));

        FrameLayout pages = new FrameLayout(c);
        column.addView(pages, new LinearLayout.LayoutParams(-1, 0, 1f));

        notAllowed = text("", 16, TEXT);
        notAllowed.setGravity(Gravity.CENTER);
        notAllowed.setPadding(dp(32), dp(32), dp(32), dp(32));
        pages.addView(notAllowed, new FrameLayout.LayoutParams(-1, -1));

        // ---- Files page ----
        LinearLayout files = new LinearLayout(c);
        files.setOrientation(LinearLayout.VERTICAL);
        filesPage = files;
        LinearLayout pathBar = new LinearLayout(c);
        pathBar.setOrientation(LinearLayout.HORIZONTAL);
        pathBar.setGravity(Gravity.CENTER_VERTICAL);
        pathBar.setPadding(dp(8), dp(2), dp(8), dp(2));
        Button up = button("↑ Naik");
        up.setOnClickListener(v -> goUp());
        pathBar.addView(up);
        pathText = text("~", 15, ACCENT);
        pathText.setTypeface(Typeface.MONOSPACE);
        pathText.setSingleLine(true);
        pathText.setEllipsize(android.text.TextUtils.TruncateAt.START);
        pathText.setPadding(dp(10), 0, dp(10), 0);
        pathBar.addView(pathText, new LinearLayout.LayoutParams(0, -2, 1f));
        hiddenCheck = new CheckBox(c);
        hiddenCheck.setText("Tersembunyi");
        hiddenCheck.setTextColor(DIM);
        hiddenCheck.setOnCheckedChangeListener((b, checked) -> load(currentPath));
        pathBar.addView(hiddenCheck);
        Button refresh = button("⟳");
        refresh.setOnClickListener(v -> load(currentPath));
        pathBar.addView(refresh);
        Button upload = button("Unggah");
        upload.setOnClickListener(v -> pickUpload());
        pathBar.addView(upload);
        Button folder = button("Folder baru");
        folder.setOnClickListener(v -> askNewFolder());
        pathBar.addView(folder);
        files.addView(pathBar, new LinearLayout.LayoutParams(-1, -2));

        FrameLayout listFrame = new FrameLayout(c);
        list = new ListView(c);
        list.setAdapter(adapter);
        list.setDivider(null);
        list.setOnItemClickListener((p, v, pos, id) -> onEntryTapped(adapter.get(pos)));
        list.setOnItemLongClickListener((p, v, pos, id) -> {
            showEntryMenu(adapter.get(pos));
            return true;
        });
        listFrame.addView(list, new FrameLayout.LayoutParams(-1, -1));
        emptyText = text("", 15, DIM);
        emptyText.setGravity(Gravity.CENTER);
        listFrame.addView(emptyText, new FrameLayout.LayoutParams(-1, -1));
        files.addView(listFrame, new LinearLayout.LayoutParams(-1, 0, 1f));

        transferBar = new LinearLayout(c);
        transferBar.setOrientation(LinearLayout.HORIZONTAL);
        transferBar.setGravity(Gravity.CENTER_VERTICAL);
        transferBar.setBackgroundColor(BAR);
        transferBar.setPadding(dp(12), dp(4), dp(8), dp(4));
        transferText = text("", 14, TEXT);
        transferBar.addView(transferText, new LinearLayout.LayoutParams(0, -2, 1f));
        transferProgress = new ProgressBar(c, null, android.R.attr.progressBarStyleHorizontal);
        transferProgress.setMax(1000);
        transferBar.addView(transferProgress, new LinearLayout.LayoutParams(dp(200), -2));
        Button cancel = button("Batal");
        cancel.setOnClickListener(v -> cancelTransfers());
        transferBar.addView(cancel);
        transferBar.setVisibility(View.GONE);
        files.addView(transferBar, new LinearLayout.LayoutParams(-1, -2));
        pages.addView(files, new FrameLayout.LayoutParams(-1, -1));

        // ---- Terminal page ----
        LinearLayout term = new LinearLayout(c);
        term.setOrientation(LinearLayout.VERTICAL);
        terminalPage = term;
        terminal = new RemoteTerminalView(c);
        terminal.setHost(new RemoteTerminalView.Host() {
            @Override
            public void sendBytes(byte[] data, int offset, int count) {
                sendTerminalBytes(data, offset, count);
            }

            @Override
            public void onTerminalSize(int columns, int rows) {
                if (terminalId != 0) {
                    host.sendRemote(Protocol.MSG_TERMINAL_CONTROL,
                            RemoteProtocol.encodeTerminalControl(terminalId, RemoteProtocol.TERM_RESIZE, columns, rows));
                }
                maybeOpenTerminal();
            }
        });
        terminal.setLatchListener(this::refreshLatches);
        term.addView(terminal, new LinearLayout.LayoutParams(-1, 0, 1f));
        term.addView(buildExtraKeys(c), new LinearLayout.LayoutParams(-1, -2));
        pages.addView(term, new FrameLayout.LayoutParams(-1, -1));

        showTab(false);
    }

    // ---- page state ----

    boolean isShowing() {
        return showing;
    }

    void show() {
        showing = true;
        view.setVisibility(View.VISIBLE);
        view.bringToFront();
        refreshAllowed();
        if (allowed && adapter.getCount() == 0) load(currentPath);
        if (terminalTabActive) terminal.requestFocus();
    }

    void hide() {
        showing = false;
        view.setVisibility(View.GONE);
        hideKeyboard();
    }

    /** The connection (re)authenticated: the host sends MSG_REMOTE_STATUS next. */
    void onConnected() {
        connected = true;
    }

    /** The connection dropped or the stream ended: transfers stop; the shell keeps running on the Mac. */
    void onDisconnected() {
        connected = false;
        ui.post(() -> {
            failAllTransfers("Koneksi terputus.");
            terminalOpening = false;
        });
    }

    /** The user ended the session: forget the shell too (the Mac closes it after a while). */
    void onSessionEnded() {
        onDisconnected();
        ui.post(() -> {
            terminalId = 0;
            terminalExited = false;
            statusKnown = false;
            allowed = false;
            adapter.set(new ArrayList<>());
            currentPath = "";
        });
    }

    boolean hostOffersRemote() {
        return statusKnown;
    }

    private void showTab(boolean terminalTabWanted) {
        terminalTabActive = terminalTabWanted;
        filesTab.setTextColor(terminalTabWanted ? DIM : ACCENT);
        terminalTab.setTextColor(terminalTabWanted ? ACCENT : DIM);
        refreshAllowed();
        if (terminalTabWanted) {
            maybeOpenTerminal();
            terminal.showKeyboard();
        } else {
            hideKeyboard();
        }
    }

    private void refreshAllowed() {
        boolean on = statusKnown && allowed;
        notAllowed.setVisibility(on ? View.GONE : View.VISIBLE);
        notAllowed.setText(!statusKnown ? "Menunggu Mac…" : "File & Terminal belum diizinkan.\n\n" + reason);
        filesPage.setVisibility(on && !terminalTabActive ? View.VISIBLE : View.GONE);
        terminalPage.setVisibility(on && terminalTabActive ? View.VISIBLE : View.GONE);
    }

    private void hideKeyboard() {
        android.view.inputmethod.InputMethodManager imm =
                (android.view.inputmethod.InputMethodManager) activity.getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) imm.hideSoftInputFromWindow(view.getWindowToken(), 0);
    }

    /** Hardware Back on the page: up one folder, otherwise back to the screen. */
    boolean onBackPressed() {
        if (!terminalTabActive && !currentPath.isEmpty() && allowed) {
            goUp();
            return true;
        }
        return false;
    }

    // ---- incoming (reader thread) ----

    void onRemoteMessage(int type, byte[] payload, int length) {
        try {
            switch (type) {
                case Protocol.MSG_REMOTE_STATUS: {
                    boolean ok = RemoteProtocol.decodeStatusAllowed(payload, length);
                    JSONObject json = parse(RemoteProtocol.decodeStatusJson(payload, length));
                    ui.post(() -> onStatus(ok, json));
                    break;
                }
                case Protocol.MSG_FILE_RESPONSE:
                    onFileResponse(RemoteProtocol.decodeFileResponse(payload, length));
                    break;
                case Protocol.MSG_FILE_CHUNK:
                    chunk.parse(payload, length);
                    onDownloadChunk(payload);
                    break;
                case Protocol.MSG_FILE_ACK: {
                    long[] ack = RemoteProtocol.decodeAck(payload, length);
                    Upload upload = uploads.get((int) ack[0]);
                    if (upload != null) {
                        synchronized (upload.lock) {
                            upload.acked = Math.max(upload.acked, ack[1]);
                            upload.lock.notifyAll();
                        }
                    }
                    break;
                }
                case Protocol.MSG_TERMINAL_DATA: {
                    int id = RemoteProtocol.decodeTerminalId(payload, length);
                    final byte[] data = new byte[length - 2];
                    System.arraycopy(payload, 2, data, 0, data.length);
                    ui.post(() -> {
                        if (id == terminalId) terminal.append(data, data.length);
                    });
                    break;
                }
                case Protocol.MSG_TERMINAL_CONTROL: {
                    int[] control = RemoteProtocol.decodeTerminalControl(payload, length);
                    ui.post(() -> onTerminalControl(control[0], control[1], control[2]));
                    break;
                }
                default:
                    break;
            }
        } catch (Protocol.WireFormatException e) {
            android.util.Log.w("TabMon", "pesan file/terminal tidak sah: " + e.getMessage());
        }
    }

    private void onStatus(boolean ok, JSONObject json) {
        boolean wasAllowed = allowed;
        statusKnown = true;
        allowed = ok;
        reason = json.optString("reason", "");
        String user = json.optString("user", "");
        String computer = json.optString("computer", "");
        title.setText(user.isEmpty() ? "File & Terminal" : "File & Terminal · " + user + "@" + computer);
        refreshAllowed();
        if (!ok) {
            failAllTransfers(reason.isEmpty() ? "Akses dimatikan di Mac." : reason);
            return;
        }
        if (showing && (!wasAllowed || adapter.getCount() == 0)) load(currentPath);
        if (terminalId != 0) {
            // Back after a drop: re-attach to the same shell, which replays its recent output.
            terminalOpening = false;
            openTerminal(terminalId);
        } else {
            maybeOpenTerminal();
        }
    }

    private void onFileResponse(RemoteProtocol.FileResponse response) {
        JSONObject json = parse(response.json);
        Download download = downloadRequests.remove(response.requestId);
        if (download != null) {
            // On this thread: the first chunks follow right behind this answer.
            if (response.ok) {
                download.transferId = json.optInt("transfer");
                download.size = json.optLong("size");
                downloads.put(download.transferId, download);
                ui.post(() -> showTransfer("Mengunduh " + download.name, 0));
            } else {
                closeQuietly(download.out);
                deleteDocument(download.uri);
                ui.post(() -> toast(json.optString("error", "Gagal mengunduh.")));
            }
            return;
        }
        Upload upload = uploadRequests.get(response.requestId);
        if (upload != null) {
            synchronized (upload.lock) {
                if (response.ok && !"uploaded".equals(json.optString("event"))) {
                    upload.transferId = json.optInt("transfer");
                    upload.finalName = json.optString("name", upload.name);
                    upload.answered = true;
                    uploads.put(upload.transferId, upload); // before any ack can arrive
                } else if (response.ok) {
                    upload.done = true;
                } else {
                    upload.failed = true;
                    upload.error = json.optString("error", "Gagal mengunggah.");
                }
                upload.lock.notifyAll();
            }
            return;
        }
        Callback callback = pending.remove(response.requestId);
        if (callback != null) ui.post(() -> callback.done(response.ok, json));
    }

    // ---- file operations ----

    private void request(String op, JSONObject args, Callback callback) {
        int id = nextRequest.getAndIncrement();
        try {
            args.put("op", op);
        } catch (JSONException ignored) {
            // put with a String key never fails
        }
        if (callback != null) pending.put(id, callback);
        host.sendRemote(Protocol.MSG_FILE_REQUEST, RemoteProtocol.encodeFileRequest(id, args.toString()));
    }

    /** Bumped by every load, so pages of a folder left behind are dropped. */
    private int loadGeneration;

    private void load(String path) {
        if (!allowed) return;
        emptyText.setText("Memuat…");
        loadPage(path, 0, ++loadGeneration, new ArrayList<Entry>());
    }

    /** A big folder comes in pages ("next" in the answer): ask for each until the last. */
    private void loadPage(final String path, int from, final int generation, final List<Entry> entries) {
        JSONObject args = new JSONObject();
        put(args, "path", path);
        put(args, "hidden", hiddenCheck.isChecked());
        put(args, "from", from);
        request("list", args, (ok, json) -> {
            if (generation != loadGeneration) return;
            if (!ok) {
                emptyText.setText(json.optString("error", "Gagal memuat folder."));
                if (!path.isEmpty() && adapter.getCount() == 0) currentPath = "";
                return;
            }
            JSONArray array = json.optJSONArray("entries");
            for (int i = 0; array != null && i < array.length(); i++) {
                JSONObject o = array.optJSONObject(i);
                if (o == null) continue;
                Entry e = new Entry();
                e.name = o.optString("name");
                e.dir = o.optBoolean("dir");
                e.size = o.optLong("size");
                e.mtime = o.optLong("mtime");
                entries.add(e);
            }
            int next = json.optInt("next", -1);
            if (next > 0) {
                emptyText.setText("Memuat… " + entries.size() + " dari " + json.optInt("total"));
                loadPage(path, next, generation, entries);
                return;
            }
            currentPath = json.optString("path", path);
            pathText.setText(currentPath.isEmpty() ? "~" : "~/" + currentPath);
            adapter.set(entries);
            list.setSelection(0);
            emptyText.setText(entries.isEmpty() ? "Folder kosong" : "");
        });
    }

    private String child(String name) {
        return currentPath.isEmpty() ? name : currentPath + "/" + name;
    }

    private void goUp() {
        if (currentPath.isEmpty()) return;
        int slash = currentPath.lastIndexOf('/');
        load(slash < 0 ? "" : currentPath.substring(0, slash));
    }

    private void onEntryTapped(Entry entry) {
        if (entry.dir) {
            load(child(entry.name));
        } else {
            showEntryMenu(entry);
        }
    }

    private void showEntryMenu(Entry entry) {
        final String path = child(entry.name);
        List<String> labels = new ArrayList<>();
        List<Runnable> actions = new ArrayList<>();
        if (entry.dir) {
            labels.add("Buka folder");
            actions.add(() -> load(path));
        } else {
            labels.add("Unduh ke tablet");
            actions.add(() -> pickDownload(path, entry.name));
        }
        labels.add(entry.dir ? "Buka di Finder (Mac)" : "Buka di Mac");
        actions.add(() -> {
            JSONObject args = new JSONObject();
            put(args, "path", path);
            request("open", args, (ok, json) -> toast(ok ? "Dibuka di Mac" : json.optString("error", "Gagal membuka.")));
        });
        labels.add("Ganti nama");
        actions.add(() -> askRename(path, entry.name));
        labels.add("Pindahkan ke Trash");
        actions.add(() -> confirmTrash(path, entry.name));
        labels.add("Salin path");
        actions.add(() -> {
            ClipboardManager clipboard = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
            if (clipboard != null) clipboard.setPrimaryClip(ClipData.newPlainText("path", "~/" + path));
            toast("Path disalin");
        });
        new AlertDialog.Builder(activity)
                .setTitle(entry.name)
                .setItems(labels.toArray(new String[0]), (d, which) -> actions.get(which).run())
                .show();
    }

    private void askNewFolder() {
        final EditText input = new EditText(activity);
        input.setSingleLine(true);
        input.setHint("Nama folder");
        new AlertDialog.Builder(activity)
                .setTitle("Folder baru di ~/" + currentPath)
                .setView(input)
                .setPositiveButton("Buat", (d, w) -> {
                    JSONObject args = new JSONObject();
                    put(args, "path", currentPath);
                    put(args, "name", input.getText().toString());
                    request("mkdir", args, (ok, json) -> {
                        if (!ok) toast(json.optString("error", "Gagal membuat folder."));
                        load(currentPath);
                    });
                })
                .setNegativeButton("Batal", null)
                .show();
    }

    private void askRename(final String path, String name) {
        final EditText input = new EditText(activity);
        input.setSingleLine(true);
        input.setText(name);
        int dot = name.lastIndexOf('.');
        input.setSelection(0, dot > 0 ? dot : name.length());
        new AlertDialog.Builder(activity)
                .setTitle("Ganti nama")
                .setView(input)
                .setPositiveButton("Simpan", (d, w) -> {
                    JSONObject args = new JSONObject();
                    put(args, "path", path);
                    put(args, "name", input.getText().toString());
                    request("rename", args, (ok, json) -> {
                        if (!ok) toast(json.optString("error", "Gagal mengganti nama."));
                        load(currentPath);
                    });
                })
                .setNegativeButton("Batal", null)
                .show();
    }

    private void confirmTrash(final String path, String name) {
        new AlertDialog.Builder(activity)
                .setTitle("Pindahkan ke Trash Mac?")
                .setMessage(name + "\n\nBisa dikembalikan dari Trash di Mac.")
                .setPositiveButton("Pindahkan", (d, w) -> {
                    JSONObject args = new JSONObject();
                    JSONArray paths = new JSONArray();
                    paths.put(path);
                    put(args, "paths", paths);
                    request("trash", args, (ok, json) -> {
                        toast(ok ? "Dipindahkan ke Trash" : json.optString("error", "Gagal."));
                        load(currentPath);
                    });
                })
                .setNegativeButton("Batal", null)
                .show();
    }

    // ---- downloads ----

    private void pickDownload(String path, String name) {
        pendingDownloadPath = path;
        pendingDownloadName = name;
        Intent intent = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType(mimeType(name));
        intent.putExtra(Intent.EXTRA_TITLE, name);
        host.startPicker(intent, REQUEST_DOWNLOAD);
    }

    private void startDownload(Uri uri) {
        String path = pendingDownloadPath, name = pendingDownloadName;
        pendingDownloadPath = null;
        if (path == null) return;
        OutputStream out;
        try {
            out = activity.getContentResolver().openOutputStream(uri, "w");
        } catch (IOException | SecurityException e) {
            out = null;
        }
        if (out == null) {
            toast("Tidak bisa menulis di tempat itu.");
            return;
        }
        int id = nextRequest.getAndIncrement();
        downloadRequests.put(id, new Download(name, uri, out));
        JSONObject args = new JSONObject();
        put(args, "op", "download");
        put(args, "path", path);
        host.sendRemote(Protocol.MSG_FILE_REQUEST, RemoteProtocol.encodeFileRequest(id, args.toString()));
    }

    /** Reader thread: one piece of a download; the data sits at payload[CHUNK_HEADER…]. */
    private void onDownloadChunk(byte[] payload) {
        final Download d = downloads.get(chunk.transferId);
        if (d == null || d.cancelled) return;
        if (chunk.offset != d.stored) {
            downloads.remove(d.transferId);
            closeQuietly(d.out);
            deleteDocument(d.uri);
            ui.post(() -> {
                hideTransferIfIdle();
                toast("Unduhan " + d.name + " terhenti: file di Mac berubah atau tidak bisa dibaca.");
            });
            return;
        }
        try {
            d.out.write(payload, RemoteProtocol.CHUNK_HEADER, chunk.dataLength);
        } catch (IOException e) {
            downloads.remove(d.transferId);
            closeQuietly(d.out);
            sendCancel(d.transferId);
            ui.post(() -> {
                hideTransferIfIdle();
                toast("Penyimpanan tablet penuh atau tidak bisa ditulis.");
            });
            return;
        }
        d.stored += chunk.dataLength;
        host.sendRemote(Protocol.MSG_FILE_ACK, RemoteProtocol.encodeAck(d.transferId, d.stored));
        final long stored = d.stored, size = d.size;
        if (!chunk.last) {
            ui.post(() -> showTransfer("Mengunduh " + d.name, size > 0 ? (int) (stored * 1000 / size) : 0));
            return;
        }
        downloads.remove(d.transferId);
        closeQuietly(d.out);
        ui.post(() -> {
            hideTransferIfIdle();
            downloadFinished(d);
        });
    }

    private void downloadFinished(final Download d) {
        new AlertDialog.Builder(activity)
                .setTitle("Tersimpan di tablet")
                .setMessage(d.name + " (" + Formatter.formatShortFileSize(activity, d.stored) + ")")
                .setPositiveButton("Buka", (dialog, w) -> {
                    Intent open = new Intent(Intent.ACTION_VIEW);
                    open.setDataAndType(d.uri, mimeType(d.name));
                    open.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
                    try {
                        host.startPicker(Intent.createChooser(open, d.name), 0);
                    } catch (RuntimeException e) {
                        toast("Tidak ada aplikasi di tablet untuk membuka file ini.");
                    }
                })
                .setNegativeButton("Tutup", null)
                .show();
    }

    // ---- uploads ----

    private void pickUpload() {
        Intent intent = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        intent.addCategory(Intent.CATEGORY_OPENABLE);
        intent.setType("*/*");
        intent.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        host.startPicker(intent, REQUEST_UPLOAD);
    }

    private void queueUploads(List<Uri> uris) {
        if (uris.isEmpty()) return;
        final String folder = currentPath;
        synchronized (uploadQueue) {
            uploadQueue.addAll(uris);
            if (uploader != null && uploader.isAlive()) return;
            uploader = new Thread(() -> runUploads(folder), "tabmon-upload");
            uploader.start();
        }
    }

    /** Upload thread: one file after another into `folder`. */
    private void runUploads(String folder) {
        int done = 0;
        while (true) {
            Uri uri;
            synchronized (uploadQueue) {
                if (uploadQueue.isEmpty()) {
                    uploader = null;
                    break;
                }
                uri = uploadQueue.remove(0);
            }
            String error = uploadOne(uri, folder);
            if (error == null) {
                done++;
            } else {
                final String message = error;
                ui.post(() -> toast(message));
            }
        }
        final int count = done;
        ui.post(() -> {
            hideTransferIfIdle();
            if (count > 0) toast(count + " file terunggah ke Mac");
            if (folder.equals(currentPath)) load(currentPath);
        });
    }

    /** Returns null on success, otherwise what to tell the user. */
    private String uploadOne(Uri uri, String folder) {
        String name = "file";
        long size = -1;
        try (Cursor cursor = activity.getContentResolver().query(uri,
                new String[] {OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                if (!cursor.isNull(0)) name = cursor.getString(0);
                if (!cursor.isNull(1)) size = cursor.getLong(1);
            }
        } catch (RuntimeException ignored) {
            // name and size stay unknown
        }
        File spool = null;
        InputStream in = null;
        try {
            if (size < 0) {
                // Size unknown (some providers): copy it here first; the Mac needs the size up front.
                spool = File.createTempFile("upload", null, activity.getCacheDir());
                try (InputStream src = activity.getContentResolver().openInputStream(uri);
                     OutputStream dst = new FileOutputStream(spool)) {
                    if (src == null) return "Tidak bisa membaca " + name;
                    copy(src, dst);
                }
                size = spool.length();
                in = new FileInputStream(spool);
            } else {
                in = activity.getContentResolver().openInputStream(uri);
            }
            if (in == null) return "Tidak bisa membaca " + name;
            return sendUpload(in, folder, name, size);
        } catch (IOException | SecurityException e) {
            return "Tidak bisa membaca " + name;
        } finally {
            closeQuietly(in);
            if (spool != null && !spool.delete()) spool.deleteOnExit();
        }
    }

    private String sendUpload(InputStream in, String folder, String name, long size) throws IOException {
        if (!connected || !allowed) return "Tidak tersambung ke Mac.";
        final Upload upload = new Upload(name, size);
        int requestId = nextRequest.getAndIncrement();
        uploadRequests.put(requestId, upload);
        try {
            JSONObject args = new JSONObject();
            put(args, "op", "upload");
            put(args, "path", folder);
            put(args, "name", name);
            put(args, "size", size);
            host.sendRemote(Protocol.MSG_FILE_REQUEST, RemoteProtocol.encodeFileRequest(requestId, args.toString()));
            synchronized (upload.lock) {
                long deadline = System.currentTimeMillis() + 20_000;
                while (!upload.answered && !upload.failed && connected) {
                    long left = deadline - System.currentTimeMillis();
                    if (left <= 0) return "Mac tidak menjawab.";
                    waitOn(upload.lock, left);
                }
                if (upload.failed) return upload.error;
                if (!connected) return "Koneksi terputus.";
            }
            final int transferId = upload.transferId;
            byte[] buffer = new byte[RemoteProtocol.CHUNK_DATA];
            long sent = 0;
            ui.post(() -> showTransfer("Mengunggah " + upload.finalName, 0));
            do {
                synchronized (upload.lock) {
                    while (!RemoteProtocol.windowHasRoom(sent, upload.acked) && !upload.failed && connected) {
                        waitOn(upload.lock, 1000);
                    }
                    if (upload.failed) return upload.error;
                    if (!connected) return "Koneksi terputus.";
                }
                int n = readFully(in, buffer, (int) Math.min(buffer.length, size - sent));
                boolean last = sent + n >= size;
                host.sendRemote(Protocol.MSG_FILE_CHUNK, RemoteProtocol.encodeChunk(transferId, sent, last, buffer, 0, n));
                sent += n;
                final long progress = sent;
                ui.post(() -> showTransfer("Mengunggah " + upload.finalName, size > 0 ? (int) (progress * 1000 / size) : 1000));
                if (n == 0 && !last) return "File berubah selama diunggah: " + name;
            } while (sent < size);
            synchronized (upload.lock) {
                long deadline = System.currentTimeMillis() + 30_000;
                while (!upload.done && !upload.failed && connected) {
                    long left = deadline - System.currentTimeMillis();
                    if (left <= 0) return "Mac tidak mengonfirmasi " + name;
                    waitOn(upload.lock, left);
                }
                if (upload.failed) return upload.error;
                if (!connected) return "Koneksi terputus.";
            }
            return null;
        } finally {
            uploadRequests.remove(requestId);
            uploads.values().remove(upload);
        }
    }

    private static void waitOn(Object lock, long ms) {
        try {
            lock.wait(Math.max(1, ms));
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private static int readFully(InputStream in, byte[] buffer, int count) throws IOException {
        int total = 0;
        while (total < count) {
            int n = in.read(buffer, total, count - total);
            if (n < 0) break;
            total += n;
        }
        return total;
    }

    private static void copy(InputStream in, OutputStream out) throws IOException {
        byte[] buffer = new byte[64 * 1024];
        int n;
        while ((n = in.read(buffer)) >= 0) out.write(buffer, 0, n);
    }

    // ---- transfer bar ----

    private void showTransfer(String label, int permille) {
        transferBar.setVisibility(View.VISIBLE);
        transferText.setText(label);
        transferProgress.setProgress(permille);
    }

    private void hideTransferIfIdle() {
        if (downloads.isEmpty() && downloadRequests.isEmpty() && uploadRequests.isEmpty()) {
            transferBar.setVisibility(View.GONE);
        }
    }

    private void cancelTransfers() {
        for (Download d : downloads.values()) {
            d.cancelled = true;
            sendCancel(d.transferId);
            closeQuietly(d.out);
            deleteDocument(d.uri);
        }
        downloads.clear();
        synchronized (uploadQueue) {
            uploadQueue.clear();
        }
        for (Upload u : uploadRequests.values()) {
            if (u.answered) sendCancel(u.transferId);
            synchronized (u.lock) {
                u.failed = true;
                u.error = "Dibatalkan";
                u.lock.notifyAll();
            }
        }
        transferBar.setVisibility(View.GONE);
    }

    private void failAllTransfers(String why) {
        boolean any = !downloads.isEmpty() || !uploadRequests.isEmpty() || !downloadRequests.isEmpty();
        for (Download d : downloads.values()) {
            closeQuietly(d.out);
            deleteDocument(d.uri);
        }
        for (Download d : downloadRequests.values()) {
            closeQuietly(d.out);
            deleteDocument(d.uri);
        }
        downloads.clear();
        downloadRequests.clear();
        for (Upload u : uploadRequests.values()) {
            synchronized (u.lock) {
                u.failed = true;
                u.error = why;
                u.lock.notifyAll();
            }
        }
        pending.clear();
        transferBar.setVisibility(View.GONE);
        if (any && showing) toast(why);
    }

    private void sendCancel(int transferId) {
        JSONObject args = new JSONObject();
        put(args, "transfer", transferId);
        request("cancel", args, null);
    }

    // ---- terminal ----

    private void maybeOpenTerminal() {
        if (terminalTabActive && allowed && connected && terminalId == 0 && !terminalOpening && !terminalExited
                && terminal.columns() > 0) {
            openTerminal(0);
        }
    }

    private void openTerminal(int id) {
        if (terminal.columns() == 0) return;
        terminalOpening = true;
        host.sendRemote(Protocol.MSG_TERMINAL_CONTROL, RemoteProtocol.encodeTerminalControl(
                id, RemoteProtocol.TERM_OPEN, terminal.columns(), terminal.rows()));
    }

    private void onTerminalControl(int id, int op, int a) {
        switch (op) {
            case RemoteProtocol.TERM_OPENED: {
                if (!terminalOpening && id != terminalId) {
                    // A shell this page did not ask for (a late answer): close it rather than leave it running.
                    host.sendRemote(Protocol.MSG_TERMINAL_CONTROL,
                            RemoteProtocol.encodeTerminalControl(id, RemoteProtocol.TERM_CLOSE, 0, 0));
                    return;
                }
                terminalOpening = false;
                terminalExited = false;
                boolean clear = id != terminalId || a == 1; // a fresh shell, or a replay follows
                // The id first: reset() reports the size at once, and with no shell yet that would ask
                // for a second one (two shells per tap, one of them never shown).
                terminalId = id;
                if (clear) terminal.reset();
                if (terminalTabActive && showing) terminal.showKeyboard();
                break;
            }
            case RemoteProtocol.TERM_EXITED:
                if (id != terminalId) return;
                terminalId = 0;
                terminalExited = true;
                terminal.appendLocal("\r\n\u001b[2m[shell selesai, kode " + a + "] Ketuk \"Shell baru\" untuk memulai lagi.\u001b[0m\r\n");
                break;
            case RemoteProtocol.TERM_REFUSED:
                terminalOpening = false;
                if (terminalId != 0 && id == terminalId) {
                    terminalId = 0; // the old shell is gone: start a fresh one
                    maybeOpenTerminal();
                } else {
                    terminal.appendLocal("\r\n[Mac menolak membuka terminal]\r\n");
                    terminalExited = true;
                }
                break;
            default:
                break;
        }
    }

    private void sendTerminalBytes(byte[] data, int offset, int count) {
        if (terminalId == 0) return;
        int at = offset, end = offset + count;
        while (at < end) {
            int n = Math.min(RemoteProtocol.TERMINAL_DATA_MAX, end - at);
            host.sendRemote(Protocol.MSG_TERMINAL_DATA, RemoteProtocol.encodeTerminalData(terminalId, data, at, n));
            at += n;
        }
    }

    private void newShell() {
        if (terminalId != 0) {
            host.sendRemote(Protocol.MSG_TERMINAL_CONTROL,
                    RemoteProtocol.encodeTerminalControl(terminalId, RemoteProtocol.TERM_CLOSE, 0, 0));
        }
        terminalId = 0;
        terminalExited = false;
        terminalOpening = false;
        terminal.reset(); // reports the size, which asks for the new shell
        maybeOpenTerminal(); // in case the view has no size yet to report
    }

    private View buildExtraKeys(Context c) {
        HorizontalScrollView scroll = new HorizontalScrollView(c);
        scroll.setBackgroundColor(BAR);
        LinearLayout row = new LinearLayout(c);
        row.setOrientation(LinearLayout.HORIZONTAL);
        scroll.addView(row);
        addKey(row, "ESC", () -> terminal.send("\u001b"));
        addKey(row, "TAB", () -> terminal.send("\t"));
        Button ctrl = addKey(row, "CTRL", terminal::toggleCtrl);
        Button alt = addKey(row, "ALT", terminal::toggleAlt);
        latchButtons.add(ctrl);
        latchButtons.add(alt);
        addKey(row, "←", () -> terminal.sendKey(KeyEvent.KEYCODE_DPAD_LEFT));
        addKey(row, "↓", () -> terminal.sendKey(KeyEvent.KEYCODE_DPAD_DOWN));
        addKey(row, "↑", () -> terminal.sendKey(KeyEvent.KEYCODE_DPAD_UP));
        addKey(row, "→", () -> terminal.sendKey(KeyEvent.KEYCODE_DPAD_RIGHT));
        addKey(row, "HOME", () -> terminal.sendKey(KeyEvent.KEYCODE_MOVE_HOME));
        addKey(row, "END", () -> terminal.sendKey(KeyEvent.KEYCODE_MOVE_END));
        addKey(row, "PGUP", () -> terminal.sendKey(KeyEvent.KEYCODE_PAGE_UP));
        addKey(row, "PGDN", () -> terminal.sendKey(KeyEvent.KEYCODE_PAGE_DOWN));
        addKey(row, "^C", () -> terminal.send("\u0003"));
        for (String s : new String[] {"|", "~", "/", "-", "_", "$", "*", "&", ">"}) {
            addKey(row, s, () -> terminal.send(s));
        }
        addKey(row, "Tempel", () -> {
            ClipboardManager clipboard = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = clipboard != null ? clipboard.getPrimaryClip() : null;
            if (clip != null && clip.getItemCount() > 0) {
                CharSequence text = clip.getItemAt(0).coerceToText(activity);
                if (text != null) terminal.paste(text.toString());
            }
        });
        addKey(row, "Salin layar", () -> {
            ClipboardManager clipboard = (ClipboardManager) activity.getSystemService(Context.CLIPBOARD_SERVICE);
            if (clipboard != null) clipboard.setPrimaryClip(ClipData.newPlainText("Terminal Mac", terminal.screenText()));
            toast("Isi layar terminal disalin");
        });
        addKey(row, "A−", () -> terminal.setTextSizeSp(Math.max(8, terminal.textSizeSp() - 1)));
        addKey(row, "A+", () -> terminal.setTextSizeSp(Math.min(28, terminal.textSizeSp() + 1)));
        addKey(row, "⌨", terminal::showKeyboard);
        addKey(row, "Shell baru", this::newShell);
        return scroll;
    }

    private Button addKey(LinearLayout row, String label, Runnable action) {
        Button key = button(label);
        key.setMinWidth(dp(52));
        key.setOnClickListener(v -> action.run());
        row.addView(key);
        return key;
    }

    private void refreshLatches() {
        latchButtons.get(0).setTextColor(terminal.isCtrlLatched() ? ACCENT : TEXT);
        latchButtons.get(1).setTextColor(terminal.isAltLatched() ? ACCENT : TEXT);
    }

    // ---- activity results ----

    void onActivityResult(int requestCode, int resultCode, Intent data) {
        if (resultCode != Activity.RESULT_OK || data == null) {
            if (requestCode == REQUEST_DOWNLOAD) pendingDownloadPath = null;
            return;
        }
        if (requestCode == REQUEST_DOWNLOAD && data.getData() != null) {
            startDownload(data.getData());
        } else if (requestCode == REQUEST_UPLOAD) {
            List<Uri> uris = new ArrayList<>();
            ClipData clip = data.getClipData();
            if (clip != null) {
                for (int i = 0; i < clip.getItemCount(); i++) uris.add(clip.getItemAt(i).getUri());
            } else if (data.getData() != null) {
                uris.add(data.getData());
            }
            queueUploads(uris);
        }
    }

    // ---- helpers ----

    private final class EntryAdapter extends BaseAdapter {
        private List<Entry> entries = new ArrayList<>();

        void set(List<Entry> list) {
            entries = list;
            notifyDataSetChanged();
        }

        Entry get(int position) {
            return entries.get(position);
        }

        @Override
        public int getCount() {
            return entries.size();
        }

        @Override
        public Object getItem(int position) {
            return entries.get(position);
        }

        @Override
        public long getItemId(int position) {
            return position;
        }

        @Override
        public View getView(int position, View convertView, ViewGroup parent) {
            LinearLayout row;
            TextView icon, name, detail;
            if (convertView instanceof LinearLayout) {
                row = (LinearLayout) convertView;
                icon = (TextView) row.getChildAt(0);
                LinearLayout texts = (LinearLayout) row.getChildAt(1);
                name = (TextView) texts.getChildAt(0);
                detail = (TextView) texts.getChildAt(1);
            } else {
                Context c = parent.getContext();
                row = new LinearLayout(c);
                row.setOrientation(LinearLayout.HORIZONTAL);
                row.setGravity(Gravity.CENTER_VERTICAL);
                row.setPadding(dp(16), dp(8), dp(16), dp(8));
                icon = text("", 22, TEXT);
                icon.setMinWidth(dp(40));
                row.addView(icon);
                LinearLayout texts = new LinearLayout(c);
                texts.setOrientation(LinearLayout.VERTICAL);
                name = text("", 16, TEXT);
                name.setSingleLine(true);
                name.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
                detail = text("", 12, DIM);
                texts.addView(name);
                texts.addView(detail);
                row.addView(texts, new LinearLayout.LayoutParams(0, -2, 1f));
            }
            Entry e = entries.get(position);
            icon.setText(e.dir ? "📁" : iconFor(e.name));
            name.setText(e.name);
            String when = e.mtime > 0
                    ? DateFormat.getMediumDateFormat(activity).format(new Date(e.mtime)) + " "
                            + DateFormat.getTimeFormat(activity).format(new Date(e.mtime))
                    : "";
            detail.setText(e.dir ? when : Formatter.formatShortFileSize(activity, e.size) + "  ·  " + when);
            return row;
        }
    }

    private static String iconFor(String name) {
        String ext = extension(name);
        switch (ext) {
            case "png": case "jpg": case "jpeg": case "gif": case "heic": case "webp":
                return "🖼";
            case "mp4": case "mov": case "mkv": case "avi":
                return "🎞";
            case "mp3": case "m4a": case "wav": case "aac": case "flac":
                return "🎵";
            case "pdf":
                return "📕";
            case "zip": case "tar": case "gz": case "dmg": case "rar": case "7z":
                return "📦";
            default:
                return "📄";
        }
    }

    private static String extension(String name) {
        int dot = name.lastIndexOf('.');
        return dot > 0 ? name.substring(dot + 1).toLowerCase(java.util.Locale.ROOT) : "";
    }

    private static String mimeType(String name) {
        String mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension(name));
        return mime != null ? mime : "application/octet-stream";
    }

    private void deleteDocument(Uri uri) {
        try {
            DocumentsContract.deleteDocument(activity.getContentResolver(), uri);
        } catch (Exception ignored) {
            // a partial file the provider would not delete: left for the user
        }
    }

    private static void closeQuietly(java.io.Closeable c) {
        if (c == null) return;
        try {
            c.close();
        } catch (IOException ignored) {
            // nothing more to do
        }
    }

    private static JSONObject parse(String json) {
        try {
            return new JSONObject(json);
        } catch (JSONException e) {
            return new JSONObject();
        }
    }

    private static void put(JSONObject o, String key, Object value) {
        try {
            o.put(key, value);
        } catch (JSONException ignored) {
            // only for NaN numbers
        }
    }

    private void toast(String message) {
        Toast.makeText(activity, message, Toast.LENGTH_LONG).show();
    }

    private TextView text(String s, float sp, int color) {
        TextView t = new TextView(activity);
        t.setText(s);
        t.setTextSize(TypedValue.COMPLEX_UNIT_SP, sp);
        t.setTextColor(color);
        return t;
    }

    private Button button(String label) {
        Button b = new Button(activity, null, android.R.attr.borderlessButtonStyle);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextColor(TEXT);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        return b;
    }

    private int dp(int v) {
        return Math.round(v * activity.getResources().getDisplayMetrics().density);
    }
}
