package com.revdesk.client;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.os.Build;
import android.widget.Toast;

/**
 * Text copied on the tablet, onto the Mac's clipboard. Watches Android's clipboard for MainActivity
 * and sends through ClipboardSync; "Salin ke Mac" (SendToMacActivity) reaches the live session through
 * {@link #active}. UI thread only.
 */
final class MacClipboard {
    /** MainActivity's MacClipboard while it exists, for SendToMacActivity. */
    static MacClipboard active;

    private final Context context;
    private final ClipboardManager clipboard;
    private final ClipboardSync sync;
    /**
     * RevDesk's window has the focus. Android 10+ lets RevDesk read the clipboard only then, and out of
     * focus it answers as if the clipboard were empty, which must not become what RevDesk saw.
     */
    private boolean focused;
    private final ClipboardManager.OnPrimaryClipChangedListener listener =
            new ClipboardManager.OnPrimaryClipChangedListener() {
                @Override
                public void onPrimaryClipChanged() {
                    // Android < 10 reports every copy, also with RevDesk out of sight; 10+ only while
                    // RevDesk has the focus (a copy inside RevDesk, such as from its terminal).
                    if (Build.VERSION.SDK_INT >= 29) {
                        lookAtClipboard();
                    } else {
                        offerClip();
                    }
                }
            };

    MacClipboard(Context context, final ControlClient control) {
        this.context = context.getApplicationContext();
        clipboard = (ClipboardManager) context.getSystemService(Context.CLIPBOARD_SERVICE);
        sync = new ClipboardSync(new ClipboardSync.Sink() {
            @Override
            public boolean send(byte[] payload) {
                return control.sendClipboard(payload);
            }
        });
        if (clipboard != null) clipboard.addPrimaryClipChangedListener(listener);
        active = this;
    }

    void release() {
        if (clipboard != null) clipboard.removePrimaryClipChangedListener(listener);
        if (active == this) active = null;
    }

    void setLinkUp(boolean up) {
        sync.setLinkUp(up);
    }

    /** MSG_CLIPBOARD_STATUS. When it says yes with RevDesk in front, the clipboard is looked at at once. */
    void onStatus(boolean fromTablet) {
        sync.onStatus(fromTablet);
        lookAtClipboard();
    }

    /** MainActivity's onWindowFocusChanged. Back in front, Android 10+ lets RevDesk read the clipboard again. */
    void onFocusChanged(boolean hasFocus) {
        focused = hasFocus;
        if (hasFocus) lookAtClipboard();
    }

    /** Android 10+: a copy made since RevDesk last looked goes to the Mac. */
    private void lookAtClipboard() {
        if (Build.VERSION.SDK_INT < 29 || clipboard == null || !focused || !sync.ready()) return;
        ClipDescription description;
        try {
            description = clipboard.getPrimaryClipDescription(); // unlike getPrimaryClip, no "pasted" notice
        } catch (SecurityException e) {
            return;
        }
        long stamp = description == null ? ClipboardSync.EMPTY_CLIPBOARD : description.getTimestamp();
        if (stamp != ClipboardSync.UNSTAMPED) {
            if (sync.isNewClip(stamp, null)) offerText(clipText());
            return;
        }
        // A ROM that does not stamp clips: only the text tells a new copy from one already seen.
        // Android 12+ shows its "pasted" notice once per clip, so looking at it again stays quiet.
        String text = clipText();
        if (sync.isNewClip(stamp, text)) offerText(text);
    }

    private void offerClip() {
        if (clipboard == null || !sync.ready()) return;
        offerText(clipText());
    }

    private void offerText(String text) {
        if (text == null) return;
        int result = sync.offer(text);
        if (result == ClipboardSync.SENT || result == ClipboardSync.TOO_LONG) {
            Toast.makeText(context, message(result), Toast.LENGTH_SHORT).show();
        }
    }

    /** The clip's text; null for images, files and other clips that have none. */
    private String clipText() {
        ClipData clip;
        try {
            clip = clipboard.getPrimaryClip();
        } catch (SecurityException e) {
            return null; // out of sight on a ROM that says so instead of returning null
        }
        if (clip == null || clip.getItemCount() == 0) return null;
        ClipDescription description = clip.getDescription();
        if (description == null || !(description.hasMimeType(ClipDescription.MIMETYPE_TEXT_PLAIN)
                || description.hasMimeType(ClipDescription.MIMETYPE_TEXT_HTML)
                || description.hasMimeType(ClipDescription.MIMETYPE_TEXT_URILIST))) {
            return null;
        }
        CharSequence text = clip.getItemAt(0).coerceToText(context);
        return text == null ? null : text.toString();
    }

    /** "Salin ke Mac" for text another app handed over. Returns what to tell the user. */
    static String sendFromMenu(String text) {
        MacClipboard live = active;
        return message(live == null ? ClipboardSync.NOT_READY : live.sync.sendNow(text));
    }

    private static String message(int result) {
        switch (result) {
            case ClipboardSync.SENT:
                return "Disalin ke Mac";
            case ClipboardSync.NOT_READY:
                return "RevDesk belum tersambung ke Mac.";
            case ClipboardSync.OLD_HOST:
                return "RevDesk di Mac belum bisa menerima clipboard. Perbarui RevDesk di Mac.";
            case ClipboardSync.SWITCHED_OFF:
                return "Nyalakan \"Clipboard tablet ke Mac\" di menu RevDesk di Mac.";
            case ClipboardSync.TOO_LONG:
                return "Teks terlalu panjang untuk clipboard Mac (maks 64 KB).";
            default:
                return "Tidak ada teks untuk disalin.";
        }
    }
}
