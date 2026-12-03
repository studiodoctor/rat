#!/usr/bin/env bash
# M3: runtime permissions requested at the point of use.
# Run from the repository root: bash m3-permissions.sh
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Preconditions ----------------------------------------------------------
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "run this from the rat repo root"
[ -f app/src/main/AndroidManifest.xml ] || die "app/src/main/AndroidManifest.xml not found; M2 must be checked out first"
for c in git java python3; do command -v "$c" >/dev/null || die "$c not found on PATH"; done

JAVA_MAJOR=$(java -version 2>&1 | awk -F'"' '/version/ {print $2}' | cut -d. -f1)
[ "$JAVA_MAJOR" = "17" ] || die "JDK 17 required, found Java $JAVA_MAJOR"

[ -n "${ANDROID_HOME:-}" ] || die "ANDROID_HOME is not set"
[ -d "$ANDROID_HOME/platforms/android-35" ] || die "Android platform 35 missing under $ANDROID_HOME"

AAPT="${AAPT:-$(find "$ANDROID_HOME/build-tools" -maxdepth 2 -type f -name aapt 2>/dev/null | sort -V | tail -1 || true)}"
[ -n "$AAPT" ] && [ -x "$AAPT" ] || die "aapt not found under $ANDROID_HOME/build-tools"

# --- Branch M3 on top of M2 -------------------------------------------------
git fetch origin
git show-ref --verify --quiet refs/remotes/origin/M2 || die "origin/M2 missing; push M2 first"

git checkout M2
git pull --ff-only origin M2

if git show-ref --verify --quiet refs/heads/M3; then
  git checkout M3
else
  git checkout -b M3
fi

# --- New: PermissionBroker --------------------------------------------------
cat > app/src/main/java/my/app/client/PermissionBroker.java <<'JAVA'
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
JAVA

# --- New: PermissionActivity ------------------------------------------------
cat > app/src/main/java/my/app/client/PermissionActivity.java <<'JAVA'
package my.app.client;

import android.app.Activity;
import android.content.pm.PackageManager;
import android.os.Bundle;

/**
 * Invisible activity that owns a single runtime permission request. A Service
 * cannot call requestPermissions, so PermissionBroker starts this and this
 * reports the answer back to the broker.
 */
public class PermissionActivity extends Activity {

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        String permission = getIntent().getStringExtra(PermissionBroker.EXTRA_PERMISSION);
        if (permission == null
                || checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) {
            finish();
            return;
        }
        requestPermissions(new String[]{permission}, PermissionBroker.REQUEST_CODE);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        if (requestCode == PermissionBroker.REQUEST_CODE && permissions.length > 0) {
            boolean granted = grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            boolean canAskAgain = shouldShowRequestPermissionRationale(permissions[0]);
            PermissionBroker.onResult(this, permissions[0], granted, canAskAgain);
        }
        finish();
    }

    @Override
    protected void onResume() {
        super.onResume();
        PermissionBroker.setForeground(true);
    }

    @Override
    protected void onPause() {
        PermissionBroker.setForeground(false);
        super.onPause();
    }
}
JAVA

# --- Patch the existing sources --------------------------------------------
python3 - <<'PY'
import pathlib, re, sys
import xml.etree.ElementTree as ET

root = pathlib.Path(".")

def read(p):
    return (root / p).read_text(encoding="utf-8")

def write(p, s):
    (root / p).write_text(s, encoding="utf-8")

def replace(text, old, new, label, count=1):
    if old not in text:
        sys.exit("anchor not found: " + label)
    if text.count(old) != count:
        sys.exit("anchor found %d times (expected %d): %s" % (text.count(old), count, label))
    return text.replace(old, new, count)

# --- ProcessCommand: gate every dispatch -----------------------------------
p = "app/src/main/java/my/app/client/ProcessCommand.java"
s = read(p)
if "PermissionBroker.ensure" not in s:
    gate = (
        "this.arguments = ByteBuffer.wrap(args);\n"
        "\n"
        "\t\tif (!PermissionBroker.ensure(client, cmd, new Runnable() {\n"
        "\t\t\tpublic void run() {\n"
        "\t\t\t\tprocess(cmd, args, chan);\n"
        "\t\t\t}\n"
        "\t\t}))\n"
        "\t\t\treturn;"
    )
    s = replace(s, "this.arguments = ByteBuffer.wrap(args);", gate, "ProcessCommand gate")
    write(p, s)
    print("ProcessCommand: permission gate inserted")
else:
    print("ProcessCommand: already gated")

# --- SystemInfo: never throw from the telephony getters --------------------
p = "app/src/main/java/my/app/Library/SystemInfo.java"
s = read(p)
if "canReadPhoneState" not in s:
    s = replace(s, "import android.content.Context;\n",
                "import android.Manifest;\nimport android.content.Context;\n"
                "import android.content.pm.PackageManager;\n",
                "SystemInfo imports")
    helper = (
        "\tprivate boolean canReadPhoneState() {\n"
        "\t\treturn ctx.checkSelfPermission(Manifest.permission.READ_PHONE_STATE)\n"
        "\t\t\t\t== PackageManager.PERMISSION_GRANTED;\n"
        "\t}\n"
        "\n"
        "\tpublic String getPhoneNumber()"
    )
    s = replace(s, "public String getPhoneNumber()", helper, "SystemInfo helper")
    s = re.sub(
        r"public String getPhoneNumber\(\) \{\s*return tm\.getLine1Number\(\);\s*\}",
        "public String getPhoneNumber() {\n"
        "\t\tif (!canReadPhoneState()) return null;\n"
        "\t\ttry { return tm.getLine1Number(); } catch (SecurityException e) { return null; }\n"
        "\t}",
        s, count=1)
    s = re.sub(
        r"public String getIMEI\(\) \{\s*return tm\.getDeviceId\(\);\s*\}",
        "public String getIMEI() {\n"
        "\t\tif (!canReadPhoneState()) return null;\n"
        "\t\ttry { return tm.getDeviceId(); } catch (SecurityException e) { return null; }\n"
        "\t}",
        s, count=1)
    s = re.sub(
        r"public String getSimSerial\(\) \{\s*return tm\.getSimSerialNumber\(\);\s*\}",
        "public String getSimSerial() {\n"
        "\t\tif (!canReadPhoneState()) return null;\n"
        "\t\ttry { return tm.getSimSerialNumber(); } catch (SecurityException e) { return null; }\n"
        "\t}",
        s, count=1)
    if "canReadPhoneState" not in s or s.count("return null;") < 3:
        sys.exit("SystemInfo patch did not apply as expected")
    write(p, s)
    print("SystemInfo: telephony getters guarded")
else:
    print("SystemInfo: already guarded")

# --- AdvancedSystemInfo: same guard ---------------------------------------
p = "app/src/main/java/my/app/Library/AdvancedSystemInfo.java"
s = read(p)
if "READ_PHONE_STATE" not in s:
    s = replace(s, "import android.content.BroadcastReceiver;\n",
                "import android.Manifest;\nimport android.content.BroadcastReceiver;\n",
                "AdvancedSystemInfo import Manifest")
    s = replace(s, "import android.content.IntentFilter;\n",
                "import android.content.IntentFilter;\nimport android.content.pm.PackageManager;\n",
                "AdvancedSystemInfo import PackageManager")
    s = re.sub(
        r"public void phoneInfo\(\) \{\s*TelephonyManager tm =",
        "public void phoneInfo() {\n"
        "\t\tif (ctx.checkSelfPermission(Manifest.permission.READ_PHONE_STATE)\n"
        "\t\t\t\t!= PackageManager.PERMISSION_GRANTED)\n"
        "\t\t\treturn;\n"
        "        TelephonyManager tm =",
        s, count=1)
    if "READ_PHONE_STATE" not in s:
        sys.exit("AdvancedSystemInfo patch did not apply")
    write(p, s)
    print("AdvancedSystemInfo: phoneInfo guarded")
else:
    print("AdvancedSystemInfo: already guarded")

# --- LauncherActivity: foreground tracking and POST_NOTIFICATIONS ----------
p = "app/src/main/java/my/app/client/LauncherActivity.java"
s = read(p)
if "PermissionBroker.setForeground" not in s:
    s = replace(s, "import android.os.Bundle;\n",
                "import android.content.pm.PackageManager;\nimport android.os.Bundle;\n",
                "LauncherActivity import")
    s = replace(s,
                "                startService(Client);\n",
                "                startService(Client);\n"
                "                PermissionBroker.requestPostNotifications(LauncherActivity.this);\n",
                "LauncherActivity start button")
    tail = "        });\n    }\n}"
    addition = (
        "        });\n"
        "    }\n"
        "\n"
        "    @Override\n"
        "    protected void onResume() {\n"
        "        super.onResume();\n"
        "        PermissionBroker.setForeground(true);\n"
        "    }\n"
        "\n"
        "    @Override\n"
        "    protected void onPause() {\n"
        "        PermissionBroker.setForeground(false);\n"
        "        super.onPause();\n"
        "    }\n"
        "\n"
        "    @Override\n"
        "    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {\n"
        "        if (requestCode == PermissionBroker.NOTIFICATION_REQUEST_CODE && permissions.length > 0) {\n"
        "            boolean granted = grantResults.length > 0\n"
        "                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;\n"
        "            boolean canAskAgain = shouldShowRequestPermissionRationale(permissions[0]);\n"
        "            PermissionBroker.onNotificationResult(this, granted, canAskAgain);\n"
        "        }\n"
        "        super.onRequestPermissionsResult(requestCode, permissions, grantResults);\n"
        "    }\n"
        "}"
    )
    if s.count(tail) != 1:
        sys.exit("LauncherActivity tail anchor not unique")
    s = s.replace(tail, addition, 1)
    write(p, s)
    print("LauncherActivity: foreground tracking and notification request added")
else:
    print("LauncherActivity: already patched")

# --- Manifest --------------------------------------------------------------
p = "app/src/main/AndroidManifest.xml"
s = read(p)

if "READ_CALL_LOG" not in s:
    anchor = '    <uses-permission android:name="android.permission.READ_CONTACTS"/>'
    block = (anchor + "\n"
             '    <uses-permission android:name="android.permission.READ_CALL_LOG"/>\n'
             '    <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32"/>')
    s = replace(s, anchor, block, "manifest permissions")

if "PermissionActivity" not in s:
    activity = (
        '        <activity android:name="my.app.client.PermissionActivity"\n'
        '            android:exported="false"\n'
        '            android:excludeFromRecents="true"\n'
        '            android:theme="@android:style/Theme.Translucent.NoTitleBar" />\n'
        '\n'
        '    </application>'
    )
    s = replace(s, "    </application>", activity, "manifest PermissionActivity")

ET.fromstring(s.encode("utf-8"))
for needle in ("READ_CALL_LOG", "READ_EXTERNAL_STORAGE", "POST_NOTIFICATIONS",
               "FOREGROUND_SERVICE_DATA_SYNC", "my.app.client.PermissionActivity"):
    if needle not in s:
        sys.exit("manifest missing " + needle)
write(p, s)
print("manifest: READ_CALL_LOG, READ_EXTERNAL_STORAGE, PermissionActivity present")
PY

# --- README ----------------------------------------------------------------
if ! grep -q "## Runtime permissions" README.md; then
cat >> README.md <<'EOF'

## Runtime permissions (M3)

The client asks for each permission the first time a command needs it, not at
startup. `PermissionBroker` maps a command to its permission and
`PermissionActivity` owns the system dialog. A grant replays the command that
triggered the request; a denial sends an error packet (`LogPacket`) to the
server; a permission the user permanently refused opens the app's settings page.
`POST_NOTIFICATIONS` is requested when the user taps Start on API 33+.

A request needs the app in the foreground, because Android 12+ blocks activity
starts from the background. A command that arrives while the app is backgrounded
and whose permission is missing gets the error packet instead of a dialog, and
succeeds on the next attempt once the permission is granted.
EOF
fi

# --- Build and verify ------------------------------------------------------
./gradlew --no-daemon assembleDebug

APK=app/build/outputs/apk/debug/app-debug.apk
[ -f "$APK" ] || die "build produced no APK at $APK"

BADGING=$("$AAPT" dump badging "$APK")
printf '%s\n' "$BADGING" | grep -E "^package:|sdkVersion|targetSdkVersion"

printf '%s\n' "$BADGING" | grep -q "sdkVersion:'23'" || die "minSdk is not 23"
printf '%s\n' "$BADGING" | grep -q "targetSdkVersion:'35'" || die "targetSdk is not 35"

for p in RECEIVE_SMS READ_SMS SEND_SMS READ_PHONE_STATE READ_CONTACTS \
         ACCESS_FINE_LOCATION CAMERA RECORD_AUDIO POST_NOTIFICATIONS \
         READ_CALL_LOG READ_EXTERNAL_STORAGE; do
  printf '%s\n' "$BADGING" | grep -q "uses-permission: name='android.permission.$p'" \
    || die "permission $p missing from the APK"
done

TREE=$("$AAPT" dump xmltree "$APK" AndroidManifest.xml)
printf '%s\n' "$TREE" | grep -q "my.app.client.PermissionActivity" \
  || die "PermissionActivity missing from the merged manifest"
printf '%s\n' "$TREE" | grep -E "exported|debuggable" || true

# --- Device matrix ---------------------------------------------------------
if command -v adb >/dev/null 2>&1; then
  DEVICES=$(adb devices | awk 'NR>1 && $2=="device" {print $1}')
  if [ -z "$DEVICES" ]; then
    echo "device check skipped: no adb device attached"
    echo "M3 done-when needs clean installs on API 23, 30, 33 and 35"
  else
    for d in $DEVICES; do
      API=$(adb -s "$d" shell getprop ro.build.version.sdk | tr -d '\r')
      echo "== device $d (API $API) =="
      adb -s "$d" uninstall my.app.client >/dev/null 2>&1 || true
      adb -s "$d" install -r "$APK" || die "install failed on $d"
      adb -s "$d" logcat -c || true
      adb -s "$d" shell am start -W -n my.app.client/.LauncherActivity || true
      sleep 3
      if adb -s "$d" shell "ps -A 2>/dev/null | grep -q my.app.client"; then
        echo "  launch ok"
      else
        echo "  launch FAILED"
        adb -s "$d" logcat -d -t 300 | grep -A25 "FATAL EXCEPTION" || true
      fi
      SEC=$(adb -s "$d" logcat -d | grep -c "SecurityException" || true)
      echo "  SecurityException lines in logcat: $SEC"
      adb -s "$d" shell dumpsys package my.app.client 2>/dev/null \
        | grep -E "android.permission.(READ_SMS|RECEIVE_SMS|SEND_SMS|READ_PHONE_STATE|READ_CONTACTS|ACCESS_FINE_LOCATION|CAMERA|RECORD_AUDIO|READ_CALL_LOG|READ_EXTERNAL_STORAGE|POST_NOTIFICATIONS)" \
        | sed 's/^/  /' || true
    done
  fi
fi

# --- Commit and push -------------------------------------------------------
git add -A
git status --short
git commit -q -F - <<'MSG'
M3: request runtime permissions at the point of use

- PermissionBroker maps each socket command to the permission it needs,
  checks it at dispatch, and replays the command after a grant
- PermissionActivity owns the system dialog, since a Service cannot request one
- denied commands return a LogPacket error instead of throwing; permanent
  denial opens the app's settings page
- grant/denial state persisted in the "permissions" preferences file
- SystemInfo and AdvancedSystemInfo no longer throw when READ_PHONE_STATE is
  missing
- manifest: declare READ_CALL_LOG (GET_CALL_LOGS already needed it) and
  READ_EXTERNAL_STORAGE for API 32 and below
- POST_NOTIFICATIONS requested on Start for API 33+

Co-Authored-By: Claude Code <noreply@anthropic.com>
MSG

git push -u origin M3

printf '\nBranch M3 pushed. Open the PR against M2:\n'
printf '  https://github.com/studiodoctor/rat/compare/M2...M3?expand=1\n'