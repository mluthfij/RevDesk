package com.revdesk.client;

import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Typeface;
import android.os.Build;
import android.text.Editable;
import android.text.InputType;
import android.util.Log;
import android.view.GestureDetector;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputMethodManager;

import com.termux.terminal.KeyHandler;
import com.termux.terminal.TerminalColors;
import com.termux.terminal.TerminalEmulator;
import com.termux.terminal.TerminalOutput;
import com.termux.terminal.TerminalSession;
import com.termux.terminal.TerminalSessionClient;
import com.termux.terminal.TextStyle;
import com.termux.view.TerminalRenderer;

import java.nio.charset.StandardCharsets;

/**
 * The tablet's window onto a shell running on the Mac: Termux's terminal emulator draws what the
 * shell prints, and keys typed here (soft keyboard, Bluetooth keyboard, the extra-key row) go back
 * as bytes. Dragging scrolls through what has scrolled off; in full-screen programs (vim, less,
 * htop) it sends arrow keys instead. All methods run on the UI thread.
 */
public final class RemoteTerminalView extends View {
    /** Where the typed bytes go, and who learns the terminal's size. */
    public interface Host {
        void sendBytes(byte[] data, int offset, int count);

        void onTerminalSize(int columns, int rows);
    }

    /** The shell set the window title (OSC 0/1/2), e.g. "user@host:folder" or the running command. */
    public interface TitleListener {
        void onTitle(String title);
    }

    /**
     * ⌘ + key (as in iTerm2) or Ctrl+Alt + key from a hardware keyboard, for the page's windows and
     * panes. Returns true if used; any other chord goes on to the shell.
     */
    public interface Shortcuts {
        boolean onShortcut(int keyCode, boolean shift);
    }

    private static final String TAG = "RevDeskTerm";
    private static final int TRANSCRIPT_ROWS = 3000;

    private Host host;
    private TerminalEmulator emulator;
    private TerminalRenderer renderer;
    private int textSizePx;
    /** 0 shows the live screen; negative rows look back into the scrolled-off transcript. */
    private int topRow;
    private float scrollRemainder;
    private boolean ctrlLatched;
    private boolean altLatched;
    private Runnable latchListener;
    private TitleListener titleListener;
    private Shortcuts shortcuts;
    private final GestureDetector gestures;

    public RemoteTerminalView(Context context) {
        super(context);
        setFocusable(true);
        setFocusableInTouchMode(true);
        // Focus moved from a hardware keyboard (⌘[ and the like) would grey the whole pane with
        // Android's default focus highlight; the pane's border already shows which one has focus.
        if (Build.VERSION.SDK_INT >= 26) setDefaultFocusHighlightEnabled(false);
        textSizePx = Math.round(spToPx(14));
        renderer = new TerminalRenderer(textSizePx, Typeface.MONOSPACE);
        gestures = new GestureDetector(context, new GestureDetector.SimpleOnGestureListener() {
            @Override
            public boolean onDown(MotionEvent e) {
                scrollRemainder = 0;
                return true;
            }

            @Override
            public boolean onSingleTapUp(MotionEvent e) {
                showKeyboard();
                return true;
            }

            @Override
            public boolean onScroll(MotionEvent e1, MotionEvent e2, float dx, float dy) {
                scrollBy(dy);
                return true;
            }
        });
    }

    public void setHost(Host host) {
        this.host = host;
    }

    public void setTitleListener(TitleListener listener) {
        titleListener = listener;
    }

    public void setShortcuts(Shortcuts shortcuts) {
        this.shortcuts = shortcuts;
    }

    /** Called when a Ctrl / Alt latch changes, so the extra-key row can show it. */
    public void setLatchListener(Runnable listener) {
        latchListener = listener;
    }

    public boolean isCtrlLatched() {
        return ctrlLatched;
    }

    public boolean isAltLatched() {
        return altLatched;
    }

    public void toggleCtrl() {
        ctrlLatched = !ctrlLatched;
        if (latchListener != null) latchListener.run();
    }

    public void toggleAlt() {
        altLatched = !altLatched;
        if (latchListener != null) latchListener.run();
    }

    public int columns() {
        return emulator != null ? emulator.mColumns : 0;
    }

    public int rows() {
        return emulator != null ? emulator.mRows : 0;
    }

    /** Clears the screen and scroll-back (a new shell, or a re-attached one replaying its output). */
    public void reset() {
        if (getWidth() > 0 && getHeight() > 0) {
            emulator = null;
            updateSize(getWidth(), getHeight());
        }
        topRow = 0;
        invalidate();
    }

    /** The colour scheme changed (TerminalColors.COLOR_SCHEME): the screen takes it on. */
    public void onColorsChanged() {
        if (emulator != null) emulator.mColors.reset();
        invalidate();
    }

    /** Output from the shell. */
    public void append(byte[] data, int length) {
        if (emulator == null) return;
        emulator.append(data, length);
        // Keep the rows the user is reading in view while new output pushes the screen up.
        if (topRow != 0) {
            topRow = Math.max(-emulator.getScreen().getActiveTranscriptRows(), topRow - emulator.getScrollCounter());
        }
        emulator.clearScrollCounter();
        invalidate();
    }

    /** Local text in the terminal (shown, not sent), e.g. "[shell selesai]". */
    public void appendLocal(String text) {
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        append(bytes, bytes.length);
    }

    public void setTextSizeSp(float sp) {
        textSizePx = Math.max(6, Math.round(spToPx(sp)));
        renderer = new TerminalRenderer(textSizePx, Typeface.MONOSPACE);
        if (getWidth() > 0) updateSize(getWidth(), getHeight());
        invalidate();
    }

    public float textSizeSp() {
        return textSizePx / spToPx(1);
    }

    public void paste(String text) {
        if (emulator != null && text != null && !text.isEmpty()) {
            topRow = 0;
            emulator.paste(text);
        }
    }

    /** The visible screen as text (for "Salin"). */
    public String screenText() {
        if (emulator == null) return "";
        return emulator.getScreen().getSelectedText(0, topRow, emulator.mColumns, topRow + emulator.mRows - 1).trim();
    }

    public void showKeyboard() {
        requestFocus();
        InputMethodManager imm = (InputMethodManager) getContext().getSystemService(Context.INPUT_METHOD_SERVICE);
        if (imm != null) imm.showSoftInput(this, InputMethodManager.SHOW_IMPLICIT);
    }

    // ---- size and drawing ----

    @Override
    protected void onSizeChanged(int w, int h, int oldw, int oldh) {
        super.onSizeChanged(w, h, oldw, oldh);
        updateSize(w, h);
    }

    private void updateSize(int w, int h) {
        if (w <= 0 || h <= 0) return;
        int cellW = Math.max(1, (int) renderer.getFontWidth());
        int cellH = Math.max(1, renderer.getFontLineSpacing());
        int cols = Math.max(4, (int) (w / renderer.getFontWidth()));
        int rows = Math.max(4, h / cellH);
        if (emulator == null) {
            emulator = new TerminalEmulator(output, cols, rows, cellW, cellH, TRANSCRIPT_ROWS, client);
        } else if (cols != emulator.mColumns || rows != emulator.mRows) {
            emulator.resize(cols, rows, cellW, cellH);
            topRow = 0;
        } else {
            return;
        }
        if (host != null) host.onTerminalSize(cols, rows);
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        // The scheme's background, also past the last row and column, where the renderer draws nothing.
        canvas.drawColor(emulator != null ? emulator.mColors.mCurrentColors[TextStyle.COLOR_INDEX_BACKGROUND]
                : TerminalColors.COLOR_SCHEME.mDefaultColors[TextStyle.COLOR_INDEX_BACKGROUND]);
        if (emulator != null) renderer.render(emulator, canvas, topRow, -1, -1, -1, -1);
    }

    // ---- scrolling ----

    private void scrollBy(float dy) {
        if (emulator == null) return;
        scrollRemainder += dy;
        int lines = (int) (scrollRemainder / renderer.getFontLineSpacing());
        if (lines == 0) return;
        scrollRemainder -= lines * renderer.getFontLineSpacing();
        if (emulator.isAlternateBufferActive()) {
            // vim, less, htop own the screen: a drag moves through them with the arrow keys.
            String key = KeyHandler.getCode(lines < 0 ? KeyEvent.KEYCODE_DPAD_UP : KeyEvent.KEYCODE_DPAD_DOWN, 0,
                    emulator.isCursorKeysApplicationMode(), emulator.isKeypadApplicationMode());
            for (int i = 0; i < Math.abs(lines) && key != null; i++) send(key);
            return;
        }
        int min = -emulator.getScreen().getActiveTranscriptRows();
        topRow = Math.min(0, Math.max(min, topRow + lines));
        invalidate();
    }

    @Override
    public boolean onTouchEvent(MotionEvent event) {
        return gestures.onTouchEvent(event) || super.onTouchEvent(event);
    }

    @Override
    public boolean onGenericMotionEvent(MotionEvent event) {
        if (event.isFromSource(InputDevice.SOURCE_MOUSE) && event.getActionMasked() == MotionEvent.ACTION_SCROLL) {
            scrollBy(-event.getAxisValue(MotionEvent.AXIS_VSCROLL) * 3 * renderer.getFontLineSpacing());
            return true;
        }
        return super.onGenericMotionEvent(event);
    }

    // ---- input ----

    @Override
    public boolean onCheckIsTextEditor() {
        return true;
    }

    @Override
    public InputConnection onCreateInputConnection(EditorInfo outAttrs) {
        // No suggestions or auto-correct: every key goes to the shell as it is typed.
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
                | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS;
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN | EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | EditorInfo.IME_ACTION_NONE;
        return new BaseInputConnection(this, true) {
            @Override
            public boolean commitText(CharSequence text, int newCursorPosition) {
                super.commitText(text, newCursorPosition);
                flushEditable();
                return true;
            }

            @Override
            public boolean finishComposingText() {
                super.finishComposingText();
                flushEditable();
                return true;
            }

            @Override
            public boolean deleteSurroundingText(int beforeLength, int afterLength) {
                for (int i = 0; i < Math.max(1, beforeLength); i++) send("\u007f");
                return true;
            }

            private void flushEditable() {
                Editable editable = getEditable();
                if (editable == null || editable.length() == 0) return;
                sendTyped(editable.toString());
                editable.clear();
            }
        };
    }

    @Override
    public boolean onKeyDown(int keyCode, KeyEvent event) {
        if (keyCode == KeyEvent.KEYCODE_BACK) return super.onKeyDown(keyCode, event);
        // Ctrl+Alt stands in for ⌘: newer Android keeps ⌘D, ⌘T, ⌘[ … for itself (Android 16 hands
        // the app only the key's release). Termux uses the same chord for its sessions.
        boolean chord = event.isMetaPressed() || (event.isCtrlPressed() && event.isAltPressed());
        if (chord && shortcuts != null && shortcuts.onShortcut(keyCode, event.isShiftPressed())) return true;
        if (emulator == null) return super.onKeyDown(keyCode, event);
        if (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN) {
            return super.onKeyDown(keyCode, event);
        }
        boolean ctrl = event.isCtrlPressed() || ctrlLatched;
        boolean alt = event.isAltPressed() || altLatched;
        int mod = (ctrl ? KeyHandler.KEYMOD_CTRL : 0) | (alt ? KeyHandler.KEYMOD_ALT : 0)
                | (event.isShiftPressed() ? KeyHandler.KEYMOD_SHIFT : 0)
                | (event.isNumLockOn() ? KeyHandler.KEYMOD_NUM_LOCK : 0);
        String code = KeyHandler.getCode(keyCode, mod, emulator.isCursorKeysApplicationMode(), emulator.isKeypadApplicationMode());
        if (code != null) {
            clearLatches();
            send(code);
            return true;
        }
        int meta = event.getMetaState() & ~(KeyEvent.META_CTRL_MASK | KeyEvent.META_ALT_MASK);
        int ch = event.getUnicodeChar(meta);
        if (ch == 0) return super.onKeyDown(keyCode, event);
        String text = new String(Character.toChars(ch));
        if (ctrl) text = new String(Character.toChars(controlCode(ch)));
        if (alt) text = "\u001b" + text;
        clearLatches();
        send(text);
        return true;
    }

    /** Text from the soft keyboard: Ctrl / Alt latches apply to its first character. */
    private void sendTyped(String text) {
        StringBuilder out = new StringBuilder();
        int i = 0;
        while (i < text.length()) {
            int cp = text.codePointAt(i);
            i += Character.charCount(cp);
            if (cp == '\n') cp = '\r';
            if (ctrlLatched) cp = controlCode(cp);
            if (altLatched) out.append('\u001b');
            clearLatches();
            out.appendCodePoint(cp);
        }
        send(out.toString());
    }

    private void clearLatches() {
        if (!ctrlLatched && !altLatched) return;
        ctrlLatched = false;
        altLatched = false;
        if (latchListener != null) latchListener.run();
    }

    /** Ctrl+key as a terminal sends it: Ctrl+C = 0x03, Ctrl+[ = Esc, Ctrl+Space = NUL… */
    static int controlCode(int c) {
        if (c >= 'a' && c <= 'z') return c - 'a' + 1;
        if (c >= '@' && c <= '_') return c - '@';
        switch (c) {
            case ' ':
            case '2':
                return 0;
            case '3':
                return 27;
            case '4':
                return 28;
            case '5':
                return 29;
            case '6':
                return 30;
            case '7':
            case '/':
                return 31;
            case '8':
            case '?':
                return 127;
            default:
                return c;
        }
    }

    /** Sends a key's escape sequence / text as is (used by the extra-key row too). */
    public void send(String text) {
        if (host == null || text.isEmpty()) return;
        topRow = 0;
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        host.sendBytes(bytes, 0, bytes.length);
    }

    /** A special key from the extra-key row (arrows, Home…), honouring the latches and the app's modes. */
    public void sendKey(int keyCode) {
        if (emulator == null) return;
        int mod = (ctrlLatched ? KeyHandler.KEYMOD_CTRL : 0) | (altLatched ? KeyHandler.KEYMOD_ALT : 0);
        String code = KeyHandler.getCode(keyCode, mod, emulator.isCursorKeysApplicationMode(), emulator.isKeypadApplicationMode());
        clearLatches();
        if (code != null) send(code);
    }

    // ---- emulator callbacks ----

    private final TerminalOutput output = new TerminalOutput() {
        @Override
        public void write(byte[] data, int offset, int count) {
            // Answers the emulator itself gives (cursor position reports…) go to the shell too.
            if (host != null) host.sendBytes(data, offset, count);
        }

        @Override
        public void titleChanged(String oldTitle, String newTitle) {
            if (titleListener != null) titleListener.onTitle(newTitle != null ? newTitle : "");
        }

        @Override
        public void onCopyTextToClipboard(String text) {
            ClipboardManager clipboard = (ClipboardManager) getContext().getSystemService(Context.CLIPBOARD_SERVICE);
            if (clipboard != null) clipboard.setPrimaryClip(ClipData.newPlainText("Terminal Mac", text));
        }

        @Override
        public void onPasteTextFromClipboard() {
            ClipboardManager clipboard = (ClipboardManager) getContext().getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = clipboard != null ? clipboard.getPrimaryClip() : null;
            if (clip != null && clip.getItemCount() > 0) {
                CharSequence text = clip.getItemAt(0).coerceToText(getContext());
                if (text != null) paste(text.toString());
            }
        }

        @Override
        public void onBell() {}

        @Override
        public void onColorsChanged() {
            invalidate();
        }
    };

    private final TerminalSessionClient client = new TerminalSessionClient() {
        @Override public void onTextChanged(TerminalSession changedSession) {}
        @Override public void onTitleChanged(TerminalSession changedSession) {}
        @Override public void onSessionFinished(TerminalSession finishedSession) {}
        @Override public void onCopyTextToClipboard(TerminalSession session, String text) {}
        @Override public void onPasteTextFromClipboard(TerminalSession session) {}
        @Override public void onBell(TerminalSession session) {}
        @Override public void onColorsChanged(TerminalSession session) {}

        @Override
        public void onTerminalCursorStateChange(boolean state) {
            postInvalidate();
        }

        @Override
        public Integer getTerminalCursorStyle() {
            return null;
        }

        @Override public void logError(String tag, String message) { Log.e(TAG, message); }
        @Override public void logWarn(String tag, String message) { Log.w(TAG, message); }
        @Override public void logInfo(String tag, String message) {}
        @Override public void logDebug(String tag, String message) {}
        @Override public void logVerbose(String tag, String message) {}
        @Override public void logStackTraceWithMessage(String tag, String message, Exception e) { Log.e(TAG, message, e); }
        @Override public void logStackTrace(String tag, Exception e) { Log.e(TAG, "terminal", e); }
    };

    private float spToPx(float sp) {
        return android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP, sp,
                getResources().getDisplayMetrics());
    }
}
