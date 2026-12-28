package com.revdesk.client;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Clipboard to the Mac: byte layouts must match the host's ClipboardProtocolTests, and ClipboardSync
 * must send each copy once, never an old one, and only while the Mac takes it.
 */
public final class ClipboardTest {
    private static final List<byte[]> sent = new ArrayList<>();
    private static boolean sinkUp = true;

    public static void main(String[] args) throws Exception {
        wireFormat();
        autoCopiesGoOnceAndOnlyWhileTheMacTakesThem();
        android10LooksWhenRevDeskIsInFront();
        anEmptyClipboardAtConnectLetsTheFirstCopyGo();
        aRomWithoutClipStampsComparesTheText();
        theMenuSaysWhyNothingWent();
        System.out.println("ClipboardTest OK");
    }

    private static void wireFormat() throws Exception {
        check(Protocol.MSG_CLIPBOARD_STATUS == 0x2D && Protocol.MSG_CLIPBOARD_DATA == 0x2E, "message types");
        check(Protocol.MSG_LAST == Protocol.MSG_CLIPBOARD_DATA, "the reader accepts the new types");
        check(Protocol.CAPX_CLIPBOARD == 4, "capability bit after camera and remote access");
        check(Protocol.decodeClipboardStatus(new byte[] {1}, 1), "status: the Mac takes it");
        check(!Protocol.decodeClipboardStatus(new byte[] {0}, 1), "status: switched off");
        check(!Protocol.decodeClipboardStatus(new byte[] {(byte) 0xFE}, 1), "status: a later host's bits");
        boolean threw = false;
        try {
            Protocol.decodeClipboardStatus(new byte[0], 0);
        } catch (Protocol.WireFormatException e) {
            threw = true;
        }
        check(threw, "empty status is rejected");

        String text = "Halo Mac 👋🏽\nbaris dua";
        byte[] utf8 = text.getBytes(StandardCharsets.UTF_8);
        byte[] payload = Protocol.encodeClipboardText(text);
        check(payload.length == utf8.length + 1 && payload[0] == Protocol.CLIPBOARD_KIND_TEXT, "kind byte");
        check(Arrays.equals(Arrays.copyOfRange(payload, 1, payload.length), utf8), "UTF-8 text after it");

        char[] most = new char[Protocol.MAX_CLIPBOARD_TEXT_BYTES];
        Arrays.fill(most, 'a');
        byte[] largest = Protocol.encodeClipboardText(new String(most));
        check(largest != null && largest.length == Protocol.MAX_TCP_PAYLOAD, "largest text fills one control message");
        check(Protocol.encodeClipboardText(new String(most) + "a") == null, "one byte more is refused");
        check(Protocol.encodeClipboardText(new String(most, 0, most.length - 1) + "é") == null,
                "a two-byte character counts as two");
    }

    private static void autoCopiesGoOnceAndOnlyWhileTheMacTakesThem() {
        ClipboardSync sync = newSync();
        check(sync.offer("sebelum tersambung") == ClipboardSync.NOT_READY, "no link: nothing goes");
        sync.setLinkUp(true);
        check(!sync.ready() && sync.offer("host belum menjawab") == ClipboardSync.NOT_READY, "the host has not answered");
        sync.onStatus(false);
        check(sync.offer("sakelar mati") == ClipboardSync.NOT_READY, "switch off: nothing goes");
        sync.onStatus(true);
        check(sync.ready(), "ready once the Mac takes it");
        check(sync.offer("teks pertama") == ClipboardSync.SENT && lastSentText().equals("teks pertama"), "a copy goes over");
        check(sync.offer("teks pertama") == ClipboardSync.SAME && sent.size() == 1, "the same copy goes once");
        check(sync.offer("") == ClipboardSync.EMPTY && sync.offer(null) == ClipboardSync.EMPTY, "empty copies stay");
        check(sync.offer("teks kedua") == ClipboardSync.SENT && sent.size() == 2, "the next copy goes");

        sinkUp = false;
        check(sync.offer("link baru saja putus") == ClipboardSync.NOT_READY && sent.size() == 2, "a gone link sends nothing");
        sinkUp = true;

        sync.setLinkUp(false);
        check(!sync.ready() && sync.offer("terputus") == ClipboardSync.NOT_READY, "link down: nothing goes");
        sync.setLinkUp(true);
        check(!sync.ready(), "a new link waits for the host's answer again");
        sync.onStatus(true);
        check(sync.offer("tersambung lagi") == ClipboardSync.SENT, "and goes on after it");
    }

    private static void android10LooksWhenRevDeskIsInFront() {
        ClipboardSync sync = newSync();
        check(!sync.isNewClip(100, null), "not ready: not a copy to send");
        sync.setLinkUp(true);
        sync.onStatus(true);
        check(!sync.isNewClip(100, null), "first look while ready: what was there stays on the tablet");
        check(!sync.isNewClip(100, null), "the same clip again");
        check(sync.isNewClip(250, null), "a clip copied since then goes");
        check(!sync.isNewClip(250, null), "only once");

        sync.setLinkUp(false);
        check(!sync.isNewClip(400, null), "while the link is down nothing is looked at");
        sync.setLinkUp(true);
        sync.onStatus(true);
        check(sync.isNewClip(400, null), "a copy made while the link was down goes when it is back");
        check(!sync.isNewClip(400, null), "once");
    }

    private static void anEmptyClipboardAtConnectLetsTheFirstCopyGo() {
        ClipboardSync sync = newSync();
        sync.setLinkUp(true);
        sync.onStatus(true);
        check(!sync.isNewClip(ClipboardSync.EMPTY_CLIPBOARD, null), "nothing on the clipboard yet (after a reboot)");
        check(sync.isNewClip(500, null), "the first copy after connecting goes");
        check(!sync.isNewClip(500, null), "once");
    }

    private static void aRomWithoutClipStampsComparesTheText() {
        long unstamped = ClipboardSync.UNSTAMPED;
        ClipboardSync sync = newSync();
        sync.setLinkUp(true);
        sync.onStatus(true);
        check(!sync.isNewClip(unstamped, "lama"), "first look: the old text stays on the tablet");
        check(!sync.isNewClip(unstamped, "lama"), "looking at it again");
        check(sync.isNewClip(unstamped, "baru"), "another text is a new copy");
        check(!sync.isNewClip(unstamped, "baru"), "once");

        ClipboardSync empty = newSync();
        empty.setLinkUp(true);
        empty.onStatus(true);
        check(!empty.isNewClip(ClipboardSync.EMPTY_CLIPBOARD, null), "empty at connect");
        check(empty.isNewClip(unstamped, "pertama"), "the first copy after it goes");
    }

    private static void theMenuSaysWhyNothingWent() {
        ClipboardSync sync = newSync();
        check(sync.sendNow("x") == ClipboardSync.NOT_READY, "menu without a link");
        sync.setLinkUp(true);
        check(sync.sendNow("x") == ClipboardSync.OLD_HOST, "menu with a host that never answered");
        sync.onStatus(false);
        check(sync.sendNow("x") == ClipboardSync.SWITCHED_OFF, "menu with the Mac's switch off");
        sync.onStatus(true);
        check(sync.sendNow("dari menu") == ClipboardSync.SENT, "menu sends");
        check(sync.sendNow("dari menu") == ClipboardSync.SENT && sent.size() == 2, "the menu always sends, even the same text");
        check(sync.offer("dari menu") == ClipboardSync.SAME, "an automatic copy of it does not go again");
        char[] tooLong = new char[Protocol.MAX_CLIPBOARD_TEXT_BYTES + 1];
        Arrays.fill(tooLong, 'b');
        check(sync.sendNow(new String(tooLong)) == ClipboardSync.TOO_LONG && sent.size() == 2, "too long stays");
    }

    private static ClipboardSync newSync() {
        sent.clear();
        sinkUp = true;
        return new ClipboardSync(new ClipboardSync.Sink() {
            @Override
            public boolean send(byte[] payload) {
                if (!sinkUp) return false;
                sent.add(payload);
                return true;
            }
        });
    }

    private static String lastSentText() {
        byte[] payload = sent.get(sent.size() - 1);
        return new String(payload, 1, payload.length - 1, StandardCharsets.UTF_8);
    }

    private static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }
}
