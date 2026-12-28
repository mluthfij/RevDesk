package com.revdesk.client;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.SurfaceTexture;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.Surface;
import android.view.TextureView;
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
import com.google.zxing.RGBLuminanceSource;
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
 *
 * <p>The SM-T285 LineageOS 14.1 Spreadtrum camera HAL crashes {@code cameraserver}
 * (SIGSEGV in {@code SprdCameraHardware::sendPreviewFrameToApp}) as soon as an app asks for
 * preview frames through {@code Camera.setPreviewCallback*}: the preview then freezes on its
 * first frame. This scanner therefore never requests HAL preview callbacks. The camera renders
 * into a {@link TextureView} and frames are read back from the GPU with
 * {@link TextureView#getBitmap(Bitmap)} a few times per second for decoding.
 * Never logs or persists scanned QR contents.
 */
@SuppressWarnings("deprecation")
public final class ScanQrActivity extends Activity implements TextureView.SurfaceTextureListener {
    public static final String EXTRA_QR_TEXT = "qr_text";
    private static final int REQ_CAMERA = 101;
    private static final long AUTOFOCUS_INTERVAL_MS = 2_000L;
    private static final long SCAN_INTERVAL_MS = 200L;
    /** Read-back width: enough pixels per QR module, small enough for a Cortex-A7 decode. */
    private static final int SCAN_MAX_WIDTH = 800;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private final ExecutorService decoder = Executors.newSingleThreadExecutor();
    private final AtomicBoolean decoding = new AtomicBoolean(false);
    private final AtomicBoolean finished = new AtomicBoolean(false);
    private final MultiFormatReader reader = new MultiFormatReader();

    private TextureView preview;
    private TextView hint;
    private android.hardware.Camera camera;
    private int cameraId = -1;
    private int previewWidth;
    private int previewHeight;
    private int displayDegrees;
    private boolean surfaceReady;
    private boolean permissionRequested;
    private boolean continuousFocus;
    private Bitmap scanBitmap;
    private int[] scanPixels;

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

    private final Runnable scanTick = new Runnable() {
        @Override
        public void run() {
            if (camera == null || finished.get()) return;
            grabAndDecode();
            ui.postDelayed(this, SCAN_INTERVAL_MS);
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

        preview = new TextureView(this);
        preview.setSurfaceTextureListener(this);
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
    public void onSurfaceTextureAvailable(SurfaceTexture surface, int width, int height) {
        surfaceReady = true;
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            openCamera();
        }
    }

    @Override
    public void onSurfaceTextureSizeChanged(SurfaceTexture surface, int width, int height) {
        if (camera != null) {
            updateDisplayOrientation();
            updatePreviewTransform();
        }
        scanBitmap = null;
    }

    @Override
    public boolean onSurfaceTextureDestroyed(SurfaceTexture surface) {
        surfaceReady = false;
        closeCamera();
        return true;
    }

    @Override
    public void onSurfaceTextureUpdated(SurfaceTexture surface) {
        // frames are sampled by scanTick
    }

    private void openCamera() {
        if (camera != null || finished.get() || !preview.isAvailable()) return;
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
                if (focusModes.contains(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE)) {
                    params.setFocusMode(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_PICTURE);
                    continuousFocus = true;
                } else if (focusModes.contains(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO)) {
                    params.setFocusMode(android.hardware.Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO);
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
            updatePreviewTransform();
            // No setPreviewCallback*: that path crashes the SM-T285 camera HAL (see class doc).
            cam.setPreviewTexture(preview.getSurfaceTexture());
            cam.startPreview();
            if (!continuousFocus) ui.postDelayed(focusTick, AUTOFOCUS_INTERVAL_MS);
            ui.postDelayed(scanTick, SCAN_INTERVAL_MS * 3);
        } catch (IOException | RuntimeException e) {
            closeCamera();
            hint.setText(R.string.qr_camera_error);
        }
    }

    private void closeCamera() {
        ui.removeCallbacks(focusTick);
        ui.removeCallbacks(scanTick);
        android.hardware.Camera cam = camera;
        camera = null;
        if (cam != null) {
            try {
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
        displayDegrees = result;
        try {
            camera.setDisplayOrientation(result);
        } catch (RuntimeException ignored) {
            // ignore on locked HALs
        }
    }

    /** Center-crops the preview into the view instead of stretching 4:3 onto the 16:10 panel. */
    private void updatePreviewTransform() {
        int viewW = preview.getWidth();
        int viewH = preview.getHeight();
        if (viewW <= 0 || viewH <= 0 || previewWidth <= 0 || previewHeight <= 0) return;
        boolean swapped = displayDegrees == 90 || displayDegrees == 270;
        float bufW = swapped ? previewHeight : previewWidth;
        float bufH = swapped ? previewWidth : previewHeight;
        float scale = Math.max(viewW / bufW, viewH / bufH);
        Matrix m = new Matrix();
        m.setScale(bufW * scale / viewW, bufH * scale / viewH, viewW / 2f, viewH / 2f);
        preview.setTransform(m);
    }

    private static android.hardware.Camera.Size choosePreviewSize(List<android.hardware.Camera.Size> sizes) {
        if (sizes == null || sizes.isEmpty()) return null;
        android.hardware.Camera.Size best = sizes.get(0);
        int bestScore = Integer.MAX_VALUE;
        for (android.hardware.Camera.Size s : sizes) {
            // ~1280x720 keeps QR modules crisp; frames are downscaled again on read-back.
            int diff = Math.abs(s.width - 1280) + Math.abs(s.height - 720);
            if (s.width >= 640 && s.width <= 1280 && diff < bestScore) {
                bestScore = diff;
                best = s;
            }
        }
        return best;
    }

    /** Runs on the UI thread: GPU read-back of the current preview, decoded off-thread. */
    private void grabAndDecode() {
        if (!preview.isAvailable() || !decoding.compareAndSet(false, true)) return;
        int viewW = preview.getWidth();
        int viewH = preview.getHeight();
        if (viewW <= 0 || viewH <= 0) {
            decoding.set(false);
            return;
        }
        if (scanBitmap == null) {
            int w = Math.min(SCAN_MAX_WIDTH, viewW);
            int h = Math.max(1, Math.round(viewH * (w / (float) viewW)));
            scanBitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            scanPixels = new int[w * h];
        }
        final int width = scanBitmap.getWidth();
        final int height = scanBitmap.getHeight();
        final int[] pixels = scanPixels;
        try {
            preview.getBitmap(scanBitmap);
            scanBitmap.getPixels(pixels, 0, width, 0, 0, width, height);
        } catch (RuntimeException e) {
            decoding.set(false);
            return;
        }
        try {
            decoder.execute(new Runnable() {
                @Override
                public void run() {
                    decode(pixels, width, height);
                }
            });
        } catch (RuntimeException e) {
            decoding.set(false);
        }
    }

    private void decode(int[] pixels, int width, int height) {
        try {
            RGBLuminanceSource source = new RGBLuminanceSource(width, height, pixels);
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
}
