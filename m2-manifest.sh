#!/usr/bin/env bash
# M2: make the merged manifest legal for API 31-35.
# Run from the repository root: bash m2-manifest.sh
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Preconditions ----------------------------------------------------------
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "run this from the rat repo root"
[ -f app/src/main/AndroidManifest.xml ] || die "app/src/main/AndroidManifest.xml not found; M1 must be checked out first"
for c in git java python3; do command -v "$c" >/dev/null || die "$c not found on PATH"; done

JAVA_MAJOR=$(java -version 2>&1 | awk -F'"' '/version/ {print $2}' | cut -d. -f1)
[ "$JAVA_MAJOR" = "17" ] || die "JDK 17 required, found Java $JAVA_MAJOR"

[ -n "${ANDROID_HOME:-}" ] || die "ANDROID_HOME is not set"
[ -d "$ANDROID_HOME/platforms/android-35" ] || die "Android platform 35 missing under $ANDROID_HOME"

AAPT="${AAPT:-$(find "$ANDROID_HOME/build-tools" -maxdepth 2 -type f -name aapt 2>/dev/null | sort -V | tail -1 || true)}"
[ -n "$AAPT" ] && [ -x "$AAPT" ] || die "aapt not found under $ANDROID_HOME/build-tools"

# --- Branch M2 on top of M1 -------------------------------------------------
git fetch origin
git show-ref --verify --quiet refs/remotes/origin/M1 || die "origin/M1 missing; push the M1 branch first"

git checkout M1
git pull --ff-only origin M1

if git show-ref --verify --quiet refs/heads/M2; then
  git checkout M2
else
  git checkout -b M2
fi

# --- Manifest ---------------------------------------------------------------
python3 - <<'PY'
import pathlib, re, sys
import xml.etree.ElementTree as ET

mp = pathlib.Path("app/src/main/AndroidManifest.xml")
s = mp.read_text(encoding="utf-8")

# 1. Gradle owns package= and <uses-sdk>.
s = re.sub(r'\s+package="[^"]*"', '', s, count=1)
s = re.sub(r'[ \t]*<uses-sdk\b[^>]*?/>[ \t]*\r?\n?', '', s)
if re.search(r'<manifest[^>]*\spackage\s*=', s):
    sys.exit("package= is still on <manifest>")
if "<uses-sdk" in s:
    sys.exit("<uses-sdk> still present")

# 2. Explicit exported on every component. Strips any existing value first,
#    so re-running this script is safe.
def set_exported(text, tag, name, value):
    m = re.search(r'<%s\b[^>]*android:name="%s"[^>]*?>' % (tag, re.escape(name)), text)
    if not m:
        sys.exit("no <%s> for %s" % (tag, name))
    opening = m.group(0)
    cleaned = re.sub(r'\s+android:exported="[^"]*"', '', opening)
    if cleaned.endswith("/>"):
        new = cleaned[:-2].rstrip() + ' android:exported="%s" />' % value
    else:
        new = cleaned[:-1].rstrip() + ' android:exported="%s">' % value
    return text.replace(opening, new, 1)

s = set_exported(s, "activity", "my.app.client.LauncherActivity", "true")
s = set_exported(s, "receiver", "BootReceiver", "true")
s = set_exported(s, "service", "my.app.client.Client", "false")
s = set_exported(s, "receiver", "my.app.client.AlarmListener", "false")

# 3. Permissions M2 declares. Runtime requests belong to M3/M4.
wanted = ["FOREGROUND_SERVICE", "FOREGROUND_SERVICE_DATA_SYNC",
          "POST_NOTIFICATIONS", "WAKE_LOCK"]
missing = [p for p in wanted if 'android.permission.%s"' % p not in s]
if missing:
    block = "".join('\n    <uses-permission android:name="android.permission.%s" />' % p
                    for p in missing)
    anchor = re.compile(r'(<uses-permission android:name="android\.permission\.VIBRATE"\s*/>)')
    if not anchor.search(s):
        sys.exit("VIBRATE permission anchor not found in manifest")
    s = anchor.sub(lambda m: m.group(1) + block, s, count=1)

# 4. Gradle decides debuggable per build type.
s = s.replace(' android:debuggable="true"', '')
if "android:debuggable" in s:
    sys.exit("android:debuggable still present")

# 5. Remove the dead activity whose class does not exist.
s = re.sub(r'[ \t]*<activity\b[^>]*android:name="my\.app\.alt\.PhotoActivity"'
           r'[^>]*?(?:/>|>\s*</activity>)[ \t]*\r?\n?', '', s)
if "PhotoActivity" in s:
    sys.exit("PhotoActivity entry still present")

# Sanity: well-formed, four components, correct exported values.
ET.fromstring(s.encode("utf-8"))
comps = re.findall(r'<(activity|service|receiver)\b', s)
if len(comps) != 4:
    sys.exit("expected 4 components, found %d" % len(comps))
checks = [("activity", "my.app.client.LauncherActivity", "true"),
          ("receiver", "BootReceiver", "true"),
          ("service", "my.app.client.Client", "false"),
          ("receiver", "my.app.client.AlarmListener", "false")]
for tag, name, value in checks:
    m = re.search(r'<%s\b[^>]*android:name="%s"[^>]*>' % (tag, re.escape(name)), s)
    if not m or ('android:exported="%s"' % value) not in m.group(0):
        sys.exit("exported=%s missing on %s" % (value, name))

mp.write_text(s, encoding="utf-8")
print("manifest: no package/uses-sdk, 4 components exported, %d permissions added, "
      "debuggable and PhotoActivity gone" % len(missing))
PY

# --- Client.java: immutable alarm PendingIntent -----------------------------
python3 - <<'PY'
import pathlib, sys

cp = pathlib.Path("app/src/main/java/my/app/client/Client.java")
t = cp.read_text(encoding="utf-8")
old = ("PendingIntent.getBroadcast(this, 0, intent, "
       "PendingIntent.FLAG_UPDATE_CURRENT)")
new = ("PendingIntent.getBroadcast(this, 0, intent, "
       "PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE)")

if old in t:
    if t.count(old) != 1:
        sys.exit("expected exactly one alarm PendingIntent, found %d" % t.count(old))
    cp.write_text(t.replace(old, new, 1), encoding="utf-8")
    print("Client.java: FLAG_IMMUTABLE added to the alarm PendingIntent")
elif "FLAG_IMMUTABLE" in t:
    print("Client.java: already immutable")
else:
    sys.exit("alarm PendingIntent pattern not found in Client.java")
PY

# --- Guard: no mutable PendingIntent left anywhere --------------------------
if grep -rn --include='*.java' -E 'PendingIntent\.(getActivity|getBroadcast|getService|getForegroundService)\(' \
     app/src/main/java | grep -v 'FLAG_IMMUTABLE'; then
  die "a PendingIntent without FLAG_IMMUTABLE remains"
fi

# --- Build and verify -------------------------------------------------------
./gradlew --no-daemon assembleDebug

APK=app/build/outputs/apk/debug/app-debug.apk
[ -f "$APK" ] || die "build produced no APK at $APK"

BADGING=$("$AAPT" dump badging "$APK")
printf '%s\n' "$BADGING" | grep -E "^package:|sdkVersion|targetSdkVersion"

printf '%s\n' "$BADGING" | grep -q "sdkVersion:'23'" || die "minSdk is not 23"
printf '%s\n' "$BADGING" | grep -q "targetSdkVersion:'35'" || die "targetSdk is not 35"

for p in FOREGROUND_SERVICE FOREGROUND_SERVICE_DATA_SYNC POST_NOTIFICATIONS WAKE_LOCK; do
  printf '%s\n' "$BADGING" | grep -q "uses-permission: name='android.permission.$p'" \
    || die "permission $p missing from the APK"
done

TREE=$("$AAPT" dump xmltree "$APK" AndroidManifest.xml)
TRUES=$(printf '%s\n' "$TREE" | grep -c 'exported(0x01010010)=(type 0x12)0xffffffff' || true)
FALSES=$(printf '%s\n' "$TREE" | grep -c 'exported(0x01010010)=(type 0x12)0x0' || true)
echo "exported attributes in the APK: $TRUES true, $FALSES false (expect 2 and 2)"
[ "$TRUES" -ge 2 ] || die "expected 2 exported=true components in the APK"
[ "$FALSES" -ge 2 ] || die "expected 2 exported=false components in the APK"
printf '%s\n' "$TREE" | grep -E "exported|debuggable" || true

set +e
./gradlew --no-daemon lint
LINT_STATUS=$?
set -e
echo "lint exit: $LINT_STATUS (informational for M2; the milestone gate is assembleDebug and launch)"

# --- Launch check on a connected device -------------------------------------
if command -v adb >/dev/null 2>&1; then
  DEVICE=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
  if [ -n "${DEVICE:-}" ]; then
    API=$(adb -s "$DEVICE" shell getprop ro.build.version.sdk | tr -d '\r')
    echo "device $DEVICE, API $API"
    adb -s "$DEVICE" install -r "$APK"
    adb -s "$DEVICE" shell am start -W -n my.app.client/.LauncherActivity
    sleep 3
    if adb -s "$DEVICE" shell "ps -A 2>/dev/null | grep -q my.app.client"; then
      echo "launch check: my.app.client alive 3s after start"
    else
      adb -s "$DEVICE" logcat -d -t 300 | grep -A25 "FATAL EXCEPTION" || true
      die "app process not running 3 seconds after launch"
    fi
  else
    echo "launch check skipped: no adb device attached"
    echo "install and open on API 35 (and API 23) before calling M2 done"
  fi
fi

# --- Commit and push --------------------------------------------------------
git add -A
git status --short
git commit -q -F - <<'MSG'
M2: make the merged manifest legal for API 31-35

- exported=true on LauncherActivity and BootReceiver, false on Client and AlarmListener
- alarm PendingIntent is immutable (FLAG_IMMUTABLE)
- declare FOREGROUND_SERVICE, FOREGROUND_SERVICE_DATA_SYNC, POST_NOTIFICATIONS, WAKE_LOCK
- drop android:debuggable and the dead my.app.alt.PhotoActivity entry

Co-Authored-By: Claude Code <noreply@anthropic.com>
MSG

git push -u origin M2

printf '\nBranch M2 pushed. Open the PR against M1:\n'
printf '  https://github.com/studiodoctor/rat/compare/M1...M2?expand=1\n'