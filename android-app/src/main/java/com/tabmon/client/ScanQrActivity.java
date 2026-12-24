package com.tabmon.client;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.TextView;
import com.google.zxing.BarcodeFormat;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.MultiFormatReader;
import com.google.zxing.NotFoundException;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.Result;
import com.google.zxing.common.HybridBinarizer;
import java.io.IOException;
import java.util.Collections;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Lightweight offline QR scanner powered by zxing-core (no Google Play Services required).
 * Uses the legacy Camera API because it is more reliable on the SM-T285's API 25 Spreadtrum HAL
 * than Camera2 LEGACY mode. Never logs or persists scanned QR contents.
 */
@SuppressWarnings("deprecation")
public final class ScanQrActivity extends Activity implements SurfaceHolder.Callback, android.hardware.Camera.PreviewCallback {
    public static final String EXTRA_QR_TEXT = "qr_text";
    private static final int REQ_CAMERA = 101;
    private static final long AUTOFOCUS_INTERVAL_MS = 2_000L;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();
    private final AtomicBoolean decoding = new AtomicBoolean(false);
    private final AtomicBoolean finished = new AtomicBoolean(false);
    private final MultiFormatReader reader = new MultiFormatReader();

    private SurfaceView preview;
    private TextView hint;
    private android.hardware.Camera camera;
    private int cameraId = -1;
    private volatile int previewWidth;
    private volatile int previewHeight;
    private boolean surfaceReady;
    private boolean permissionRequested;
    private boolean continuousFocus;

    private final Runnable focusTick = new Runnable() {
        @Override
        public void run() {
            if (camera == null || continuousFocus || finished.get()) return;
            try {
                camera.autoFocus(null);
            } catch (RuntimeException ignored) {
                // ignore transient focus failures on older HALs
            }
            ui.postDelayed(this, AUTOFOCUS_INTERVAL_MS);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        Map<DecodeHintType, Object> hints = new EnumMap<>(DecodeHintType.class);
        hints.put(DecodeHintType.POSSIBLE_FORMATS, Collections.singletonList(BarcodeFormat.QR_CODE));
        hints.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        reader.setHints(hints);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);

        preview = new SurfaceView(this);
        preview.getHolder().addCallback(this);
        root.addView(preview, new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT));

        View reticle = new View(this);
        float density = getResources().getDisplayMetrics().density;
        int side = Math.round(density * 240);
        GradientDrawable frame = new GradientDrawable();
        frame.setColor(Color.TRANSPARENT);
        frame.setCornerRadius(density * 12);
        frame.setStroke(Math.round(density * 3), 0xCC4FC3F7);
        reticle.setBackground(frame);
        FrameLayout.LayoutParams reticleLp = new FrameLayout.LayoutParams(side, side, Gravity.CENTER);
        root.addView(reticle, reticleLp);

        hint = new TextView(this);
        hint.setText(R.string.qr_scan_hint);
        hint.setTextColor(Color.WHITE);
        hint.setTextSize(15);
        hint.setBackgroundColor(0xAA000000);
        hint.setPadding(24, 14, 24, 14);
        FrameLayout.LayoutParams hintLp = new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        hintLp.bottomMargin = 28;
        root.addView(hint, hintLp);

        Button cancel = new Button(this);
        cancel.setText(R.string.qr_cancel);
        cancel.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                setResult(RESULT_CANCELED);
                finish();
            }
        });
        FrameLayout.LayoutParams cancelLp = new FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.END);
        cancelLp.topMargin = 20;
        cancelLp.rightMargin = 24;
        root.addView(cancel, cancelLp);

        setContentView(root);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            if (!permissionRequested) {
                permissionRequested = true;
                requestPermissions(new String[] {Manifest.permission.CAMERA}, REQ_CAMERA);
            } else {
                hint.setText(R.string.qr_camera_denied);
            }
            return;
        }
        if (surfaceReady) openCamera();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode == REQ_CAMERA && grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            if (surfaceReady) openCamera();
        } else {
            hint.setText(R.string.qr_camera_denied);
        }
    }

    @Override
    protected void onPause() {
        closeCamera();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        closeCamera();
        decoder.shutdownNow();
        super.onDestroy();
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        surfaceReady = true;
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            openCamera();
        }
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        if (camera != null) updateDisplayOrientation();
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        surfaceReady = false;
        closeCamera();
    }

    private void openCamera() {
        if (camera != null || finished.get()) return;
        int id = findRearCamera();
        if (id < 0) {
            hint.setText(R.string.qr_no_camera);
            return;
        }
        cameraId = id;
        try {
            android.hardware.Camera cam = android.hardware.Camera.open(id);
            android.hardware.Camera.Parameters params = cam.getParameters();
            android.hardware.Camera.Size best = choosePreviewSize(params.getSupportedPreviewSizes());
            if (best != null) params.setPreviewSize(best.width, best.height);
            List<String> focusModes = params.getSupportedFocusModes();
            continuousFocus = false;
            if (focusModes != null) {
                if (focusModes.contains(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO)) {
                    params.setFocusMode(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO);
                    continuousFocus = true;
                } else if (focusModes.contains(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE)) {
                    params.setFocusMode(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
                    continuousFocus = true;
                } else if (focusModes.contains(android.hardware.Camera.Parameters.FOCUS_MODE_AUTO)) {
                    params.setFocusMode(android.hardware.Camera.Parameters.FOCUS_MODE_AUTO);
                }
            }
            cam.setParameters(params);
            android.hardware.Camera.Size actual = cam.getParameters().getPreviewSize();
            previewWidth = actual != null ? actual.width : 0;
            previewHeight = actual != null ? actual.height : 0;
            camera = cam;
            updateDisplayOrientation();
            cam.setPreviewDisplay(preview.getHolder());
            cam.setPreviewCallback(this);
            cam.startPreview();
            if (!continuousFocus) ui.postDelayed(focusTick, AUTOFOCUS_INTERVAL_MS);
        } catch (IOException | RuntimeException e) {
            closeCamera();
            hint.setText(R.string.qr_camera_error);
        }
    }

    private void closeCamera() {
        ui.removeCallbacks(focusTick);
        android.hardware.Camera cam = camera;
        camera = null;
        previewWidth = 0;
        previewHeight = 0;
        if (cam != null) {
            try {
                cam.setPreviewCallback(null);
                cam.stopPreview();
            } catch (RuntimeException ignored) {
                // already stopped
            }
            cam.release();
        }
    }

    private int findRearCamera() {
        int count = android.hardware.Camera.getNumberOfCameras();
        android.hardware.Camera.CameraInfo info = new android.hardware.Camera.CameraInfo();
        for (int i = 0; i < count; i++) {
            android.hardware.Camera.getCameraInfo(i, info);
            if (info.facing == android.hardware.Camera.CameraInfo.CAMERA_FACING_BACK) return i;
        }
        return count > 0 ? 0 : -1;
    }

    private void updateDisplayOrientation() {
        if (camera == null || cameraId < 0) return;
        android.hardware.Camera.CameraInfo info = new android.hardware.Camera.CameraInfo();
        android.hardware.Camera.getCameraInfo(cameraId, info);
        int rotation = getWindowManager().getDefaultDisplay().getRotation();
        int degrees = rotation == Surface.ROTATION_90 ? 90
                : rotation == Surface.ROTATION_180 ? 180
                : rotation == Surface.ROTATION_270 ? 270 : 0;
        int result;
        if (info.facing == android.hardware.Camera.CameraInfo.CAMERA_FACING_FRONT) {
            result = (info.orientation + degrees) % 360;
            result = (360 - result) % 360;
        } else {
            result = (info.orientation - degrees + 360) % 360;
        }
        try {
            camera.setDisplayOrientation(result);
        } catch (RuntimeException ignored) {
            // ignore on locked HALs
        }
    }

    private static android.hardware.Camera.Size choosePreviewSize(List<android.hardware.Camera.Size> sizes) {
        if (sizes == null || sizes.isEmpty()) return null;
        android.hardware.Camera.Size best = sizes.get(0);
        int bestScore = Integer.MAX_VALUE;
        for (android.hardware.Camera.Size s : sizes) {
            // Target ~960x720 / 640x480 for crisp QR modules with fast decoding on Cortex-A7.
            int diff = Math.abs(s.width - 960) + Math.abs(s.height - 540);
            if (s.width >= 640 && s.width <= 1280 && diff < bestScore) {
                bestScore = diff;
                best = s;
            }
        }
        return best;
    }

    @Override
    public void onPreviewFrame(final byte[] data, android.hardware.Camera cam) {
        final int width = previewWidth;
        final int height = previewHeight;
        if (data == null || width <= 0 || height <= 0 || data.length < width * height) return;
        if (finished.get() || !decoding.compareAndSet(false, true)) return;
        final byte[] copy = data.clone();
        decoder.execute(new Runnable() {
            @Override
            public void run() {
                try {
                    PlanarYUVLuminanceSource source = new PlanarYUVLuminanceSource(
                            copy, width, height, 0, 0, width, height, false);
                    BinaryBitmap bitmap = new BinaryBitmap(new HybridBinarizer(source));
                    Result result = reader.decodeWithState(bitmap);
                    final String text = result.getText();
                    if (QrPayload.decodeURI(text) != null && finished.compareAndSet(false, true)) {
                        ui.post(new Runnable() {
                            @Override
                            public void run() {
                                closeCamera();
                                Intent intent = new Intent();
                                intent.putExtra(EXTRA_QR_TEXT, text);
                                setResult(RESULT_OK, intent);
                                finish();
                            }
                        });
                    } else if (text != null && !text.isEmpty() && !finished.get()) {
                        ui.post(new Runnable() {
                            @Override
                            public void run() {
                                if (!finished.get()) hint.setText(R.string.qr_invalid);
                            }
                        });
                    }
                } catch (NotFoundException | RuntimeException ignored) {
                    // keep scanning next frame
                } finally {
                    reader.reset();
                    decoding.set(false);
                }
            }
        });
    }
}
