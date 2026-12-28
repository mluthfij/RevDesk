package com.revdesk.client;

import java.util.Objects;

/**
 * Decides when text copied on the tablet goes to the Mac's clipboard. Plain Java (no android.*), so the
 * JVM tests drive it; MacClipboard feeds it what Android's clipboard says. UI thread only.
 *
 * The Mac takes the tablet's clipboard only while the link is up and its host said so
 * (MSG_CLIPBOARD_STATUS, the Mac's "Clipboard tablet ke Mac" switch). Android 10 and later let RevDesk
 * read the clipboard only while it has the focus, so there a copy made in another app goes over when
 * RevDesk is back in front (isNewClip); older Android reports every copy at once.
 *
 * Each copy goes over once. Whatever was on the clipboard when RevDesk first looked during a ready
 * session stays on the tablet, so connecting never replaces the Mac's clipboard with an old copy.
 */
final class ClipboardSync {
    /** What became of a copy (offer, sendNow). */
    static final int SENT = 0;
    /** No link to the Mac, or the link is up but its host has not answered yet. */
    static final int NOT_READY = 1;
    /** The Mac's RevDesk predates the clipboard: it never said whether it takes it. */
    static final int OLD_HOST = 2;
    /** The Mac's "Clipboard tablet ke Mac" switch is off. */
    static final int SWITCHED_OFF = 3;
    /** Over Protocol.MAX_CLIPBOARD_TEXT_BYTES as UTF-8. */
    static final int TOO_LONG = 4;
    static final int EMPTY = 5;
    /** This text already went over. */
    static final int SAME = 6;

    /** isNewClip: there is nothing on Android's clipboard. */
    static final long EMPTY_CLIPBOARD = -1;
    /** isNewClip: the ROM does not stamp its clips (ClipDescription.getTimestamp() is 0). */
    static final long UNSTAMPED = 0;

    /** Sends one MSG_CLIPBOARD_DATA payload; false when there is no session to take it. */
    interface Sink {
        boolean send(byte[] payload);
    }

    private final Sink sink;
    private boolean linkUp;
    /** The host sent MSG_CLIPBOARD_STATUS since the link came up. */
    private boolean hostAnswered;
    private boolean fromTablet;
    private boolean haveBaseline;
    private long baselineStamp;
    /** The text of the clip noted last, kept only for UNSTAMPED clips. */
    private String baselineText;
    private String lastSent;

    ClipboardSync(Sink sink) {
        this.sink = sink;
    }

    void setLinkUp(boolean up) {
        if (up == linkUp) return;
        linkUp = up;
        if (!up) {
            // The next link may lead to another Mac, or to this one after its switch changed.
            hostAnswered = false;
            fromTablet = false;
        }
    }

    /** MSG_CLIPBOARD_STATUS. */
    void onStatus(boolean fromTablet) {
        hostAnswered = true;
        this.fromTablet = fromTablet;
    }

    /** The Mac takes the tablet's clipboard right now: only then is Android's clipboard worth reading. */
    boolean ready() {
        return linkUp && hostAnswered && fromTablet;
    }

    /**
     * Android 10+: what is on Android's clipboard, looked at while RevDesk has the focus. stamp is the
     * clip's ClipDescription timestamp, EMPTY_CLIPBOARD when there is no clip, or UNSTAMPED on a ROM
     * that does not stamp clips; only then does text (the clip's text, else null) tell copies apart.
     * True when the Mac has not had this copy, so the caller offers it. The first look while ready
     * only notes what is there, an empty clipboard too; later sessions keep that note.
     */
    boolean isNewClip(long stamp, String text) {
        if (!ready()) return false;
        boolean seen = haveBaseline && stamp == baselineStamp
                && (stamp != UNSTAMPED || Objects.equals(text, baselineText));
        boolean first = !haveBaseline;
        haveBaseline = true;
        baselineStamp = stamp;
        baselineText = stamp == UNSTAMPED ? text : null;
        return !first && !seen;
    }

    /** A copy the user made: Android < 10 reports each one, Android 10+ after isNewClip. */
    int offer(String text) {
        if (!ready()) return NOT_READY;
        if (text != null && text.equals(lastSent)) return SAME;
        return send(text);
    }

    /** "Salin ke Mac" from the text selection menu or the share sheet: always goes, or says why not. */
    int sendNow(String text) {
        if (!linkUp) return NOT_READY;
        if (!hostAnswered) return OLD_HOST;
        if (!fromTablet) return SWITCHED_OFF;
        return send(text);
    }

    private int send(String text) {
        if (text == null || text.isEmpty()) return EMPTY;
        byte[] payload = Protocol.encodeClipboardText(text);
        if (payload == null) return TOO_LONG;
        if (!sink.send(payload)) return NOT_READY;
        lastSent = text;
        return SENT;
    }
}
