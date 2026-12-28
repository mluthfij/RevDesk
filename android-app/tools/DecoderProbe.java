import android.media.MediaCodec;
import android.media.MediaFormat;

import java.io.ByteArrayOutputStream;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.List;

/**
 * Measures how many frames a MediaCodec H.264 decoder holds back before returning one. It runs on
 * the device through app_process (see decoder-probe.sh), outside the app, decoding to ByteBuffers:
 *   CLASSPATH=/data/local/tmp/probe.jar app_process / DecoderProbe <file.h264> <codec> step [frames] [waitMs]
 *   CLASSPATH=/data/local/tmp/probe.jar app_process / DecoderProbe <file.h264> <codec> stream [frames] [fps]
 *
 * "step" queues one frame at a time and waits: on the SM-T285, OMX.sprd.h264.decoder returns
 * frame N only after frame N+1 is queued (a hold of exactly one frame), whatever the SPS declares.
 * That is why revdesk-host repeats the last frame once the screen stops changing. "stream" queues
 * at a fixed rate; ByteBuffer output is slower than the app's Surface output, so use it only to
 * compare streams with each other.
 */
public final class DecoderProbe {
    private static final long FRAME_US = 16_667;

    public static void main(String[] args) throws Exception {
        String path = args[0];
        String codecName = args[1];
        String mode = args.length > 2 ? args[2] : "step";
        int count = args.length > 3 ? Integer.parseInt(args[3]) : 10;
        int param = args.length > 4 ? Integer.parseInt(args[4]) : (mode.equals("step") ? 300 : 60);

        byte[] data = readAll(path);
        List<byte[]> nals = splitNals(data);
        byte[] sps = null;
        byte[] pps = null;
        List<byte[]> frames = new ArrayList<>();
        ByteArrayOutputStream current = null;
        for (byte[] nal : nals) {
            int type = nal[0] & 0x1f;
            if (type == 7) {
                if (sps == null) sps = nal;
                continue;
            }
            if (type == 8) {
                if (pps == null) pps = nal;
                continue;
            }
            if (type == 1 || type == 5) {
                boolean firstSlice = (nal[1] & 0x80) != 0; // first_mb_in_slice == 0
                if (firstSlice || current == null) {
                    if (current != null) frames.add(current.toByteArray());
                    current = new ByteArrayOutputStream();
                }
                current.write(new byte[] {0, 0, 0, 1});
                current.write(nal);
            }
        }
        if (current != null) frames.add(current.toByteArray());
        System.out.println("frames=" + frames.size() + " sps=" + (sps == null ? 0 : sps.length) + " pps=" + (pps == null ? 0 : pps.length));

        MediaCodec codec = MediaCodec.createByCodecName(codecName);
        MediaFormat format = MediaFormat.createVideoFormat("video/avc", 1280, 800);
        format.setByteBuffer("csd-0", ByteBuffer.wrap(withStartCode(sps)));
        format.setByteBuffer("csd-1", ByteBuffer.wrap(withStartCode(pps)));
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 1280 * 800);
        codec.configure(format, null, null, 0);
        codec.start();

        if (mode.equals("step")) step(codec, frames, Math.min(count, frames.size()), param);
        else stream(codec, frames, Math.min(count, frames.size()), param);

        codec.stop();
        codec.release();
    }

    /** Queue one frame, then watch the output for waitMs before queueing the next. */
    private static void step(MediaCodec codec, List<byte[]> frames, int count, int waitMs) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long start = System.nanoTime();
        for (int i = 0; i < count; i++) {
            queue(codec, frames.get(i), i * FRAME_US, 0);
            long queuedAt = System.nanoTime();
            System.out.println(String.format("t=%5d ms  queued #%d (%d bytes)", (queuedAt - start) / 1_000_000, i, frames.get(i).length));
            drainFor(codec, info, waitMs, queuedAt, start);
        }
        System.out.println("-- no more input, waiting 2000 ms");
        drainFor(codec, info, 2000, System.nanoTime(), start);
        System.out.println("-- end of stream");
        int index = codec.dequeueInputBuffer(100_000);
        if (index >= 0) codec.queueInputBuffer(index, 0, 0, count * FRAME_US, MediaCodec.BUFFER_FLAG_END_OF_STREAM);
        drainFor(codec, info, 1000, System.nanoTime(), start);
    }

    private static void drainFor(MediaCodec codec, MediaCodec.BufferInfo info, int waitMs, long since, long start) {
        long deadline = System.nanoTime() + waitMs * 1_000_000L;
        while (System.nanoTime() < deadline) {
            int index = codec.dequeueOutputBuffer(info, 2_000);
            if (index >= 0) {
                long now = System.nanoTime();
                boolean eos = (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0;
                System.out.println(String.format("t=%5d ms    -> output #%d  (+%d ms)%s", (now - start) / 1_000_000,
                        Math.round(info.presentationTimeUs / (double) FRAME_US), (now - since) / 1_000_000, eos ? " EOS" : ""));
                codec.releaseOutputBuffer(index, false);
                if (eos) return;
            }
        }
    }

    /** Queue at a fixed rate and report the queue-to-output latency and hold depth. */
    private static void stream(final MediaCodec codec, List<byte[]> frames, final int count, int fps) throws InterruptedException {
        final long[] queuedNs = new long[count];
        final long[] latencySum = new long[1];
        final long[] depthSum = new long[1];
        final int[] outputs = new int[1];
        final int[] lastQueued = {-1};
        Thread out = new Thread(new Runnable() {
            @Override
            public void run() {
                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                while (outputs[0] < count) {
                    int index = codec.dequeueOutputBuffer(info, 10_000);
                    if (index < 0) {
                        if (lastQueued[0] == count - 1 && System.nanoTime() - queuedNs[count - 1] > 1_000_000_000L) break;
                        continue;
                    }
                    long now = System.nanoTime();
                    int n = (int) Math.round(info.presentationTimeUs / (double) FRAME_US);
                    if (n >= 0 && n < count) {
                        latencySum[0] += now - queuedNs[n];
                        depthSum[0] += lastQueued[0] - n;
                        outputs[0]++;
                    }
                    codec.releaseOutputBuffer(index, false);
                }
            }
        });
        out.start();
        long intervalNs = 1_000_000_000L / fps;
        long next = System.nanoTime();
        for (int i = 0; i < count; i++) {
            long wait = next - System.nanoTime();
            if (wait > 0) Thread.sleep(wait / 1_000_000, (int) (wait % 1_000_000));
            queuedNs[i] = System.nanoTime();
            queue(codec, frames.get(i), i * FRAME_US, 0);
            lastQueued[0] = i;
            next += intervalNs;
        }
        out.join();
        System.out.println(String.format("stream %d fps: outputs %d/%d, avg latency %.1f ms, avg frames queued behind %.2f",
                fps, outputs[0], count, outputs[0] == 0 ? 0 : latencySum[0] / 1e6 / outputs[0],
                outputs[0] == 0 ? 0 : depthSum[0] / (double) outputs[0]));
    }

    private static void queue(MediaCodec codec, byte[] frame, long ptsUs, int flags) {
        int index = codec.dequeueInputBuffer(500_000);
        if (index < 0) throw new IllegalStateException("no input buffer");
        ByteBuffer buffer = codec.getInputBuffer(index);
        buffer.clear();
        buffer.put(frame);
        codec.queueInputBuffer(index, 0, frame.length, ptsUs, flags);
    }

    private static byte[] withStartCode(byte[] nal) {
        byte[] out = new byte[nal.length + 4];
        out[3] = 1;
        System.arraycopy(nal, 0, out, 4, nal.length);
        return out;
    }

    private static List<byte[]> splitNals(byte[] d) {
        List<byte[]> out = new ArrayList<>();
        int i = 0;
        int start = -1;
        while (i + 3 <= d.length) {
            if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
                if (start >= 0) out.add(slice(d, start, trimZeros(d, start, i)));
                start = i + 3;
                i += 3;
            } else {
                i++;
            }
        }
        if (start >= 0) out.add(slice(d, start, d.length));
        return out;
    }

    private static int trimZeros(byte[] d, int start, int end) {
        while (end > start && d[end - 1] == 0) end--;
        return end;
    }

    private static byte[] slice(byte[] d, int from, int to) {
        byte[] out = new byte[to - from];
        System.arraycopy(d, from, out, 0, out.length);
        return out;
    }

    private static byte[] readAll(String path) throws IOException {
        try (InputStream in = new FileInputStream(path)) {
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            return out.toByteArray();
        }
    }
}
