package my.app.client;

import android.Manifest;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;

import inout.Protocol;

/**
 * Runtime permission gate for the client.
 *
 * Commands arrive on a socket, often while the app is in the background, and a
 * Service cannot request a runtime permission itself. This class maps each
 * command that touches a protected API to the permission it needs, checks it at
 * the point of use, and hands the request to PermissionActivity. The command is
 * replayed once the permission is granted; if it is denied the caller gets an
 * error packet instead of a SecurityException.
 *
 * Outcomes are persisted in the "permissions" preferences file, so a permission
 * the user permanently refused is not requested again and opens app settings
 * instead.
 */
public final class PermissionBroker {

    public static final String PREFS = "permissions";
    public static final String EXTRA_PERMISSION = "my.app.client.extra.PERMISSION";
    public static final int REQUEST_CODE = 4100;
    public static final int NOTIFICATION_REQUEST_CODE = 4101;

    private static final String STATE_PREFIX = "state:";

    private static boolean foreground;
    private static Pending pending;

    private static final class Pending {
        final ClientListener client;
        final Runnable replay;

        Pending(ClientListener client, Runnable replay) {
            this.client = client;
            this.replay = replay;
        }
    }

    private PermissionBroker() {
    }

    /** True while one of our activities is resumed; permission dialogs need it. */
    public static void setForeground(boolean value) {
        foreground = value;
    }

    /**
     * Returns true when the command may run now. Otherwise it either starts a
     * permission request (the command is replayed on success) or sends an error
     * packet, and returns false.
     */
    public static boolean ensure(ClientListener client, short command, Runnable replay) {
        String permission = permissionFor(command);
        if (permission == null || isGranted(client, permission)) {
            return true;
        }

        String state = stateOf(client, permission);
        if ("blocked".equals(state)) {
            client.sendError(capability(permission) + " permission is blocked; enable it in Settings");
            openSettings(client);
            return false;
        }

        if (pending != null) {
            client.sendError("A permission request is already in progress");
            return false;
        }

        // Android 12+ drops activity starts from the background, so ask only
        // while the app is visible; otherwise report the error deterministically.
        if (!foreground) {
            client.sendError(capability(permission)
                    + " permission is not granted; open the app to allow it");
            return false;
        }

        pending = new Pending(client, replay);
        client.sendInformation("Requesting " + capability(permission) + " permission");

        Intent request = new Intent(client, PermissionActivity.class);
        request.putExtra(EXTRA_PERMISSION, permission);
        request.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            client.startActivity(request);
        } catch (RuntimeException e) {
            pending = null;
            client.sendError(capability(permission)
                    + " permission is not granted; open the app to allow it");
        }
        return false;
    }

    /** Called by PermissionActivity with the user's answer. */
    static void onResult(Context context, String permission, boolean granted, boolean canAskAgain) {
        Pending request = pending;
        pending = null;

        if (granted) {
            setState(context, permission, "granted");
            replay(request, permission);
            return;
        }

        setState(context, permission, canAskAgain ? "denied" : "blocked");
        if (request != null) {
            if (canAskAgain) {
                request.client.sendError(capability(permission) + " permission denied");
            } else {
                request.client.sendError(capability(permission)
                        + " permission blocked; enable it in Settings");
            }
        }
        if (!canAskAgain) {
            openSettings(context);
        }
    }

    /** POST_NOTIFICATIONS is only a runtime permission from API 33. */
    public static void requestPostNotifications(Activity activity) {
        if (Build.VERSION.SDK_INT < 33) {
            return;
        }
        String permission = Manifest.permission.POST_NOTIFICATIONS;
        if (activity.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            setState(activity, permission, "granted");
            return;
        }
        if ("blocked".equals(stateOf(activity, permission))) {
            return;
        }
        activity.requestPermissions(new String[]{permission}, NOTIFICATION_REQUEST_CODE);
    }

    static void onNotificationResult(Context context, boolean granted, boolean canAskAgain) {
        String permission = Manifest.permission.POST_NOTIFICATIONS;
        if (granted) {
            setState(context, permission, "granted");
            return;
        }
        setState(context, permission, canAskAgain ? "denied" : "blocked");
        if (!canAskAgain) {
            openSettings(context);
        }
    }

    private static void replay(Pending request, String permission) {
        if (request == null) {
            return;
        }
        try {
            request.replay.run();
        } catch (RuntimeException e) {
            try {
                request.client.sendError("Command failed after "
                        + capability(permission) + " permission was granted: " + e.getMessage());
            } catch (RuntimeException ignored) {
                // The connection is gone; nothing left to report to.
            }
        }
    }

    private static String permissionFor(short command) {
        // Protocol constants are not compile-time constants, so this cannot be a switch.
        if (command == Protocol.GET_SMS) return Manifest.permission.READ_SMS;
        if (command == Protocol.MONITOR_SMS) return Manifest.permission.RECEIVE_SMS;
        if (command == Protocol.SEND_SMS) return Manifest.permission.SEND_SMS;
        if (command == Protocol.GET_CALL_LOGS) return Manifest.permission.READ_CALL_LOG;
        if (command == Protocol.MONITOR_CALL) return Manifest.permission.READ_PHONE_STATE;
        if (command == Protocol.GET_ADV_INFORMATIONS) return Manifest.permission.READ_PHONE_STATE;
        if (command == Protocol.GET_CONTACTS) return Manifest.permission.READ_CONTACTS;
        if (command == Protocol.GET_GPS) return Manifest.permission.ACCESS_FINE_LOCATION;
        if (command == Protocol.GET_GPS_STREAM) return Manifest.permission.ACCESS_FINE_LOCATION;
        if (command == Protocol.GET_PICTURE) return Manifest.permission.CAMERA;
        if (command == Protocol.GET_SOUND_STREAM) return Manifest.permission.RECORD_AUDIO;
        if (command == Protocol.LIST_DIR) return Manifest.permission.READ_EXTERNAL_STORAGE;
        if (command == Protocol.GET_FILE) return Manifest.permission.READ_EXTERNAL_STORAGE;
        if (command == Protocol.GIVE_CALL) return Manifest.permission.CALL_PHONE;
        return null;
    }

    private static boolean isGranted(Context context, String permission) {
        // Scoped storage (M5) replaces the legacy external storage permission,
        // and from API 33 the system no longer grants it at all.
        if (Manifest.permission.READ_EXTERNAL_STORAGE.equals(permission)
                && Build.VERSION.SDK_INT >= 33) {
            return true;
        }
        return context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }

    private static String capability(String permission) {
        if (permission == null) {
            return "Unknown";
        }
        int dot = permission.lastIndexOf('.');
        String name = dot >= 0 ? permission.substring(dot + 1) : permission;
        return name.replace('_', ' ').toLowerCase();
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    private static String stateOf(Context context, String permission) {
        return prefs(context).getString(STATE_PREFIX + permission, null);
    }

    private static void setState(Context context, String permission, String state) {
        prefs(context).edit().putString(STATE_PREFIX + permission, state).apply();
    }

    private static void openSettings(Context context) {
        try {
            Intent settings = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", context.getPackageName(), null));
            settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(settings);
        } catch (RuntimeException ignored) {
            // Some devices have no settings activity; the error packet already explains it.
        }
    }
}
