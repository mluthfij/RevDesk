package com.revdesk.client;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.Process;
import android.util.Log;

/**
 * Low-latency PCM16 stereo playback for incoming IMA-ADPCM packets.
 *
 * <p>{@link #enqueue} is non-blocking and safe to call straight from the UDP receiver or TCP
 * control thread: packets enter a bounded 6-packet ring (120 ms), dropping the oldest packet when
 * full so Wi-Fi hiccups never accumulate seconds of delay. A dedicated URGENT_AUDIO thread waits
 * for 2 packets (40 ms) before starting or after an idle silence gap, then writes directly to
 * {@link AudioTrack}.
 */
public final class AudioPlayer {
    private static final String TAG = "RevDesk";
    private static final int MAX_QUEUED_PACKETS = 6;
    private static final int START_BUFFER_PACKETS = 2;
    private static final long IDLE_RESET_MS = 120;

    private final Object queueLock = new Object();
    private final byte[][] slots = new byte[MAX_QUEUED_PACKETS][ImaAdpcmDecoder.MAX_FRAME_BYTES];
    private final int[] lengths = new int[MAX_QUEUED_PACKETS];
    private int head;
    private int tail;
    private int count;
    private boolean hasLastSeq;
    private long lastSeq;

    private volatile boolean running;
    private Thread thread;
    private volatile long packetsPlayed;
    private volatile long packetsDropped;

    public synchronized void start() {
        if (running) return;
        synchronized (queueLock) {
            head = 0;
            tail = 0;
            count = 0;
            hasLastSeq = false;
            lastSeq = 0;
        }
        running = true;
        thread = new Thread(new Runnable() {
            @Override
            public void run() {
                playLoop();
            }
        }, "revdesk-audio");
        thread.setDaemon(true);
        thread.start();
    }

    public synchronized void stop() {
        running = false;
        synchronized (queueLock) {
            count = 0;
            head = 0;
            tail = 0;
            hasLastSeq = false;
            queueLock.notifyAll();
        }
        Thread t = thread;
        thread = null;
        if (t != null) {
            try {
                t.join(300);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    public boolean isRunning() {
        return running;
    }

    public long packetsPlayed() {
        return packetsPlayed;
    }

    public long packetsDropped() {
        return packetsDropped;
    }

    public void enqueue(byte[] data, int offset, int length) {
        if (!running || data == null || length < ImaAdpcmDecoder.FRAME_HEADER_SIZE
                || length > ImaAdpcmDecoder.MAX_FRAME_BYTES || offset < 0 || offset + length > data.length) {
            return;
        }
        long seq = ImaAdpcmDecoder.peekSeq(data, offset, length);
        if (seq < 0) return;
        synchronized (queueLock) {
            if (!running) return;
            if (hasLastSeq && FrameReassembler.seqDiff(seq, lastSeq) <= 0) {
                return; // duplicate or late packet
            }
            hasLastSeq = true;
            lastSeq = seq;
            if (count == MAX_QUEUED_PACKETS) {
                head = (head + 1) % MAX_QUEUED_PACKETS;
                count--;
                packetsDropped++;
            }
            System.arraycopy(data, offset, slots[tail], 0, length);
            lengths[tail] = length;
            tail = (tail + 1) % MAX_QUEUED_PACKETS;
            count++;
            queueLock.notify();
        }
    }

    private void playLoop() {
        try {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
        } catch (RuntimeException ignored) {
            // keep default priority if restricted
        }
        AudioTrack track = createTrack();
        if (track == null) {
            running = false;
            return;
        }
        byte[] packet = new byte[ImaAdpcmDecoder.MAX_FRAME_BYTES];
        short[] pcm = new short[ImaAdpcmDecoder.MAX_SAMPLES_PER_PACKET * ImaAdpcmDecoder.CHANNELS];
        ImaAdpcmDecoder.Header header = new ImaAdpcmDecoder.Header();
        boolean buffering = true;
        try {
            track.play();
            while (running) {
                int length;
                synchronized (queueLock) {
                    int needed = buffering ? START_BUFFER_PACKETS : 1;
                    while (running && count < needed) {
                        try {
                            queueLock.wait(IDLE_RESET_MS);
                        } catch (InterruptedException e) {
                            Thread.currentThread().interrupt();
                            return;
                        }
                        if (!running) return;
                        if (count == 0) {
                            // Silence suppression or brief stall: re-arm pre-buffer for the next burst.
                            buffering = true;
                            needed = START_BUFFER_PACKETS;
                        } else if (count >= 1 && !buffering) {
                            break;
                        }
                    }
                    if (!running) return;
                    buffering = false;
                    length = lengths[head];
                    System.arraycopy(slots[head], 0, packet, 0, length);
                    head = (head + 1) % MAX_QUEUED_PACKETS;
                    count--;
                }
                int frames = ImaAdpcmDecoder.decode(packet, 0, length, header, pcm);
                if (frames <= 0) {
                    packetsDropped++;
                    continue;
                }
                int written = track.write(pcm, 0, frames * ImaAdpcmDecoder.CHANNELS);
                if (written < 0) {
                    Log.w(TAG, "AudioTrack write failed: " + written);
                    break;
                }
                packetsPlayed++;
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Audio playback stopped: " + e);
        } finally {
            try {
                track.pause();
                track.flush();
            } catch (RuntimeException ignored) {
                // releasing anyway
            }
            track.release();
        }
    }

    private AudioTrack createTrack() {
        try {
            int minBytes = AudioTrack.getMinBufferSize(
                    ImaAdpcmDecoder.SAMPLE_RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT);
            if (minBytes <= 0) {
                Log.w(TAG, "AudioTrack min buffer unavailable: " + minBytes);
                return null;
            }
            int bufferBytes = Math.max(minBytes, 4 * ImaAdpcmDecoder.SAMPLES_PER_PACKET * 4);
            AudioAttributes attrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .build();
            AudioFormat format = new AudioFormat.Builder()
                    .setSampleRate(ImaAdpcmDecoder.SAMPLE_RATE)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .build();
            AudioTrack track = new AudioTrack(
                    attrs, format, bufferBytes, AudioTrack.MODE_STREAM, android.media.AudioManager.AUDIO_SESSION_ID_GENERATE);
            if (track.getState() != AudioTrack.STATE_INITIALIZED) {
                track.release();
                Log.w(TAG, "AudioTrack failed to initialize");
                return null;
            }
            return track;
        } catch (RuntimeException e) {
            Log.w(TAG, "AudioTrack creation failed: " + e);
            return null;
        }
    }
}
