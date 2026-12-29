package com.revdesk.client;

import android.app.AlertDialog;
import android.content.Context;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;

import com.termux.terminal.TerminalColors;
import com.termux.terminal.TextStyle;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;

/**
 * The Terminal page's windows and split panes, as in iTerm2: every pane is a RemoteTerminalView on
 * its own login shell on the Mac.
 *
 * Shells are asked for one at a time. The Mac answers in order, so an answer belongs to the pane
 * that asked, whether it re-attaches after a dropped connection or starts a new shell. Once the
 * re-attaches are through, and before any new shell, the Mac hears which shells the tablet holds
 * and ends the rest. A Mac without split support (no "terminals" in its status) gets one pane, as
 * before.
 *
 * UI thread only.
 */
final class TerminalWorkspace {
    interface Host {
        void sendRemote(int type, byte[] payload);

        /** Link up and access allowed: shells may be re-attached, even with the page out of sight. */
        boolean mayTalk();

        /** New shells start only while the Terminal tab is the chosen one (and mayTalk). */
        boolean mayStartShells();

        /** The page is up on the Terminal tab: focus and the keyboard follow the active pane. */
        boolean terminalShowing();

        /** The active pane changed, or its Ctrl / Alt latch did. */
        void onActivePaneChanged();

        void toast(String message);
    }

    private static final int TEXT = 0xFFECEFF1;
    private static final int DIM = 0xFF90A4AE;
    private static final int ACCENT = 0xFF4DB6AC;
    private static final int BAR = 0xFF1B2329;
    private static final int BG = 0xFF101418;
    private static final int INACTIVE = 0xFF2E3B43;
    private static final int TAB_TITLE_MAX = 24;

    private final Context context;
    private final Host host;
    final LinearLayout view;
    private final HorizontalScrollView tabScroll;
    private final LinearLayout tabs;
    private final FrameLayout windowHost;
    private TerminalLayout layout = new TerminalLayout();
    private final Map<Integer, Pane> panes = new LinkedHashMap<>();
    /** Panes waiting for a shell (a new one, or re-attaching after a drop), in the order they asked. */
    private final ArrayDeque<Pane> openQueue = new ArrayDeque<>();
    /** The pane whose open the Mac is answering: the next answer is for it. */
    private Pane inFlight;
    /** Tell the Mac which shells are ours once the re-attaches are through (once per connection). */
    private boolean keepPending;
    /** Shells the Mac lets one tablet hold; 1 for a Mac without split support. */
    private int maxShells = 1;
    private float textSizeSp = 14;
    /** Views are being moved between layouts: focus changes then are not the user's. */
    private boolean rebuilding;
    /** The window and window count the tab strip last scrolled for, so a title change leaves it be. */
    private int scrolledWindow = -1;
    private int scrolledCount = -1;
    /** The strip brings the window in sight into view once its new tabs are laid out. */
    private boolean scrollPending;
    /** The Mac's colours in use, as it sent them ("" for the built-in ones). */
    private String themeKey = "";

    private final class Pane {
        final int id;
        final RemoteTerminalView terminal;
        final FrameLayout frame;
        int shellId;
        boolean exited;
        /** Closed by the user while its shell was on the way: that shell is ended when it comes. */
        boolean closed;
        String title = "";

        Pane(int id) {
            this.id = id;
            terminal = new RemoteTerminalView(context);
            frame = new FrameLayout(context);
        }
    }

    TerminalWorkspace(Context context, Host host) {
        this.context = context;
        this.host = host;
        view = new LinearLayout(context);
        view.setOrientation(LinearLayout.VERTICAL);

        // Window tabs on the left, pane actions on the right.
        LinearLayout bar = new LinearLayout(context);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.setBackgroundColor(BG);
        tabScroll = new HorizontalScrollView(context);
        tabScroll.setHorizontalScrollBarEnabled(false);
        tabs = new LinearLayout(context);
        tabs.setOrientation(LinearLayout.HORIZONTAL);
        tabScroll.addView(tabs);
        tabs.addOnLayoutChangeListener((v, l, t, r, b, oldL, oldT, oldR, oldB) -> {
            if (scrollPending) tabScroll.post(this::scrollToActiveTab);
        });
        bar.addView(tabScroll, new LinearLayout.LayoutParams(0, -2, 1f));
        bar.addView(button("Split Right", v -> split(true)));
        bar.addView(button("Split Down", v -> split(false)));
        bar.addView(button("Close Pane", v -> closeActivePane()));
        view.addView(bar, new LinearLayout.LayoutParams(-1, -2));

        windowHost = new FrameLayout(context);
        view.addView(windowHost, new LinearLayout.LayoutParams(-1, 0, 1f));
        createPane(layout.addWindow());
        showActiveWindow();
    }

    // ---- for RemotePanel ----

    /** The pane the keyboard and the extra-key row work on. */
    RemoteTerminalView active() {
        return activePane().terminal;
    }

    /** The Terminal tab came into sight: shells may start, and the active pane takes the keyboard. */
    void onShown() {
        pump();
        active().showKeyboard();
    }

    void setTextSizeSp(float sp) {
        textSizeSp = sp;
        for (Pane p : panes.values()) p.terminal.setTextSizeSp(sp);
    }

    float textSizeSp() {
        return textSizeSp;
    }

    /**
     * The Mac's terminal colours (iTerm2's) for every pane, as Termux colour properties ("foreground",
     * "background", "cursor", "color0" …); empty for the built-in ones. The same theme again (each
     * reconnect brings it) changes nothing, so colours a program set itself stay.
     */
    void setTheme(Properties colors, String key) {
        if (key.equals(themeKey)) return;
        themeKey = key;
        TerminalColors.COLOR_SCHEME.updateWith(colors);
        for (Pane p : panes.values()) p.terminal.onColorsChanged();
        refreshBorders();
    }

    /**"Shell new": the active pane's shell ends and a fresh one starts in its place. */
    void restartActive() {
        restart(activePane());
    }

    /** A new connection is up: nothing is in flight on it, so answers from now on are for what we ask next. */
    void onConnected() {
        inFlight = null;
        openQueue.clear();
        keepPending = false;
    }

    /** MSG_REMOTE_STATUS: after (re)connecting, or when the Mac's switch changed. */
    void onStatus(boolean allowed, int terminals) {
        maxShells = Math.max(1, terminals);
        openQueue.clear();
        if (!allowed) return;
        if (!splitCapable() && panes.size() > 1) keepOnlyActivePane();
        // Every shell re-attaches (the window in sight first), then panes without one get a new shell.
        List<Pane> order = panesActiveWindowFirst();
        for (Pane p : order) {
            if (p.shellId != 0 && p != inFlight) openQueue.add(p);
        }
        for (Pane p : order) {
            if (p.shellId == 0 && !p.exited && p != inFlight) openQueue.add(p);
        }
        keepPending = splitCapable();
        pump();
    }

    /** The user ended the session: every pane goes (the Mac ends the shells after a while, or at the next keep). */
    void reset() {
        inFlight = null;
        openQueue.clear();
        keepPending = false;
        for (Pane p : panes.values()) {
            p.closed = true;
            detach(p.frame);
        }
        panes.clear();
        layout = new TerminalLayout();
        createPane(layout.addWindow());
        showActiveWindow();
    }

    void onData(int shellId, byte[] data) {
        Pane p = paneForShell(shellId);
        if (p != null) p.terminal.append(data, data.length);
    }

    void onControl(int shellId, int op, int a) {
        switch (op) {
            case RemoteProtocol.TERM_OPENED:
                onOpened(shellId, a == 1);
                break;
            case RemoteProtocol.TERM_EXITED:
                onExited(shellId, a);
                break;
            case RemoteProtocol.TERM_REFUSED:
                onRefused();
                break;
            default:
                break;
        }
    }

    // ---- shells ----

    private boolean splitCapable() {
        return maxShells > 1;
    }

    private void requestOpen(Pane p) {
        if (p != inFlight && !openQueue.contains(p)) openQueue.add(p);
        pump();
    }

    /**
     * Sends the next open, one at a time, so each answer belongs to the pane that asked. Shells the
     * panes hold re-attach first; then the keep ends the Mac's other shells (an earlier run of the app
     * may have left up to its limit), and only then do new shells count against that limit.
     */
    private void pump() {
        if (inFlight != null || !host.mayTalk()) return;
        Pane next = nextToOpen(true);
        if (next == null) {
            sendKeepIfDue();
            next = nextToOpen(false);
        }
        if (next == null) return;
        openQueue.remove(next);
        inFlight = next;
        host.sendRemote(Protocol.MSG_TERMINAL_CONTROL, RemoteProtocol.encodeTerminalOpen(next.shellId,
                next.terminal.columns(), next.terminal.rows(), splitCapable() ? RemoteProtocol.TERM_FLAG_KEEP_OTHERS : 0));
    }

    /** The first queued pane that may ask now, among those re-attaching to their shell or those wanting a new one. */
    private Pane nextToOpen(boolean reattach) {
        for (Pane p : openQueue) {
            if ((p.shellId != 0) != reattach) continue;
            if (p.terminal.columns() == 0) continue; // its size comes first (onPaneSize asks again)
            if (!reattach && !host.mayStartShells()) continue;
            return p;
        }
        return null;
    }

    /** Once nothing is on the way and every shell re-attached: the Mac ends the shells no pane holds. */
    private void sendKeepIfDue() {
        if (!keepPending || inFlight != null) return;
        for (Pane p : openQueue) {
            if (p.shellId != 0) return;
        }
        keepPending = false;
        List<Integer> held = new ArrayList<>();
        for (Pane p : panes.values()) {
            if (p.shellId != 0) held.add(p.shellId);
        }
        int[] ids = new int[held.size()];
        for (int i = 0; i < ids.length; i++) ids[i] = held.get(i);
        host.sendRemote(Protocol.MSG_TERMINAL_CONTROL, RemoteProtocol.encodeTerminalKeep(ids));
    }

    private void onOpened(int shellId, boolean reattached) {
        Pane p = inFlight;
        inFlight = null;
        if (p == null || p.closed) {
            // Not asked for (a late answer), or its pane was closed meanwhile: end it rather than leave it running.
            sendClose(shellId);
        } else {
            boolean same = reattached && shellId == p.shellId;
            // The id first: reset() reports the size, and a pane without a shell would ask for another one.
            p.shellId = shellId;
            p.exited = false;
            if (!same) p.title = "";
            p.terminal.reset(); // a fresh shell starts clean; a re-attached one replays its recent output next
            if (p == activePane() && host.terminalShowing()) p.terminal.showKeyboard();
            refreshTabs();
        }
        pump();
    }

    private void onExited(int shellId, int code) {
        Pane p = paneForShell(shellId);
        if (p == null) return;
        p.shellId = 0;
        if (panes.size() > 1) {
            removePane(p); // as in iTerm2: the pane goes with its shell
            return;
        }
        p.exited = true;
        p.terminal.appendLocal("\r\n\u001b[2m[shell exited with code " + code + "] Tap \"New Shell\" to start again.\u001b[0m\r\n");
    }

    private void onRefused() {
        Pane p = inFlight;
        inFlight = null;
        if (p != null && !p.closed) {
            if (p.shellId != 0) {
                p.shellId = 0; // its old shell is gone: try a fresh one
                openQueue.addFirst(p);
            } else {
                p.exited = true;
                p.terminal.appendLocal("\r\n[The Mac refused to open a terminal]\r\n");
            }
        }
        pump();
    }

    private void onPaneSize(Pane p, int columns, int rows) {
        if (p.shellId != 0) {
            host.sendRemote(Protocol.MSG_TERMINAL_CONTROL,
                    RemoteProtocol.encodeTerminalControl(p.shellId, RemoteProtocol.TERM_RESIZE, columns, rows));
        } else if (!p.exited && !p.closed) {
            requestOpen(p); // its first size: now it can ask for a shell
        }
    }

    private void sendInput(Pane p, byte[] data, int offset, int count) {
        if (p.shellId == 0) return;
        int at = offset;
        int end = offset + count;
        while (at < end) {
            int n = Math.min(RemoteProtocol.TERMINAL_DATA_MAX, end - at);
            host.sendRemote(Protocol.MSG_TERMINAL_DATA, RemoteProtocol.encodeTerminalData(p.shellId, data, at, n));
            at += n;
        }
    }

    private void sendClose(int shellId) {
        if (shellId == 0) return;
        // Lost if the link is down: the keep after reconnecting ends that shell instead.
        host.sendRemote(Protocol.MSG_TERMINAL_CONTROL,
                RemoteProtocol.encodeTerminalControl(shellId, RemoteProtocol.TERM_CLOSE, 0, 0));
    }

    private void restart(Pane p) {
        if (p == inFlight) return; // a shell is already on its way to this pane
        sendClose(p.shellId);
        p.shellId = 0;
        p.exited = false;
        p.title = "";
        p.terminal.reset(); // reports the size, which asks for the new shell
        requestOpen(p);     // in case the view has no size yet to report
        refreshTabs();
    }

    // ---- windows and panes ----

    private void split(boolean sideBySide) {
        if (!roomForAnotherShell()) return;
        Pane active = activePane();
        int size = sideBySide ? active.frame.getWidth() : active.frame.getHeight();
        if (size < 2 * dp(sideBySide ? 160 : 96)) {
            host.toast("This pane is too small to split again.");
            return;
        }
        createPane(layout.split(active.id, sideBySide));
        showActiveWindow(); // the new pane gets its size, then asks for a shell
    }

    private void newWindow() {
        if (!roomForAnotherShell()) return;
        createPane(layout.addWindow());
        showActiveWindow();
    }

    private boolean roomForAnotherShell() {
        if (!splitCapable()) {
            host.toast("Update RevDesk on the Mac to use split panes and terminal windows.");
            return false;
        }
        if (panes.size() >= maxShells) {
            host.toast("Already at " + maxShells + " terminals, the limit set by the Mac. Close a terminal first.");
            return false;
        }
        return true;
    }

    /** "Close Pane" (⌘W): the pane and its shell go; the last one restarts instead of leaving an empty page. */
    private void closeActivePane() {
        Pane p = activePane();
        if (panes.size() == 1) {
            restart(p);
            return;
        }
        sendClose(p.shellId);
        p.shellId = 0;
        removePane(p);
    }

    private void askCloseWindow(int index) {
        List<Integer> ids = layout.panes(index);
        new AlertDialog.Builder(context)
                .setTitle("Close Window " + (index + 1) + "?")
                .setMessage(ids.size() == 1 ? "This will close the shells in this window."
                        : ids.size() + " shells in this window will close.")
                .setPositiveButton("Close", (d, w) -> closeWindow(index))
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void closeWindow(int index) {
        if (index >= layout.windowCount()) return;
        boolean inSight = index == layout.activeWindow();
        for (int id : layout.panes(index)) {
            Pane p = panes.remove(id);
            if (p == null) continue;
            sendClose(p.shellId);
            p.shellId = 0;
            p.closed = true;
            openQueue.remove(p);
            layout.remove(id);
            detach(p.frame);
        }
        if (layout.windowCount() == 0) createPane(layout.addWindow());
        if (inSight) {
            showActiveWindow();
        } else {
            refreshTabs();
        }
    }

    private void removePane(Pane p) {
        // A pane in another window going leaves the one in sight as it is (no focus or keyboard upset).
        boolean inSight = layout.windowOf(p.id) == layout.activeWindow();
        p.closed = true;
        openQueue.remove(p);
        panes.remove(p.id);
        layout.remove(p.id);
        detach(p.frame);
        if (layout.windowCount() == 0) createPane(layout.addWindow()); // never an empty page
        if (inSight) {
            showActiveWindow();
        } else {
            refreshTabs();
        }
    }

    /** A Mac without split support: the active pane stays, the others go (their shells with them). */
    private void keepOnlyActivePane() {
        Pane keep = activePane();
        for (Pane p : new ArrayList<>(panes.values())) {
            if (p == keep) continue;
            sendClose(p.shellId);
            p.shellId = 0;
            p.closed = true;
            openQueue.remove(p);
            panes.remove(p.id);
            layout.remove(p.id);
            detach(p.frame);
        }
        showActiveWindow();
    }

    private void showWindow(int index) {
        layout.activateWindow(index);
        showActiveWindow();
    }

    private void cycleWindow(int delta) {
        int n = layout.windowCount();
        showWindow(((layout.activeWindow() + delta) % n + n) % n);
    }

    private void cyclePane(int delta) {
        Pane p = panes.get(layout.neighbour(delta));
        if (p != null) focus(p);
    }

    private void focus(Pane p) {
        activate(p);
        if (host.terminalShowing()) p.terminal.requestFocus();
    }

    private void activate(Pane p) {
        if (p.closed || !panes.containsKey(p.id)) return;
        boolean otherWindow = layout.windowOf(p.id) != layout.activeWindow();
        if (!otherWindow && layout.activePane() == p.id) return;
        layout.activate(p.id);
        if (otherWindow) {
            showActiveWindow();
        } else {
            refreshBorders();
            refreshTabs();
            host.onActivePaneChanged();
        }
    }

    /** Puts the active window's panes on the page, in its split tree, and focuses its active pane. */
    private void showActiveWindow() {
        rebuilding = true;
        windowHost.removeAllViews();
        for (Pane p : panes.values()) detach(p.frame);
        windowHost.addView(build(layout.window(layout.activeWindow()).root), new FrameLayout.LayoutParams(-1, -1));
        rebuilding = false;
        refreshBorders();
        refreshTabs();
        if (host.terminalShowing()) active().requestFocus();
        host.onActivePaneChanged();
    }

    private View build(TerminalLayout.Node node) {
        if (node.isPane()) return panes.get(node.pane).frame;
        SplitLayout split = new SplitLayout(context, node.sideBySide, node.ratio, INACTIVE, ACCENT);
        split.setListener(r -> node.ratio = r);
        split.addView(build(node.first));
        split.addView(build(node.second));
        return split;
    }

    private Pane createPane(int id) {
        final Pane p = new Pane(id);
        RemoteTerminalView t = p.terminal;
        t.setTextSizeSp(textSizeSp);
        t.setHost(new RemoteTerminalView.Host() {
            @Override
            public void sendBytes(byte[] data, int offset, int count) {
                sendInput(p, data, offset, count);
            }

            @Override
            public void onTerminalSize(int columns, int rows) {
                onPaneSize(p, columns, rows);
            }
        });
        t.setLatchListener(() -> {
            if (p == activePane()) host.onActivePaneChanged();
        });
        t.setTitleListener(title -> {
            p.title = title;
            refreshTabs();
        });
        t.setShortcuts(this::onShortcut);
        t.setOnFocusChangeListener((v, hasFocus) -> {
            if (hasFocus && !rebuilding) activate(p);
        });
        int border = dp(2);
        p.frame.setPadding(border, border, border, border);
        p.frame.addView(t, new FrameLayout.LayoutParams(-1, -1));
        panes.put(id, p);
        return p;
    }

    /**
     * Shortcuts as in iTerm2, with ⌘ or Ctrl+Alt: D split right, ⇧D split down, T new window,
     * W close pane, [ ] panes, ⇧[ ⇧] and 1–9 windows.
     */
    private boolean onShortcut(int keyCode, boolean shift) {
        switch (keyCode) {
            case KeyEvent.KEYCODE_D:
                split(!shift);
                return true;
            case KeyEvent.KEYCODE_T:
                newWindow();
                return true;
            case KeyEvent.KEYCODE_W:
                closeActivePane();
                return true;
            case KeyEvent.KEYCODE_LEFT_BRACKET:
                if (shift) cycleWindow(-1); else cyclePane(-1);
                return true;
            case KeyEvent.KEYCODE_RIGHT_BRACKET:
                if (shift) cycleWindow(1); else cyclePane(1);
                return true;
            default:
                if (keyCode >= KeyEvent.KEYCODE_1 && keyCode <= KeyEvent.KEYCODE_9) {
                    int index = keyCode - KeyEvent.KEYCODE_1;
                    if (index < layout.windowCount()) showWindow(index);
                    return true;
                }
                return false;
        }
    }

    // ---- drawing the bar and the borders ----

    private void refreshBorders() {
        boolean several = layout.panes(layout.activeWindow()).size() > 1;
        int activeId = layout.activePane();
        // One pane: no border, its edge in the terminal's own background.
        int background = TerminalColors.COLOR_SCHEME.mDefaultColors[TextStyle.COLOR_INDEX_BACKGROUND];
        for (Pane p : panes.values()) {
            p.frame.setBackgroundColor(!several ? background : p.id == activeId ? ACCENT : INACTIVE);
        }
    }

    private void refreshTabs() {
        tabs.removeAllViews();
        for (int i = 0; i < layout.windowCount(); i++) {
            final int index = i;
            Button tab = button(tabLabel(i), v -> showWindow(index));
            tab.setOnLongClickListener(v -> {
                askCloseWindow(index);
                return true;
            });
            boolean current = i == layout.activeWindow();
            tab.setTextColor(current ? ACCENT : DIM);
            if (current) tab.setBackgroundColor(BAR);
            tabs.addView(tab);
        }
        Button add = button("+", v -> newWindow());
        add.setContentDescription("New Terminal Window");
        add.setMinWidth(dp(48));
        tabs.addView(add);
        if (layout.activeWindow() != scrolledWindow || layout.windowCount() != scrolledCount) {
            scrolledWindow = layout.activeWindow();
            scrolledCount = layout.windowCount();
            scrollPending = true; // done after the next layout of the strip
        }
    }

    /** With more windows than fit, the strip follows the window in sight (and "+" after the last one). */
    private void scrollToActiveTab() {
        if (!scrollPending || tabs.isLayoutRequested()) return; // tabs were redrawn since: their layout comes back here
        scrollPending = false;
        int window = layout.activeWindow();
        View first = tabs.getChildAt(window);
        View last = window == layout.windowCount() - 1 ? tabs.getChildAt(tabs.getChildCount() - 1) : first;
        if (first == null || last == null) return;
        int x = tabScroll.getScrollX();
        int width = tabScroll.getWidth();
        if (first.getLeft() < x) {
            tabScroll.smoothScrollTo(first.getLeft(), 0);
        } else if (last.getRight() > x + width) {
            tabScroll.smoothScrollTo(last.getRight() - width, 0);
        }
    }

    private String tabLabel(int window) {
        Pane p = panes.get(layout.window(window).activePane);
        String title = p != null ? TerminalLayout.tabTitle(p.title) : "";
        if (title.isEmpty()) title = "Shell";
        if (title.length() > TAB_TITLE_MAX) title = "…" + title.substring(title.length() - TAB_TITLE_MAX + 1);
        int count = layout.panes(window).size();
        return (window + 1) + "  " + title + (count > 1 ? "  ·" + count : "");
    }

    // ---- helpers ----

    private Pane activePane() {
        return panes.get(layout.activePane());
    }

    private Pane paneForShell(int shellId) {
        if (shellId == 0) return null;
        for (Pane p : panes.values()) {
            if (p.shellId == shellId) return p;
        }
        return null;
    }

    private List<Pane> panesActiveWindowFirst() {
        List<Pane> out = new ArrayList<>();
        int active = layout.activeWindow();
        for (int id : layout.panes(active)) out.add(panes.get(id));
        for (int w = 0; w < layout.windowCount(); w++) {
            if (w == active) continue;
            for (int id : layout.panes(w)) out.add(panes.get(id));
        }
        return out;
    }

    private static void detach(View v) {
        ViewGroup parent = (ViewGroup) v.getParent();
        if (parent != null) parent.removeView(v);
    }

    private Button button(String label, View.OnClickListener onClick) {
        Button b = new Button(context, null, android.R.attr.borderlessButtonStyle);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextColor(TEXT);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        b.setOnClickListener(onClick);
        return b;
    }

    private int dp(int v) {
        return Math.round(v * context.getResources().getDisplayMetrics().density);
    }
}
