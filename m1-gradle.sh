#!/usr/bin/env bash
# M1: migrate the Androrat Android client from Eclipse/ADT to Gradle.
# Run from the repository root: bash m1-gradle.sh
set -euo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- Preconditions ----------------------------------------------------------
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "run this from the rat repo root"
[ -f src/Androrat/AndroidManifest.xml ] || die "src/Androrat/AndroidManifest.xml not found; wrong directory?"
[ -d Experiment/InOut ] || die "Experiment/InOut not found"
for c in java python3 curl unzip; do command -v "$c" >/dev/null || die "$c not found on PATH"; done

JAVA_MAJOR=$(java -version 2>&1 | awk -F'"' '/version/ {print $2}' | cut -d. -f1)
[ "$JAVA_MAJOR" = "17" ] || die "JDK 17 required, found Java $JAVA_MAJOR"
[ -n "${ANDROID_HOME:-}" ] || die "ANDROID_HOME is not set"
[ -d "$ANDROID_HOME/platforms/android-35" ] || die "Android platform 35 missing under $ANDROID_HOME"

# --- Branch from master -----------------------------------------------------
git fetch origin
git checkout master
git pull --ff-only origin master
if git show-ref --verify --quiet refs/heads/M1; then
  git checkout M1
else
  git checkout -b M1
fi

# --- Move the Eclipse project into the Gradle layout ------------------------
mkdir -p app/src/main
git mv src/Androrat/src app/src/main/java
git mv src/Androrat/res app/src/main/res
git mv src/Androrat/AndroidManifest.xml app/src/main/AndroidManifest.xml

git rm -r -q src/Androrat/.classpath src/Androrat/.project src/Androrat/.settings \
             src/Androrat/project.properties src/Androrat/gen src/Androrat/proguard-project.txt
rmdir src/Androrat 2>/dev/null || true

# --- Gradle build files -----------------------------------------------------
cat > settings.gradle <<'EOF'
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = 'Androrat'
include ':app'
EOF

cat > build.gradle <<'EOF'
plugins {
    id 'com.android.application' version '8.5.2' apply false
}
EOF

cat > gradle.properties <<'EOF'
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
android.suppressUnsupportedCompileSdk=35
android.nonTransitiveRClass=true
EOF

cat > app/build.gradle <<'EOF'
plugins {
    id 'com.android.application'
}

android {
    namespace 'my.app.client'
    compileSdk 35

    defaultConfig {
        applicationId 'my.app.client'
        minSdk 23
        targetSdk 35
        versionCode 1
        versionName '1.0'
    }

    compileOptions {
        sourceCompatibility JavaVersion.VERSION_17
        targetCompatibility JavaVersion.VERSION_17
    }

    sourceSets {
        main {
            // The wire protocol is shared with the desktop server.
            java.srcDirs += ['../Experiment/InOut']
        }
    }

    buildTypes {
        release {
            minifyEnabled false
            proguardFiles getDefaultProguardFile('proguard-android-optimize.txt'), 'proguard-rules.pro'
        }
    }
}
EOF

cat > app/proguard-rules.pro <<'EOF'
# No shrinking is enabled in M1. Rules for the reflection-based packet
# serialization belong here before minifyEnabled is turned on.
EOF

# --- Manifest: drop package/uses-sdk, add exported where the merger needs it -
python3 - <<'PY'
import pathlib, re
p = pathlib.Path('app/src/main/AndroidManifest.xml')
s = p.read_text(encoding='utf-8')

s2 = re.sub(r'\s+package="[^"]*"', '', s, count=1)
assert s2 != s, 'package attribute not found'
s = re.sub(r'[ \t]*<uses-sdk[^>]*/>[ \t]*\n', '', s2, count=1)

s = re.sub(r'<receiver\s+android:name="BootReceiver"',
           '<receiver android:name="BootReceiver" android:exported="true"', s)
s = re.sub(r'<service\s+android:name="my\.app\.client\.Client"',
           '<service android:name="my.app.client.Client" android:exported="false"', s)
s = re.sub(r'<activity\s+android:name="my\.app\.client\.LauncherActivity"',
           '<activity android:name="my.app.client.LauncherActivity" android:exported="true"', s)

assert re.search(r'<receiver[^>]*android:name="BootReceiver"[^>]*android:exported="true"', s)
assert re.search(r'<service[^>]*android:name="my\.app\.client\.Client"[^>]*android:exported="false"', s)
assert re.search(r'<activity[^>]*android:name="my\.app\.client\.LauncherActivity"[^>]*android:exported="true"', s)
p.write_text(s, encoding='utf-8')
print('manifest patched')
PY

# --- Ignore generated output, keep the SDK path out of git ------------------
cat >> .gitignore <<'EOF'

# Gradle / Android
.gradle/
build/
app/build/
local.properties
*.iml
.idea/
captures/
.externalNativeBuild/
.cxx/
EOF
[ -f local.properties ] || printf 'sdk.dir=%s\n' "$ANDROID_HOME" > local.properties

# --- Gradle 8.7 wrapper -----------------------------------------------------
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/gradle.zip" https://services.gradle.org/distributions/gradle-8.7-bin.zip
unzip -q "$tmp/gradle.zip" -d "$tmp"
"$tmp/gradle-8.7/bin/gradle" --no-daemon wrapper --gradle-version 8.7 --distribution-type bin
chmod +x gradlew

# --- README ----------------------------------------------------------------
cat >> README.md <<'EOF'

# Building the Android client

Requirements: JDK 17, an Android SDK with platform 35, and `ANDROID_HOME` set (or `sdk.dir` in
`local.properties`).

```bash
./gradlew --no-daemon assembleDebug
aapt dump badging app/build/outputs/apk/debug/app-debug.apk | grep -E "sdkVersion|targetSdkVersion|package"
./gradlew lint
adb install -r app/build/outputs/apk/debug/app-debug.apk