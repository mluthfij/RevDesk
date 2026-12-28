package com.revdesk.client;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.widget.Toast;

/**
 * "Salin ke Mac" in the text selection menu (ACTION_PROCESS_TEXT) and the share sheet (ACTION_SEND
 * text/plain) of any app on the tablet: puts the text on the Mac's clipboard through the running RevDesk
 * session. It has no screen: it hands the text over, says how it went, and closes, leaving the text in
 * the other app as it was.
 */
public final class SendToMacActivity extends Activity {
    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        String text = textOf(getIntent());
        String message = text == null ? "Tidak ada teks untuk disalin." : MacClipboard.sendFromMenu(text);
        Toast.makeText(getApplicationContext(), message, Toast.LENGTH_SHORT).show();
        finish();
    }

    private static String textOf(Intent intent) {
        if (intent == null) return null;
        CharSequence text = null;
        if (Intent.ACTION_PROCESS_TEXT.equals(intent.getAction())) {
            text = intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT);
        } else if (Intent.ACTION_SEND.equals(intent.getAction())) {
            text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT);
        }
        return text == null ? null : text.toString();
    }
}
