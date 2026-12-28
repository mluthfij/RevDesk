package com.revdesk.client;

/**
 * Turns touches on the video into mouse and scroll commands for the Mac.
 *
 * <pre>
 * tap                      left click where the finger touched
 * touch and move           left drag, pressed where the finger first touched
 * double tap               double click (the Mac counts clicks with its own interval)
 * hold still               right click, with a haptic tick
 * two-finger tap           right click between the fingers
 * two-finger move          scroll that follows the fingers; a flick glides on
 * three-finger tap         show / hide the HUD (stays on the tablet)
 * three-finger swipe       Mission Control (up), App Exposé (down), Space right/left (left/right);
 *                          with a host that tracks swipes, the Space / Mission Control follows the
 *                          fingers and the release decides, like the Mac trackpad
 * </pre>
 *
 * <p>Supports two modes switched from the three-finger HUD:
 * <ul>
 *   <li>{@link #MODE_TOUCH}: direct touchscreen (cursor jumps to the finger; drag starts on move).</li>
 *   <li>{@link #MODE_TRACKPAD}: relative remote trackpad (one-finger move steers the cursor from
 *       anywhere on the screen without jumping; tap / double-tap / long-press / scroll act at the
 *       current cursor position; tap-then-immediately-drag holds the left button).</li>
 * </ul>
 *
 * <p>Nothing but the cursor position reaches the Mac until the gesture is known: a tap is sent
 * when the finger lifts and a drag once the finger passes the touch slop, so a second finger never
 * leaves a stray click behind.
 *
 * <p>Plain Java with no android.* so the desktop tests can drive it. MainActivity feeds it, all
 * on the main thread: MotionEvent data, the long-press deadline ({@link #nextDeadline}) and,
 * while a flick glides, display frames ({@link #onFrame}). Positions come in as view pixels and
 * leave as wire units, 0..65535 across the video. Times are milliseconds on one clock
 * (SystemClock.uptimeMillis on the tablet).
 */
final class TouchGestures {
    // MotionEvent.ACTION_* (android.view is out of reach of the desktop tests).
    static final int ACTION_DOWN = 0;
    static final int ACTION_UP = 1;
    static final int ACTION_MOVE = 2;
    static final int ACTION_CANCEL = 3;
    static final int ACTION_POINTER_DOWN = 5;
    static final int ACTION_POINTER_UP = 6;

    static final int MODE_TOUCH = 0;
    static final int MODE_TRACKPAD = 1;

    /** Receives the commands, on the thread that feeds the recognizer. */
    interface Sink {
        /** Protocol.POINTER_* and BUTTON_*, wire position (ignored for *_HERE). */
        void pointer(int action, int button, int x, int y);

        /** Relative cursor movement (trackpad mode), wire units (signed). */
        void moveRel(int dx, int dy);

        /** Protocol.SCROLL_*, finger travel since the last call and the fingers' position, wire units. */
        void scroll(int phase, int dx, int dy, int x, int y);

        /** Three-finger swipe: direction is Protocol.SWIPE_*, x/y are wire units. */
        void swipe(int fingers, int direction, int x, int y);

        void toggleHud();

        /** A long press just became a right click: time for haptic feedback. */
        void longPressed();

        /** Trackpad tap-and-drag just locked the left button: subtle haptic feedback. */
        void dragStarted();

        /** Two-finger local pinch zoom update (view pixels); ignored unless zoom is enabled. */
        default void pinchZoom(float scaleFactor, float focusX, float focusY, float panDx, float panDy) {}

        /** Two-finger pinch zoom finished (finger lifted, cancelled, or disabled mid-gesture). */
        default void pinchZoomEnd() {}

        /**
         * Three-finger swipe that follows the fingers (only with {@link #setSwipeTracking}):
         * Protocol.SWIPE_TRACK_* phase, SWIPE_AXIS_* axis, travel along the axis since it began and,
         * on ENDED, the speed per second, both in wire units; x/y are wire units.
         */
        default void swipeTrack(int phase, int axis, int travel, int velocity, int x, int y) {}
    }

    /** Longest multi-finger touch, first finger down to last finger up, that still counts as a tap. */
    static final long MULTI_TAP_MS = 600;
    /** Minimum three-finger centroid travel to trigger a swipe (avoids misfiring on a jittery tap). */
    static final float SWIPE_DP = 40f;
    /** Three-finger travel that starts a tracked swipe; short, so the Space picks up the fingers early. */
    static final float SWIPE_TRACK_DP = 14f;
    /** Brief hold in trackpad mode so staggered 2-/3-finger contacts do not trigger a 1-finger move. */
    static final long MULTI_START_GRACE_MS = 35;
    /** Reject single-sample digitizer teleport spikes (e.g. merged/swapped slots on older touch panels). */
    static final float MAX_CENTROID_JUMP_DP = 180f;
    /** Minimum change in two-finger spacing before pinch zoom activates (avoids scroll misfires). */
    static final float PINCH_SLOP_DP = 18f;
    /** Ignore spacing smaller than this so near-touching fingers never cause division spikes. */
    static final float PINCH_MIN_SPAN_DP = 24f;
    /** Span change must exceed centroid travel by this factor to win over two-finger scroll. */
    static final float PINCH_DOMINANCE_RATIO = 1.25f;
    /** Cosine threshold requiring both fingers to move in genuinely opposite directions (not scroll). */
    static final float PINCH_OPPOSITE_COS = -0.35f;
    /** Tap-then-drag window in trackpad mode (wider than Android's 300 ms to tolerate Wi-Fi display latency). */
    static final long DOUBLE_TAP_MS = 400;

    /** Momentum loses this factor of its speed every millisecond (iOS's normal deceleration). */
    static final double DECAY_PER_MS = 0.998;
    private static final double DECAY_RATE = -Math.log(DECAY_PER_MS);
    static final float MIN_FLING_DP_PER_MS = 0.25f;
    static final float MAX_FLING_DP_PER_MS = 8f;
    static final float STOP_DP_PER_MS = 0.01f;
    static final long MAX_GLIDE_MS = 3_000;
    /** A stalled frame does not turn into one big jump. */
    private static final long MAX_FRAME_MS = 50;

    /** Release velocity comes from this much of the end of the movement. */
    static final long VELOCITY_WINDOW_MS = 100;
    /** Fingers that rested this long before lifting do not fling. */
    static final long VELOCITY_STALE_MS = 50;

    private static final int IDLE = 0;
    /** One finger down, still inside the slop: tap, drag or long press. */
    private static final int PENDING = 1;
    private static final int DRAGGING = 2;
    /** More than one finger, not scrolling (yet): tap or scroll. */
    private static final int MULTI = 3;
    private static final int SCROLLING = 4;
    /** The gesture is over or not ours; wait for every finger to lift. */
    private static final int IGNORING = 5;
    /** Trackpad mode: one finger moves the cursor relatively without holding a button. */
    private static final int MOVING_REL = 6;
    /** Trackpad mode: tap-then-drag moves the cursor with the left button held. */
    private static final int DRAGGING_REL = 7;
    /** Local tablet pinch zoom / two-finger pan (never sends scroll to the Mac). */
    private static final int ZOOMING = 8;
    /** Three fingers moving a Space / Mission Control along one axis until they lift. */
    private static final int SWIPING = 9;

    private static final int MAX_POINTER_ID = 32;
    private static final int SAMPLES = 20;

    private final Sink sink;
    private final float slop;
    private final float scrollSlop;
    private final float swipeThreshold;
    private final float swipeTrackThreshold;
    private final float tapDragRadius;
    private final float maxCentroidJump;
    private final float pinchSlop;
    private final float pinchMinSpan;
    private final float pinchFingerMin;
    private final long longPressMs;
    private final double minFlingSpeed;
    private final double maxFlingSpeed;
    private final double stopSpeed;

    private int mode = MODE_TRACKPAD;
    private boolean zoomEnabled;
    private boolean swipeTracking;
    private int swipeAxis;
    private long swipeSent;
    private float viewWidth = 1;
    private float viewHeight = 1;

    private int state = IDLE;
    private long downTime;
    private int maxPointers;

    // One finger: tap / drag / long press.
    private int primaryId;
    private float downX;
    private float downY;
    private float lastX;
    private float lastY;
    /** The touch landed on a gliding scroll: it stops the glide and a tap does not click. */
    private boolean stoppedGlide;
    // Trackpad mode: tap-then-drag and drift-free relative cursor travel.
    private boolean tapDragArmed;
    private long lastTapTime = -1;
    private float lastTapX;
    private float lastTapY;
    private double relTravelX;
    private double relTravelY;
    private long relSentX;
    private long relSentY;

    // Several fingers: tap / scroll.
    private final float[] startX = new float[MAX_POINTER_ID];
    private final float[] startY = new float[MAX_POINTER_ID];
    private boolean fingersMoved;
    private float tapX;
    private float tapY;
    private float centroidX;
    private float centroidY;
    private float refX;
    private float refY;
    private float startSpan;
    private float refSpan;
    /** Finger travel since the second finger landed, then the glide's, in view pixels. */
    private double travelX;
    private double travelY;
    private long sentX;
    private long sentY;

    // Release velocity.
    private final long[] sampleT = new long[SAMPLES];
    private final double[] sampleX = new double[SAMPLES];
    private final double[] sampleY = new double[SAMPLES];
    private int sampleHead;
    private int sampleCount;
    private long lastMoveTime;

    // Glide.
    private boolean gliding;
    private boolean glideBegan;
    private double vx;
    private double vy;
    private long glideStart;
    private long glideLast;

    /**
     * touchSlopPx: ViewConfiguration.getScaledTouchSlop(); longPressMs:
     * ViewConfiguration.getLongPressTimeout(); density: DisplayMetrics.density.
     */
    TouchGestures(Sink sink, float touchSlopPx, long longPressMs, float density) {
        this.sink = sink;
        this.slop = touchSlopPx;
        this.scrollSlop = Math.max(4f * density, touchSlopPx * 0.65f);
        this.swipeThreshold = Math.max(touchSlopPx * 3f, SWIPE_DP * density);
        this.swipeTrackThreshold = Math.max(touchSlopPx, SWIPE_TRACK_DP * density);
        this.tapDragRadius = Math.max(touchSlopPx * 4f, 36f * density);
        this.maxCentroidJump = MAX_CENTROID_JUMP_DP * density;
        this.pinchSlop = Math.max(touchSlopPx * 1.6f, PINCH_SLOP_DP * density);
        this.pinchMinSpan = PINCH_MIN_SPAN_DP * density;
        this.pinchFingerMin = Math.max(4f * density, touchSlopPx * 0.65f);
        this.longPressMs = longPressMs;
        minFlingSpeed = MIN_FLING_DP_PER_MS * density;
        maxFlingSpeed = MAX_FLING_DP_PER_MS * density;
        stopSpeed = STOP_DP_PER_MS * density;
    }

    int getMode() {
        return mode;
    }

    void setMode(int newMode) {
        if (this.mode == newMode) return;
        cancel();
        this.mode = newMode;
        lastTapTime = -1;
    }

    void setZoomEnabled(boolean enabled) {
        if (this.zoomEnabled == enabled) return;
        this.zoomEnabled = enabled;
        if (!enabled && state == ZOOMING) {
            sink.pinchZoomEnd();
            state = IGNORING;
        }
    }

    /** Whether the host follows a swipe as it moves (INPUT_FEATURES); otherwise one swipe per gesture. */
    void setSwipeTracking(boolean enabled) {
        if (swipeTracking == enabled) return;
        swipeTracking = enabled;
        if (!enabled && state == SWIPING) {
            emitSwipeTrack(Protocol.SWIPE_TRACK_CANCELLED, 0);
            state = IGNORING;
        }
    }

    /** The touched view's size: positions are reported as fractions of it. */
    void setViewSize(int width, int height) {
        viewWidth = Math.max(1, width);
        viewHeight = Math.max(1, height);
    }

    /**
     * One MotionEvent: getActionMasked(), getActionIndex(), and per pointer index getPointerId(),
     * getX(), getY(); time is getEventTime().
     */
    void onTouch(int action, int actionIndex, int count, int[] ids, float[] xs, float[] ys, long time) {
        if (count <= 0) return;
        // The deadline passed but its timer has not run yet: it still wins over this event.
        if (state == PENDING && !tapDragArmed && action != ACTION_DOWN && time >= downTime + longPressMs) onDeadline(time);
        switch (action) {
            case ACTION_DOWN:
                down(ids[0], xs[0], ys[0], time);
                break;
            case ACTION_POINTER_DOWN:
                if (actionIndex < count) pointerDown(actionIndex, count, ids, xs, ys);
                break;
            case ACTION_MOVE:
                move(count, ids, xs, ys, time);
                break;
            case ACTION_POINTER_UP:
                if (actionIndex < count) pointerUp(actionIndex, count, ids, xs, ys, time);
                break;
            case ACTION_UP:
                up(count, ids, xs, ys, time);
                break;
            case ACTION_CANCEL:
                cancel();
                break;
            default:
                break;
        }
    }

    /** When {@link #onDeadline} is due (the long press), or -1 when nothing is pending. */
    long nextDeadline() {
        return state == PENDING && !tapDragArmed ? downTime + longPressMs : -1;
    }

    void onDeadline(long now) {
        if (state != PENDING || tapDragArmed || now < downTime + longPressMs) return;
        state = IGNORING;
        lastTapTime = -1;
        sink.longPressed();
        if (mode == MODE_TRACKPAD) {
            clickHere(Protocol.BUTTON_RIGHT);
        } else {
            click(Protocol.BUTTON_RIGHT, downX, downY);
        }
    }

    /** True while a flick glides: call {@link #onFrame} every display frame until it is false. */
    boolean isAnimating() {
        return gliding;
    }

    void onFrame(long now) {
        if (!gliding) return;
        long dt = Math.min(now - glideLast, MAX_FRAME_MS);
        if (dt <= 0) return;
        glideLast = now;
        double decay = Math.pow(DECAY_PER_MS, dt);
        // Exact distance covered while the speed decays over dt.
        travelX += vx * (1 - decay) / DECAY_RATE;
        travelY += vy * (1 - decay) / DECAY_RATE;
        vx *= decay;
        vy *= decay;
        emitScroll(glideBegan ? Protocol.SCROLL_MOMENTUM : Protocol.SCROLL_MOMENTUM_BEGAN);
        glideBegan = true;
        if (Math.hypot(vx, vy) < stopSpeed || now - glideStart >= MAX_GLIDE_MS) {
            gliding = false;
            emitScroll(Protocol.SCROLL_MOMENTUM_ENDED);
        }
    }

    /**
     * Ends whatever is open, so the Mac never keeps a button held or a scroll going: on
     * ACTION_CANCEL, and when touch input stops (input state change, stream stop).
     */
    void cancel() {
        finishOpenGesture();
        stopGlide();
    }

    // ---- Touch phases ----

    private void down(int id, float x, float y, long time) {
        finishOpenGesture(); // an UP went missing
        stoppedGlide = gliding;
        stopGlide();
        state = PENDING;
        downTime = time;
        maxPointers = 1;
        primaryId = id;
        downX = lastX = x;
        downY = lastY = y;
        relTravelX = relTravelY = 0;
        relSentX = relSentY = 0;
        tapDragArmed = mode == MODE_TRACKPAD && !stoppedGlide && lastTapTime >= 0
                && time - lastTapTime <= DOUBLE_TAP_MS
                && Math.hypot(x - lastTapX, y - lastTapY) <= tapDragRadius;
        rememberStart(id, x, y);
        if (mode == MODE_TOUCH) {
            sink.pointer(Protocol.POINTER_MOVE, Protocol.BUTTON_LEFT, wireX(x), wireY(y)); // the cursor comes to the finger
        }
    }

    private void pointerDown(int index, int count, int[] ids, float[] xs, float[] ys) {
        rememberStart(ids[index], xs[index], ys[index]);
        switch (state) {
            case PENDING:
                tapDragArmed = false;
                lastTapTime = -1;
                enterMulti(count, ids, xs, ys, false);
                break;
            case MOVING_REL:
                // First finger slid slightly before the others touched (common with unbuffered
                // dispatch): upgrade seamlessly to scroll / 3-finger swipe without dropping it.
                lastTapTime = -1;
                enterMulti(count, ids, xs, ys, true);
                break;
            case SCROLLING:
                if (count >= 3) {
                    // Third finger arrived just after a 2-finger scroll started: end the scroll
                    // and switch cleanly to 3-finger swipe recognition.
                    emitScroll(Protocol.SCROLL_ENDED);
                    stopGlide();
                    enterMulti(count, ids, xs, ys, true);
                } else {
                    maxPointers = Math.max(maxPointers, count);
                    resetCentroid(count, xs, ys, -1);
                }
                break;
            case MULTI:
                int previousMax = maxPointers;
                maxPointers = Math.max(maxPointers, count);
                resetCentroid(count, xs, ys, -1);
                if (count == 2) {
                    resetSpan(xs, ys);
                } else {
                    startSpan = refSpan = 0;
                }
                if (maxPointers > previousMax && (!fingersMoved || maxPointers == 3)) {
                    tapX = centroidX;
                    tapY = centroidY;
                }
                break;
            case ZOOMING:
                if (count >= 3) {
                    sink.pinchZoomEnd();
                    enterMulti(count, ids, xs, ys, true);
                }
                break;
            default:
                break; // a drag keeps following its first finger; ignored stays ignored
        }
    }

    private void enterMulti(int count, int[] ids, float[] xs, float[] ys, boolean alreadyMoved) {
        state = MULTI;
        maxPointers = count;
        fingersMoved = alreadyMoved;
        travelX = travelY = 0;
        sentX = sentY = 0;
        for (int i = 0; i < count; i++) rememberStart(ids[i], xs[i], ys[i]);
        resetCentroid(count, xs, ys, -1);
        if (count == 2) {
            resetSpan(xs, ys);
        } else {
            startSpan = refSpan = 0;
        }
        tapX = centroidX;
        tapY = centroidY;
    }

    private void move(int count, int[] ids, float[] xs, float[] ys, long time) {
        switch (state) {
            case PENDING: {
                int i = indexOf(primaryId, count, ids);
                if (i < 0) return;
                lastX = xs[i];
                lastY = ys[i];
                if (Math.hypot(lastX - downX, lastY - downY) > slop) {
                    if (mode == MODE_TRACKPAD) {
                        double dist = Math.hypot(lastX - downX, lastY - downY);
                        // Wait briefly for a 2nd/3rd finger that lands slightly after the first,
                        // unless the user already moved deliberately far with one finger.
                        if (!tapDragArmed && time - downTime < MULTI_START_GRACE_MS && dist < slop * 2.5f) {
                            break;
                        }
                        relTravelX = lastX - downX;
                        relTravelY = lastY - downY;
                        if (tapDragArmed) {
                            state = DRAGGING_REL;
                            lastTapTime = -1;
                            sink.dragStarted();
                            sink.pointer(Protocol.POINTER_DOWN_DRAG_HERE, Protocol.BUTTON_LEFT, 0, 0);
                        } else {
                            state = MOVING_REL;
                        }
                        emitMoveRel();
                    } else {
                        state = DRAGGING;
                        sink.pointer(Protocol.POINTER_DOWN, Protocol.BUTTON_LEFT, wireX(downX), wireY(downY));
                        sink.pointer(Protocol.POINTER_MOVE, Protocol.BUTTON_LEFT, wireX(lastX), wireY(lastY));
                    }
                }
                break;
            }
            case DRAGGING: {
                int i = indexOf(primaryId, count, ids);
                if (i < 0 || (xs[i] == lastX && ys[i] == lastY)) return;
                lastX = xs[i];
                lastY = ys[i];
                sink.pointer(Protocol.POINTER_MOVE, Protocol.BUTTON_LEFT, wireX(lastX), wireY(lastY));
                break;
            }
            case MOVING_REL:
            case DRAGGING_REL: {
                int i = indexOf(primaryId, count, ids);
                if (i < 0 || (xs[i] == lastX && ys[i] == lastY)) return;
                relTravelX += xs[i] - lastX;
                relTravelY += ys[i] - lastY;
                lastX = xs[i];
                lastY = ys[i];
                emitMoveRel();
                break;
            }
            case MULTI: {
                track(count, xs, ys);
                for (int i = 0; i < count && !fingersMoved; i++) {
                    int id = ids[i];
                    if (id >= 0 && id < MAX_POINTER_ID && Math.hypot(xs[i] - startX[id], ys[i] - startY[id]) > slop) {
                        fingersMoved = true;
                    }
                }
                // Three fingers moving together trigger a Mac trackpad-style swipe once per gesture.
                if (maxPointers == 3 && count >= 3) {
                    double absX = Math.abs(travelX);
                    double absY = Math.abs(travelY);
                    if (swipeTracking) {
                        if (Math.max(absX, absY) >= swipeTrackThreshold) {
                            // The axis is fixed now, as on the Mac trackpad; the travel so far counts.
                            swipeAxis = absX >= absY ? Protocol.SWIPE_AXIS_HORIZONTAL : Protocol.SWIPE_AXIS_VERTICAL;
                            state = SWIPING;
                            sampleCount = 0;
                            addSample(time);
                            emitSwipeTrack(Protocol.SWIPE_TRACK_BEGAN, 0);
                        }
                        break;
                    }
                    if (Math.max(absX, absY) >= swipeThreshold) {
                        int direction;
                        if (absX >= absY) {
                            direction = travelX < 0 ? Protocol.SWIPE_LEFT : Protocol.SWIPE_RIGHT;
                        } else {
                            direction = travelY < 0 ? Protocol.SWIPE_UP : Protocol.SWIPE_DOWN;
                        }
                        state = IGNORING;
                        sink.swipe(3, direction, wireX(tapX), wireY(tapY));
                        break;
                    }
                }
                // Two fingers pinching (when enabled) zoom locally without scrolling the Mac.
                // Require both fingers to move in genuinely opposite directions so staggered or
                // uneven parallel two-finger scrolls never get hijacked as zoom.
                if (zoomEnabled && maxPointers == 2 && count == 2) {
                    float span = twoFingerSpan(xs, ys);
                    if (span >= pinchMinSpan) {
                        if (startSpan < pinchMinSpan) {
                            startSpan = refSpan = span;
                            rememberStart(ids[0], xs[0], ys[0]);
                            rememberStart(ids[1], xs[1], ys[1]);
                        } else {
                            float spanDelta = Math.abs(span - startSpan);
                            float spanStep = Math.abs(span - refSpan);
                            double centroidTravel = Math.hypot(travelX, travelY);
                            if (spanStep <= maxCentroidJump * 2f && spanDelta > pinchSlop
                                    && spanDelta > centroidTravel * PINCH_DOMINANCE_RATIO
                                    && isOppositePinchMotion(ids, xs, ys)) {
                                state = ZOOMING;
                                float scaleFactor = span / refSpan;
                                refSpan = span;
                                sink.pinchZoom(scaleFactor, centroidX, centroidY, 0, 0);
                                break;
                            }
                        }
                    }
                }
                // Two fingers moving together scroll; apart or together (a pinch) they do not.
                if (maxPointers == 2 && count >= 2 && Math.hypot(travelX, travelY) > scrollSlop) {
                    state = SCROLLING;
                    sampleCount = 0;
                    addSample(time);
                    emitScroll(Protocol.SCROLL_BEGAN); // carries the travel so far: nothing is lost
                }
                break;
            }
            case SWIPING:
                if (track(count, xs, ys)) {
                    addSample(time);
                    emitSwipeTrack(Protocol.SWIPE_TRACK_CHANGED, 0);
                }
                break;
            case SCROLLING:
                if (track(count, xs, ys)) {
                    addSample(time);
                    emitScroll(Protocol.SCROLL_CHANGED);
                }
                break;
            case ZOOMING:
                if (count == 2) {
                    float prevX = refX;
                    float prevY = refY;
                    if (!centroid(count, xs, ys, -1)) break;
                    float panDx = centroidX - prevX;
                    float panDy = centroidY - prevY;
                    float span = twoFingerSpan(xs, ys);
                    if (Math.hypot(panDx, panDy) > maxCentroidJump || span < pinchMinSpan) break;
                    float spanStep = Math.abs(span - refSpan);
                    if (spanStep > maxCentroidJump * 2f) break;
                    float scaleFactor = refSpan >= pinchMinSpan ? span / refSpan : 1f;
                    refX = centroidX;
                    refY = centroidY;
                    refSpan = span;
                    if (Math.abs(scaleFactor - 1f) > 0.002f || Math.hypot(panDx, panDy) > 0.5f) {
                        sink.pinchZoom(scaleFactor, centroidX, centroidY, panDx, panDy);
                    }
                }
                break;
            default:
                break;
        }
    }

    private void pointerUp(int index, int count, int[] ids, float[] xs, float[] ys, long time) {
        move(count, ids, xs, ys, time); // where the fingers were as one lifted
        switch (state) {
            case DRAGGING:
                if (ids[index] == primaryId) {
                    sink.pointer(Protocol.POINTER_UP, Protocol.BUTTON_LEFT, wireX(lastX), wireY(lastY));
                    state = IGNORING;
                }
                break;
            case DRAGGING_REL:
                if (ids[index] == primaryId) {
                    sink.pointer(Protocol.POINTER_UP_HERE, Protocol.BUTTON_LEFT, 0, 0);
                    state = IGNORING;
                }
                break;
            case MULTI:
            case SCROLLING:
                resetCentroid(count, xs, ys, index); // the rest carry on without a jump
                break;
            case ZOOMING:
                // Avoid a stray click/scroll from the remaining finger when a pinch ends.
                sink.pinchZoomEnd();
                state = IGNORING;
                break;
            case SWIPING:
                // As on the trackpad, lifting a finger ends the swipe: the release decides.
                endSwipe(time);
                state = IGNORING;
                break;
            default:
                break;
        }
    }

    private void up(int count, int[] ids, float[] xs, float[] ys, long time) {
        move(count, ids, xs, ys, time);
        switch (state) {
            case PENDING:
                if (!stoppedGlide) {
                    if (mode == MODE_TRACKPAD) {
                        clickHere(Protocol.BUTTON_LEFT);
                        if (tapDragArmed) {
                            lastTapTime = -1;
                        } else {
                            lastTapTime = time;
                            lastTapX = downX;
                            lastTapY = downY;
                        }
                    } else {
                        click(Protocol.BUTTON_LEFT, downX, downY);
                    }
                }
                break;
            case DRAGGING:
                sink.pointer(Protocol.POINTER_UP, Protocol.BUTTON_LEFT, wireX(lastX), wireY(lastY));
                break;
            case DRAGGING_REL:
                sink.pointer(Protocol.POINTER_UP_HERE, Protocol.BUTTON_LEFT, 0, 0);
                break;
            case MOVING_REL:
                lastTapTime = -1;
                break;
            case MULTI:
                if (!fingersMoved && time - downTime <= MULTI_TAP_MS) {
                    if (maxPointers == 2) {
                        if (mode == MODE_TRACKPAD) {
                            clickHere(Protocol.BUTTON_RIGHT);
                        } else {
                            click(Protocol.BUTTON_RIGHT, tapX, tapY);
                        }
                    } else if (maxPointers == 3) {
                        sink.toggleHud();
                    }
                }
                break;
            case SCROLLING:
                emitScroll(Protocol.SCROLL_ENDED);
                if (releaseVelocity(time)) startGlide(time);
                break;
            case ZOOMING:
                sink.pinchZoomEnd();
                break;
            case SWIPING:
                endSwipe(time);
                break;
            default:
                break;
        }
        state = IDLE;
    }

    // ---- Helpers ----

    private void finishOpenGesture() {
        if (state == DRAGGING) {
            sink.pointer(Protocol.POINTER_UP, Protocol.BUTTON_LEFT, wireX(lastX), wireY(lastY));
        } else if (state == DRAGGING_REL) {
            sink.pointer(Protocol.POINTER_UP_HERE, Protocol.BUTTON_LEFT, 0, 0);
        } else if (state == SCROLLING) {
            emitScroll(Protocol.SCROLL_ENDED);
        } else if (state == ZOOMING) {
            sink.pinchZoomEnd();
        } else if (state == SWIPING) {
            emitSwipeTrack(Protocol.SWIPE_TRACK_CANCELLED, 0); // snaps the Space back
        }
        tapDragArmed = false;
        state = IDLE;
    }

    private void click(int button, float x, float y) {
        int wx = wireX(x);
        int wy = wireY(y);
        sink.pointer(Protocol.POINTER_DOWN, button, wx, wy);
        sink.pointer(Protocol.POINTER_UP, button, wx, wy);
    }

    private void clickHere(int button) {
        sink.pointer(Protocol.POINTER_DOWN_HERE, button, 0, 0);
        sink.pointer(Protocol.POINTER_UP_HERE, button, 0, 0);
    }

    private void emitMoveRel() {
        long totalX = Math.round(relTravelX / viewWidth * Protocol.INPUT_FULL_SCALE);
        long totalY = Math.round(relTravelY / viewHeight * Protocol.INPUT_FULL_SCALE);
        int dx = clampS16(totalX - relSentX);
        int dy = clampS16(totalY - relSentY);
        if (dx == 0 && dy == 0) return;
        relSentX += dx;
        relSentY += dy;
        sink.moveRel(dx, dy);
    }

    private void rememberStart(int id, float x, float y) {
        if (id < 0 || id >= MAX_POINTER_ID) return;
        startX[id] = x;
        startY[id] = y;
    }

    private static int indexOf(int id, int count, int[] ids) {
        for (int i = 0; i < count; i++) {
            if (ids[i] == id) return i;
        }
        return -1;
    }

    /** Centroid of the fingers, leaving out index {@code skip} (one that is lifting). */
    private boolean centroid(int count, float[] xs, float[] ys, int skip) {
        float sx = 0;
        float sy = 0;
        int n = 0;
        for (int i = 0; i < count; i++) {
            if (i == skip) continue;
            sx += xs[i];
            sy += ys[i];
            n++;
        }
        if (n == 0) return false;
        centroidX = sx / n;
        centroidY = sy / n;
        return true;
    }

    /** A finger came or went: measure from the new centroid, so the scroll does not jump. */
    private void resetCentroid(int count, float[] xs, float[] ys, int skip) {
        if (!centroid(count, xs, ys, skip)) return;
        refX = centroidX;
        refY = centroidY;
    }

    private void resetSpan(float[] xs, float[] ys) {
        float span = twoFingerSpan(xs, ys);
        startSpan = refSpan = span >= pinchMinSpan ? span : 0;
    }

    private static float twoFingerSpan(float[] xs, float[] ys) {
        return (float) Math.hypot(xs[1] - xs[0], ys[1] - ys[0]);
    }

    private boolean isOppositePinchMotion(int[] ids, float[] xs, float[] ys) {
        int id0 = ids[0];
        int id1 = ids[1];
        if (id0 < 0 || id0 >= MAX_POINTER_ID || id1 < 0 || id1 >= MAX_POINTER_ID) return false;
        float v0x = xs[0] - startX[id0];
        float v0y = ys[0] - startY[id0];
        float v1x = xs[1] - startX[id1];
        float v1y = ys[1] - startY[id1];
        double mag0 = Math.hypot(v0x, v0y);
        double mag1 = Math.hypot(v1x, v1y);
        if (mag0 < pinchFingerMin || mag1 < pinchFingerMin) return false;
        double cos = (v0x * v1x + v0y * v1y) / (mag0 * mag1);
        return cos < PINCH_OPPOSITE_COS;
    }

    /** Adds the centroid's movement to the travel; true if it moved. */
    private boolean track(int count, float[] xs, float[] ys) {
        if (!centroid(count, xs, ys, -1)) return false;
        float dx = centroidX - refX;
        float dy = centroidY - refY;
        refX = centroidX;
        refY = centroidY;
        if (dx == 0 && dy == 0) return false;
        // Ignore implausible single-sample teleports caused by merged/swapped touch slots.
        if (Math.hypot(dx, dy) > maxCentroidJump) return false;
        travelX += dx;
        travelY += dy;
        return true;
    }

    /**
     * Sends the travel not reported yet, in whole wire units. Working from the running total means
     * rounding never adds up to drift.
     */
    private void emitScroll(int phase) {
        long totalX = Math.round(travelX / viewWidth * Protocol.INPUT_FULL_SCALE);
        long totalY = Math.round(travelY / viewHeight * Protocol.INPUT_FULL_SCALE);
        int dx = clampS16(totalX - sentX);
        int dy = clampS16(totalY - sentY);
        sentX += dx;
        sentY += dy;
        int wirePhase = phase == Protocol.SCROLL_BEGAN && mode == MODE_TRACKPAD ? Protocol.SCROLL_BEGAN_AT_CURSOR : phase;
        sink.scroll(wirePhase, dx, dy, wireX(centroidX), wireY(centroidY));
    }

    /** Travel along the swipe's axis in wire units; changes are sent only when that number moves. */
    private void emitSwipeTrack(int phase, int velocity) {
        boolean horizontal = swipeAxis == Protocol.SWIPE_AXIS_HORIZONTAL;
        double along = horizontal ? travelX / viewWidth : travelY / viewHeight;
        long travel = Math.round(along * Protocol.INPUT_FULL_SCALE);
        if (phase == Protocol.SWIPE_TRACK_CHANGED && travel == swipeSent) return;
        swipeSent = travel;
        int clamped = (int) Math.max(Integer.MIN_VALUE, Math.min(Integer.MAX_VALUE, travel));
        sink.swipeTrack(phase, swipeAxis, clamped, velocity, wireX(tapX), wireY(tapY));
    }

    /** The fingers lifted: send the release speed along the axis (0 if they had come to rest). */
    private void endSwipe(long time) {
        int velocity = 0;
        if (releaseVelocity(time)) {
            boolean horizontal = swipeAxis == Protocol.SWIPE_AXIS_HORIZONTAL;
            double perMs = horizontal ? vx / viewWidth : vy / viewHeight;
            velocity = (int) Math.max(-50L * Protocol.INPUT_FULL_SCALE,
                    Math.min(50L * Protocol.INPUT_FULL_SCALE, Math.round(perMs * 1000 * Protocol.INPUT_FULL_SCALE)));
        }
        emitSwipeTrack(Protocol.SWIPE_TRACK_ENDED, velocity);
    }

    private void addSample(long time) {
        sampleT[sampleHead] = time;
        sampleX[sampleHead] = travelX;
        sampleY[sampleHead] = travelY;
        sampleHead = (sampleHead + 1) % SAMPLES;
        if (sampleCount < SAMPLES) sampleCount++;
        lastMoveTime = time;
    }

    /** Least-squares finger velocity at release, px per ms; false if the fingers had come to rest. */
    private boolean releaseVelocity(long now) {
        if (sampleCount < 2 || now - lastMoveTime > VELOCITY_STALE_MS) return false;
        double n = 0;
        double st = 0;
        double sx = 0;
        double sy = 0;
        double stt = 0;
        double stx = 0;
        double sty = 0;
        for (int k = 0; k < sampleCount; k++) {
            int i = (sampleHead - 1 - k + SAMPLES) % SAMPLES;
            double t = sampleT[i] - now;
            if (t < -VELOCITY_WINDOW_MS) break;
            n++;
            st += t;
            sx += sampleX[i];
            sy += sampleY[i];
            stt += t * t;
            stx += t * sampleX[i];
            sty += t * sampleY[i];
        }
        double den = n * stt - st * st;
        if (n < 2 || den < 1e-9) return false;
        vx = (n * stx - st * sx) / den;
        vy = (n * sty - st * sy) / den;
        return true;
    }

    private void startGlide(long time) {
        double speed = Math.hypot(vx, vy);
        if (speed < minFlingSpeed) return;
        if (speed > maxFlingSpeed) {
            vx *= maxFlingSpeed / speed;
            vy *= maxFlingSpeed / speed;
        }
        gliding = true;
        glideBegan = false;
        glideStart = glideLast = time;
    }

    private void stopGlide() {
        if (!gliding) return;
        gliding = false;
        if (glideBegan) emitScroll(Protocol.SCROLL_MOMENTUM_ENDED);
    }

    private int wireX(float x) {
        return Protocol.toInputPosition(x, viewWidth);
    }

    private int wireY(float y) {
        return Protocol.toInputPosition(y, viewHeight);
    }

    private static int clampS16(long value) {
        return (int) Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, value));
    }
}
