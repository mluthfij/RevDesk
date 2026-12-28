package com.revdesk.client;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothClass;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.content.Context;
import android.util.Log;

import java.lang.reflect.Method;
import java.util.Collections;
import java.util.List;

/**
 * The tablet's Bluetooth adapter and its HID host profile (keyboards and mice).
 *
 * <p>Pairing uses public API ({@link BluetoothDevice#createBond()}). Connecting the HID profile
 * and forgetting a device are not public on Android 7, so they go through the hidden
 * BluetoothInputDevice proxy and {@code removeBond} by reflection, as the Settings app does;
 * both need only BLUETOOTH_ADMIN, which the app holds. If reflection fails, the user is pointed
 * at Android's Bluetooth settings instead.
 */
final class BluetoothHid {
    private static final String TAG = "RevDeskBt";
    /** BluetoothProfile.INPUT_DEVICE (hidden constant, HID host profile). */
    static final int PROFILE_INPUT_DEVICE = 4;
    /** BluetoothInputDevice.ACTION_CONNECTION_STATE_CHANGED (hidden constant). */
    static final String ACTION_HID_CONNECTION_STATE_CHANGED =
            "android.bluetooth.input.profile.action.CONNECTION_STATE_CHANGED";

    interface Listener {
        /** The HID profile proxy came up or went away: connection states may have changed. */
        void onHidProfileChanged();
    }

    final BluetoothAdapter adapter;
    private final Listener listener;
    private BluetoothProfile hid;

    BluetoothHid(Context context, Listener listener) {
        BluetoothManager manager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
        this.adapter = manager == null ? null : manager.getAdapter();
        this.listener = listener;
    }

    boolean isAvailable() {
        return adapter != null;
    }

    /** Binds the HID profile proxy; call again after Bluetooth turns on. */
    void open(Context context) {
        if (adapter == null || hid != null) return;
        try {
            adapter.getProfileProxy(context.getApplicationContext(), new BluetoothProfile.ServiceListener() {
                @Override
                public void onServiceConnected(int profile, BluetoothProfile proxy) {
                    hid = proxy;
                    listener.onHidProfileChanged();
                }

                @Override
                public void onServiceDisconnected(int profile) {
                    hid = null;
                    listener.onHidProfileChanged();
                }
            }, PROFILE_INPUT_DEVICE);
        } catch (RuntimeException e) {
            Log.w(TAG, "HID profile proxy unavailable", e);
        }
    }

    void close() {
        if (adapter != null && hid != null) {
            try {
                adapter.closeProfileProxy(PROFILE_INPUT_DEVICE, hid);
            } catch (RuntimeException e) {
                Log.w(TAG, "closeProfileProxy", e);
            }
        }
        hid = null;
    }

    boolean hasHidProfile() {
        return hid != null;
    }

    /** BluetoothProfile.STATE_* of the HID link, or STATE_DISCONNECTED when unknown. */
    int connectionState(BluetoothDevice device) {
        if (hid == null) return BluetoothProfile.STATE_DISCONNECTED;
        try {
            return hid.getConnectionState(device);
        } catch (RuntimeException e) {
            return BluetoothProfile.STATE_DISCONNECTED;
        }
    }

    List<BluetoothDevice> connectedDevices() {
        if (hid == null) return Collections.emptyList();
        try {
            return hid.getConnectedDevices();
        } catch (RuntimeException e) {
            return Collections.emptyList();
        }
    }

    /** Asks the HID profile to connect; false if this Android hides the call. */
    boolean connect(BluetoothDevice device) {
        return invokeOnProxy("connect", device);
    }

    boolean disconnect(BluetoothDevice device) {
        return invokeOnProxy("disconnect", device);
    }

    /** Forgets a paired device (BluetoothDevice.removeBond, hidden). */
    static boolean removeBond(BluetoothDevice device) {
        try {
            Method m = BluetoothDevice.class.getMethod("removeBond");
            Object ok = m.invoke(device);
            return Boolean.TRUE.equals(ok);
        } catch (ReflectiveOperationException | RuntimeException e) {
            Log.w(TAG, "removeBond", e);
            return false;
        }
    }

    private boolean invokeOnProxy(String name, BluetoothDevice device) {
        BluetoothProfile proxy = hid;
        if (proxy == null) return false;
        try {
            Method m = proxy.getClass().getMethod(name, BluetoothDevice.class);
            Object ok = m.invoke(proxy, device);
            return Boolean.TRUE.equals(ok);
        } catch (ReflectiveOperationException | RuntimeException e) {
            Log.w(TAG, "HID " + name, e);
            return false;
        }
    }

    /** BluetoothKinds.KIND_* for a device. */
    static int kindOf(BluetoothDevice device, BluetoothClass btClass) {
        String name;
        try {
            name = device.getName();
        } catch (RuntimeException e) {
            name = null;
        }
        if (btClass == null) {
            try {
                btClass = device.getBluetoothClass();
            } catch (RuntimeException e) {
                btClass = null;
            }
        }
        return BluetoothKinds.kind(btClass == null ? -1 : btClass.getDeviceClass(), name);
    }
}
