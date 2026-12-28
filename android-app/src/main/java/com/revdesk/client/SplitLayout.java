package com.revdesk.client;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewParent;

/**
 * Two views side by side or one above the other, with a divider between them that the user drags,
 * as between iTerm2's split panes. While dragging only a line moves; the panes take their new size
 * when the finger lifts, because every resize makes the shells redraw.
 */
final class SplitLayout extends ViewGroup {
    interface Listener {
        void onRatioChanged(float ratio);
    }

    private final boolean sideBySide;
    private final int gapPx;
    private final int grabPx;
    private final int minChildPx;
    private final Paint linePaint = new Paint();
    private final Paint dragPaint = new Paint();
    private float ratio;
    private boolean dragging;
    private float dragRatio;
    private Listener listener;

    SplitLayout(Context context, boolean sideBySide, float ratio, int lineColor, int dragColor) {
        super(context);
        this.sideBySide = sideBySide;
        this.ratio = ratio;
        float density = context.getResources().getDisplayMetrics().density;
        gapPx = Math.round(6 * density);
        grabPx = Math.round(16 * density);
        minChildPx = Math.round(96 * density);
        linePaint.setColor(lineColor);
        linePaint.setStrokeWidth(Math.max(1f, density));
        dragPaint.setColor(dragColor);
        dragPaint.setStrokeWidth(3 * density);
    }

    void setListener(Listener listener) {
        this.listener = listener;
    }

    @Override
    protected void onMeasure(int widthSpec, int heightSpec) {
        int w = MeasureSpec.getSize(widthSpec);
        int h = MeasureSpec.getSize(heightSpec);
        setMeasuredDimension(w, h);
        if (getChildCount() < 2) return;
        int total = sideBySide ? w : h;
        int first = firstSize(total, ratio);
        int second = Math.max(0, total - gapPx - first);
        int across = MeasureSpec.makeMeasureSpec(sideBySide ? h : w, MeasureSpec.EXACTLY);
        int firstSpec = MeasureSpec.makeMeasureSpec(first, MeasureSpec.EXACTLY);
        int secondSpec = MeasureSpec.makeMeasureSpec(second, MeasureSpec.EXACTLY);
        if (sideBySide) {
            getChildAt(0).measure(firstSpec, across);
            getChildAt(1).measure(secondSpec, across);
        } else {
            getChildAt(0).measure(across, firstSpec);
            getChildAt(1).measure(across, secondSpec);
        }
    }

    @Override
    protected void onLayout(boolean changed, int l, int t, int r, int b) {
        if (getChildCount() < 2) return;
        View a = getChildAt(0);
        View c = getChildAt(1);
        a.layout(0, 0, a.getMeasuredWidth(), a.getMeasuredHeight());
        if (sideBySide) {
            int x = a.getMeasuredWidth() + gapPx;
            c.layout(x, 0, x + c.getMeasuredWidth(), c.getMeasuredHeight());
        } else {
            int y = a.getMeasuredHeight() + gapPx;
            c.layout(0, y, c.getMeasuredWidth(), y + c.getMeasuredHeight());
        }
    }

    @Override
    protected void dispatchDraw(Canvas canvas) {
        super.dispatchDraw(canvas);
        drawLine(canvas, dividerAt(ratio), linePaint);
        if (dragging) drawLine(canvas, dividerAt(dragRatio), dragPaint);
    }

    // ---- dragging the divider ----

    @Override
    public boolean onInterceptTouchEvent(MotionEvent e) {
        return e.getActionMasked() == MotionEvent.ACTION_DOWN && onDivider(e);
    }

    @Override
    public boolean onTouchEvent(MotionEvent e) {
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                if (!onDivider(e)) return false;
                dragging = true;
                dragRatio = ratio;
                ViewParent parent = getParent();
                if (parent != null) parent.requestDisallowInterceptTouchEvent(true);
                invalidate();
                return true;
            case MotionEvent.ACTION_MOVE:
                if (!dragging) return false;
                dragRatio = clamp(ratioAt(sideBySide ? e.getX() : e.getY()));
                invalidate();
                return true;
            case MotionEvent.ACTION_UP:
                if (!dragging) return false;
                dragging = false;
                ratio = dragRatio;
                if (listener != null) listener.onRatioChanged(ratio);
                requestLayout();
                invalidate();
                return true;
            case MotionEvent.ACTION_CANCEL:
                dragging = false;
                invalidate();
                return true;
            default:
                return dragging;
        }
    }

    private boolean onDivider(MotionEvent e) {
        return getChildCount() == 2 && Math.abs((sideBySide ? e.getX() : e.getY()) - dividerAt(ratio)) <= grabPx;
    }

    private int total() {
        return sideBySide ? getWidth() : getHeight();
    }

    private int firstSize(int total, float r) {
        return Math.round(Math.max(0, total - gapPx) * r);
    }

    private float dividerAt(float r) {
        return firstSize(total(), r) + gapPx / 2f;
    }

    private float ratioAt(float position) {
        return (position - gapPx / 2f) / Math.max(1, total() - gapPx);
    }

    /** Neither pane smaller than minChildPx (or than half, on a small page). */
    private float clamp(float r) {
        float min = Math.min(0.45f, minChildPx / (float) Math.max(1, total() - gapPx));
        return Math.max(min, Math.min(1 - min, r));
    }

    private void drawLine(Canvas canvas, float at, Paint paint) {
        if (sideBySide) {
            canvas.drawLine(at, 0, at, getHeight(), paint);
        } else {
            canvas.drawLine(0, at, getWidth(), at, paint);
        }
    }
}
