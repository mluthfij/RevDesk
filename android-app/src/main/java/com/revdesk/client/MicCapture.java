package com.revdesk.client;

import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.os.Process;
import android.util.Log;

/**
 * Records the tablet's microphone at 16 kHz mono and hands out 20 ms IMA-ADPCM frames
 * ({@link MicEncoder}) for the Mac's "RevDesk Mic" input. Uses the voice-call source so the
 * device's echo canceller (when it has one) keeps the Mac's own sound, played on this speaker,
 * out of the microphone.
 */
final class MicCapture {
    interface Sink {
        /** On the capture thread. */
        void onMicFrame(byte[] frame);

        /** The microphone stopped by itself (read error), on the capture thread. */
        void onMicFailed();
    }

    private static final String TAG = "RevDesk";

    private final Object lock = new Object();
    private Thread thread;
    private volatile boolean running;

    /** Returns false when the microphone could not be opened. */
    boolean start(final Sink sink) {
        synchronized (lock) {
            if (running) return true;
            final AudioRecord record = open();
            if (record == null) return false;
            running = true;
            thread = new Thread(new Runnable() {
                @Override
                public void run() {
                    loop(record, sink);
                }
            }, "revdesk-mic");
            thread.start();
            return true;
        }
    }

    void stop() {
        Thread t;
        synchronized (lock) {
            running = false;
            t = thread;
            thread = null;
        }
        if (t != null) {
            try {
                t.join(500);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    boolean isRunning() {
        return running;
    }

    private static AudioRecord open() {
        int min = AudioRecord.getMinBufferSize(MicEncoder.SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT);
        if (min <= 0) return null;
        int size = Math.max(min, MicEncoder.SAMPLES_PER_FRAME * 2 * 4);
        int[] sources = {MediaRecorder.AudioSource.VOICE_COMMUNICATION, MediaRecorder.AudioSource.MIC};
        for (int source : sources) {
            AudioRecord record = null;
            try {
                record = new AudioRecord(source, MicEncoder.SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT, size);
                if (record.getState() == AudioRecord.STATE_INITIALIZED) {
                    record.startRecording();
                    if (record.getRecordingState() == AudioRecord.RECORDSTATE_RECORDING) {
                        attachEffects(record.getAudioSessionId());
                        Log.i(TAG, "mic: recording at 16 kHz mono (source " + source + ")");
                        return record;
                    }
                }
            } catch (RuntimeException e) {
                Log.w(TAG, "mic: source " + source + " failed: " + e.getMessage());
            }
            if (record != null) record.release();
        }
        return null;
    }

    private static void attachEffects(int sessionId) {
        try {
            if (AcousticEchoCanceler.isAvailable()) {
                AcousticEchoCanceler aec = AcousticEchoCanceler.create(sessionId);
                if (aec != null) aec.setEnabled(true);
            }
            if (NoiseSuppressor.isAvailable()) {
                NoiseSuppressor ns = NoiseSuppressor.create(sessionId);
                if (ns != null) ns.setEnabled(true);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "mic: audio effects unavailable: " + e.getMessage());
        }
    }

    private void loop(AudioRecord record, Sink sink) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        MicEncoder encoder = new MicEncoder();
        short[] pcm = new short[MicEncoder.SAMPLES_PER_FRAME];
        long seq = 0;
        boolean failed = false;
        try {
            while (running) {
                int filled = 0;
                while (running && filled < pcm.length) {
                    int n = record.read(pcm, filled, pcm.length - filled);
                    if (n < 0) {
                        Log.w(TAG, "mic: read failed: " + n);
                        failed = true;
                        running = false;
                        break;
                    }
                    filled += n;
                }
                if (!running || filled < pcm.length) break;
                byte[] frame = encoder.encode(seq++, pcm, pcm.length);
                if (frame != null) sink.onMicFrame(frame);
            }
        } finally {
            try {
                record.stop();
            } catch (RuntimeException ignored) {
                // already stopped
            }
            record.release();
            running = false;
        }
        if (failed) sink.onMicFailed();
    }
}
