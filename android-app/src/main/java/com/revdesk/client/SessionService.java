package com.revdesk.client;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.os.IBinder;
import android.util.Log;

/**
 * Keeps a stream's session with the Mac alive while RevDesk is out of sight (another app, Home, the
 * screen off): as a foreground service it holds the process at foreground priority, so Android
 * neither kills nor freezes it and the connection stays logged in. Coming back then shows the Mac
 * again at once instead of connecting and verifying the PIN anew.
 *
 * <p>The session itself lives in MainActivity; this service only carries the notification and hears
 * when RevDesk is closed from Recents, which ends the session. Everything here runs on the main
 * thread.
 */
public final class SessionService extends Service {
    private static final String TAG = "RevDesk";
    private static final String CHANNEL_ID = "session";
    private static final int NOTIFICATION_ID = 1;
    private static final String ACTION_DISCONNECT = "com.revdesk.client.action.DISCONNECT";

    /** What MainActivity does when the session is ended from outside it. */
    interface Controller {
        /** "Disconnect" in the notification. */
        void onDisconnectRequested();

        /** RevDesk was swiped away in Recents: the session ends with it. */
        void onTaskRemoved();
    }

    private static Controller controller;
    private static String title = "RevDesk";
    private static String text = "";
    /** startForeground succeeded and the service has not been destroyed since. */
    private static boolean inForeground;
    /**
     * Started, but onStartCommand has not run yet. Android crashes an app whose service, started with
     * startForegroundService, is stopped before it called startForeground (a wrong PIN over the USB
     * cable ends a session within milliseconds), so a stop then waits for onStartCommand.
     */
    private static boolean starting;
    private static boolean stopWanted;

    static void setController(Controller c) {
        controller = c;
    }

    static void clearController(Controller c) {
        if (controller == c) controller = null;
    }

    /**
     * Starts the service, or refreshes it (the microphone or camera may have been allowed since).
     * Only while RevDesk is in the foreground: Android 12+ refuses it from the background. Returns
     * false if Android refused.
     */
    static boolean start(Context context, String newTitle, String newText) {
        title = newTitle;
        text = newText;
        stopWanted = false;
        Intent intent = new Intent(context, SessionService.class);
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                context.startForegroundService(intent);
            } else {
                context.startService(intent);
            }
            starting = true;
            return true;
        } catch (RuntimeException e) { // background start refused (API 31+), or a ROM's own limits
            Log.w(TAG, "Could not start background session", e);
            return false;
        }
    }

    /** New words for the notification of a running session. Safe from the background. */
    static void update(Context context, String newTitle, String newText) {
        if (newTitle.equals(title) && newText.equals(text)) return;
        title = newTitle;
        text = newText;
        if (!inForeground) return; // onStartCommand shows these
        NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        if (manager != null) manager.notify(NOTIFICATION_ID, build(context));
    }

    static void stop(Context context) {
        if (starting) {
            stopWanted = true; // onStartCommand goes to the foreground first, then stops
            return;
        }
        context.stopService(new Intent(context, SessionService.class));
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_DISCONNECT.equals(intent.getAction())) {
            Controller c = controller;
            if (c != null) {
                c.onDisconnectRequested(); // ends the session, which stops this service
            } else {
                stopSelf();
            }
            return START_NOT_STICKY;
        }
        starting = false;
        boolean foreground = goForeground();
        // A later start (a new session) keeps the service: stopSelfResult then refuses.
        if ((!foreground || stopWanted) && stopSelfResult(startId)) stopWanted = false;
        return START_NOT_STICKY;
    }

    private boolean goForeground() {
        Notification notification = build(this);
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                try {
                    startForeground(NOTIFICATION_ID, notification, foregroundTypes());
                } catch (RuntimeException e) {
                    // Android 14+ refuses a microphone or camera type it does not allow right now.
                    Log.w(TAG, "Session service without microphone or camera types", e);
                    startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
                }
            } else {
                startForeground(NOTIFICATION_ID, notification);
            }
            inForeground = true;
            return true;
        } catch (RuntimeException e) {
            Log.w(TAG, "Android rejected the session service", e);
            return false;
        }
    }

    /**
     * A network link to the Mac, plus the microphone and camera the Mac may use meanwhile: from
     * Android 11 those keep working out of sight only under a service of their type.
     */
    private int foregroundTypes() {
        int types = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE;
        if (Build.VERSION.SDK_INT >= 30) {
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                types |= ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
            }
            if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                types |= ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA;
            }
        }
        return types;
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        Controller c = controller;
        if (c != null) c.onTaskRemoved();
        stopSelf();
    }

    @Override
    public void onDestroy() {
        inForeground = false;
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    // Notification.Builder(Context) and setPriority are deprecated from API 26, where channels
    // replace them; the SM-T285 runs API 25.
    @SuppressWarnings("deprecation")
    private static Notification build(Context context) {
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= 26) {
            NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
            if (manager != null && manager.getNotificationChannel(CHANNEL_ID) == null) {
                NotificationChannel channel = new NotificationChannel(CHANNEL_ID, "Mac display session",
                        NotificationManager.IMPORTANCE_LOW);
                channel.setDescription("Stay connected to the Mac while RevDesk is in the background.");
                channel.setShowBadge(false);
                manager.createNotificationChannel(channel);
            }
            builder = new Notification.Builder(context, CHANNEL_ID);
        } else {
            builder = new Notification.Builder(context).setPriority(Notification.PRIORITY_LOW);
        }
        int immutable = PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT;
        // Like the launcher icon: brings the running RevDesk back instead of starting another.
        Intent open = new Intent(context, MainActivity.class)
                .setAction(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent openIntent = PendingIntent.getActivity(context, 0, open, immutable);
        PendingIntent disconnectIntent = PendingIntent.getService(context, 1,
                new Intent(context, SessionService.class).setAction(ACTION_DISCONNECT), immutable);
        Icon icon = Icon.createWithResource(context, R.drawable.ic_stat_session);
        return builder
                .setSmallIcon(R.drawable.ic_stat_session)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(openIntent)
                .addAction(new Notification.Action.Builder(icon, "Disconnect", disconnectIntent).build())
                .setCategory(Notification.CATEGORY_SERVICE)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .build();
    }
}
