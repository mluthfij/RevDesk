package com.revdesk.client;

import android.content.Context;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Log;
import android.util.Range;
import android.util.Size;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.util.Collections;

/**
 * The tablet's camera as H.264 for the Mac: Camera2 renders straight into a MediaCodec input
 * surface, and every encoded access unit goes to the sink as a MSG_CAMERA_FRAME payload. SPS/PPS
 * ride in front of every keyframe, so the Mac can start (or recover) at any keyframe.
 */
final class CameraStreamer {
    private static final String TAG = "RevDeskCamera";

    interface Sink {
        /** False when the frame was dropped (link backed up): the streamer then waits for a keyframe. */
        boolean onCameraFrame(byte[] payload);

        void onCameraStarted(int width, int height, int rotationDegrees);

        void onCameraFailed();
    }

    private final Context context;
    private HandlerThread thread;
    private Handler handler;
    private CameraDevice device;
    private CameraCaptureSession session;
    private MediaCodec encoder;
    private Surface input;
    private volatile Sink sink;
    private byte[] config;
    private boolean needKeyframe;
    private boolean failed;

    CameraStreamer(Context context) {
        this.context = context.getApplicationContext();
    }

    /** displayRotationDegrees: Display.getRotation() in degrees. Restarts a running camera. */
    synchronized void start(final Protocol.CameraRequest request, final int displayRotationDegrees, Sink sink) {
        stop();
        this.sink = sink;
        failed = false;
        thread = new HandlerThread("revdesk-camera");
        thread.start();
        handler = new Handler(thread.getLooper());
        handler.post(new Runnable() {
            @Override
            public void run() {
                open(request, displayRotationDegrees);
            }
        });
    }

    /** Waits (briefly) for the camera to close, so a restart never shares state with the old one. */
    synchronized void stop() {
        if (thread == null) return;
        final HandlerThread old = thread;
        handler.post(new Runnable() {
            @Override
            public void run() {
                release();
                old.quitSafely();
            }
        });
        thread = null;
        handler = null;
        try {
            old.join(2000);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    @SuppressWarnings("deprecation") // createCaptureSession(List): API 25 has no SessionConfiguration
    private void open(Protocol.CameraRequest request, int displayRotationDegrees) {
        try {
            CameraManager manager = (CameraManager) context.getSystemService(Context.CAMERA_SERVICE);
            int wantedLens = request.facing == Protocol.CAMERA_FACING_BACK
                    ? CameraCharacteristics.LENS_FACING_BACK : CameraCharacteristics.LENS_FACING_FRONT;
            String id = null;
            for (String candidate : manager.getCameraIdList()) {
                Integer lens = manager.getCameraCharacteristics(candidate).get(CameraCharacteristics.LENS_FACING);
                if (lens != null && lens == wantedLens) {
                    id = candidate;
                    break;
                }
                if (id == null) id = candidate;
            }
            if (id == null) throw new IllegalStateException("no camera");
            CameraCharacteristics chars = manager.getCameraCharacteristics(id);
            Integer lens = chars.get(CameraCharacteristics.LENS_FACING);
            boolean front = lens != null && lens == CameraCharacteristics.LENS_FACING_FRONT;
            Integer sensor = chars.get(CameraCharacteristics.SENSOR_ORIENTATION);
            final int rotation = rotationDegrees(sensor == null ? 0 : sensor, displayRotationDegrees, front);
            StreamConfigurationMap map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            final Size size = pickSize(map.getOutputSizes(MediaCodec.class), Math.max(240, request.shortSide));
            final Range<Integer> fpsRange = pickFpsRange(
                    chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES), request.fps);

            MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC,
                    size.getWidth(), size.getHeight());
            format.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            format.setInteger(MediaFormat.KEY_BIT_RATE, Math.max(300, request.bitrateKbps) * 1000);
            format.setInteger(MediaFormat.KEY_FRAME_RATE, Math.max(10, Math.min(60, request.fps)));
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
            format.setInteger(MediaFormat.KEY_PRIORITY, 0);
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            encoder.setCallback(new EncoderCallback(), handler);
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            input = encoder.createInputSurface();
            encoder.start();

            manager.openCamera(id, new CameraDevice.StateCallback() {
                @Override
                public void onOpened(CameraDevice camera) {
                    device = camera;
                    try {
                        camera.createCaptureSession(Collections.singletonList(input),
                                new CameraCaptureSession.StateCallback() {
                                    @Override
                                    public void onConfigured(CameraCaptureSession configured) {
                                        if (device == null) return;
                                        session = configured;
                                        try {
                                            CaptureRequest.Builder builder =
                                                    device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
                                            builder.addTarget(input);
                                            if (fpsRange != null) {
                                                builder.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, fpsRange);
                                            }
                                            configured.setRepeatingRequest(builder.build(), null, handler);
                                            Sink s = sink;
                                            if (s != null) s.onCameraStarted(size.getWidth(), size.getHeight(), rotation);
                                        } catch (CameraAccessException | RuntimeException e) {
                                            fail(e);
                                        }
                                    }

                                    @Override
                                    public void onConfigureFailed(CameraCaptureSession configured) {
                                        fail(new IllegalStateException("session config failed"));
                                    }
                                }, handler);
                    } catch (CameraAccessException | RuntimeException e) {
                        fail(e);
                    }
                }

                @Override
                public void onDisconnected(CameraDevice camera) {
                    camera.close();
                    if (device == camera) device = null;
                    fail(new IllegalStateException("camera disconnected"));
                }

                @Override
                public void onError(CameraDevice camera, int error) {
                    camera.close();
                    if (device == camera) device = null;
                    fail(new IllegalStateException("camera error " + error));
                }
            }, handler);
        } catch (Exception e) {
            fail(e);
        }
    }

    /** Clockwise turn that shows the sensor's picture upright (Camera2's JPEG_ORIENTATION rule). */
    static int rotationDegrees(int sensorOrientation, int displayRotationDegrees, boolean front) {
        int deviceClockwise = (360 - displayRotationDegrees) % 360;
        int turn = front ? sensorOrientation - deviceClockwise : sensorOrientation + deviceClockwise;
        return ((turn % 360) + 360) % 360;
    }

    /** The largest size whose shorter side fits shortSide, preferring 16:9. */
    static Size pickSize(Size[] sizes, int shortSide) {
        Size best = null;
        for (int pass = 0; pass < 2 && best == null; pass++) {
            for (Size s : sizes) {
                int shorter = Math.min(s.getWidth(), s.getHeight());
                int longer = Math.max(s.getWidth(), s.getHeight());
                if (shorter > shortSide || shorter % 16 != 0 && shorter != 1080) continue;
                if (pass == 0 && Math.abs(longer * 9 - shorter * 16) > shorter) continue;
                if (best == null || (long) s.getWidth() * s.getHeight() > (long) best.getWidth() * best.getHeight()) {
                    best = s;
                }
            }
        }
        return best != null ? best : new Size(640, 480);
    }

    private static Range<Integer> pickFpsRange(Range<Integer>[] ranges, int fps) {
        if (ranges == null) return null;
        Range<Integer> best = null;
        for (Range<Integer> r : ranges) {
            if (r.getUpper() < Math.min(fps, 24) || r.getUpper() > fps) continue;
            // Prefer a fixed rate, then the highest floor: dim rooms then drop frames, not exposure.
            if (best == null || r.getUpper() > best.getUpper()
                    || (r.getUpper().equals(best.getUpper()) && r.getLower() > best.getLower())) {
                best = r;
            }
        }
        return best;
    }

    private final class EncoderCallback extends MediaCodec.Callback {
        @Override
        public void onInputBufferAvailable(MediaCodec codec, int index) {}

        @Override
        public void onOutputBufferAvailable(MediaCodec codec, int index, MediaCodec.BufferInfo info) {
            if (codec != encoder) return;
            try {
                ByteBuffer buffer = codec.getOutputBuffer(index);
                if (buffer != null && info.size > 0) {
                    byte[] data = new byte[info.size];
                    buffer.position(info.offset);
                    buffer.get(data, 0, info.size);
                    if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                        config = data;
                    } else {
                        deliver(data, info.presentationTimeUs, (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0);
                    }
                }
                codec.releaseOutputBuffer(index, false);
            } catch (IllegalStateException e) {
                // Released while stopping.
            }
        }

        @Override
        public void onError(MediaCodec codec, MediaCodec.CodecException e) {
            if (codec == encoder) fail(e);
        }

        @Override
        public void onOutputFormatChanged(MediaCodec codec, MediaFormat format) {}
    }

    private void deliver(byte[] data, long ptsUs, boolean keyframe) {
        Sink s = sink;
        if (s == null) return;
        if (needKeyframe && !keyframe) return;
        byte[] payload;
        if (keyframe && config != null) {
            payload = new byte[Protocol.CAMERA_FRAME_HEADER + config.length + data.length];
            byte[] head = Protocol.encodeCameraFrame(Protocol.CAMERA_FLAG_KEYFRAME, ptsUs, config, 0, config.length);
            System.arraycopy(head, 0, payload, 0, head.length);
            System.arraycopy(data, 0, payload, head.length, data.length);
        } else {
            payload = Protocol.encodeCameraFrame(keyframe ? Protocol.CAMERA_FLAG_KEYFRAME : 0, ptsUs, data, 0,
                    data.length);
        }
        if (payload.length > Protocol.MAX_CAMERA_FRAME_PAYLOAD || !s.onCameraFrame(payload)) {
            needKeyframe = true;
            requestKeyframe();
        } else if (keyframe) {
            needKeyframe = false;
        }
    }

    private void requestKeyframe() {
        try {
            Bundle params = new Bundle();
            params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
            if (encoder != null) encoder.setParameters(params);
        } catch (IllegalStateException ignored) {
        }
    }

    private void fail(Exception e) {
        Log.w(TAG, "camera failed", e);
        Sink s = sink;
        release();
        if (!failed && s != null) s.onCameraFailed();
        failed = true;
    }

    private void release() {
        sink = null;
        if (session != null) {
            try {
                session.close();
            } catch (RuntimeException ignored) {
            }
            session = null;
        }
        if (device != null) {
            device.close();
            device = null;
        }
        if (encoder != null) {
            try {
                encoder.stop();
            } catch (RuntimeException ignored) {
            }
            encoder.release();
            encoder = null;
        }
        if (input != null) {
            input.release();
            input = null;
        }
        config = null;
        needKeyframe = false;
    }
}
