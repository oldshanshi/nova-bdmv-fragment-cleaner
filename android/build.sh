#!/usr/bin/env bash
# =====================================================================
#  nova-bdmv-cleaner  ·  build script (Linux / macOS)
#
#  No Gradle needed: aapt2 + javac + d8 + zipalign + apksigner, straight
#  from the Android SDK build-tools.  Everything lands in dist/.
#
#  Usage:
#    ./build.sh                          # auto detect the SDK
#    SDK_DIR=/opt/android-sdk ./build.sh
#    OUT_DIR=/tmp/out ./build.sh
#
#  Needs: JDK 11+ (javac, jar, keytool), Android SDK build-tools and one
#  platform (android.jar).  No network access is required once they exist.
# =====================================================================
set -euo pipefail

VERSION_NAME="1.1.1"
VERSION_CODE="111"
MIN_SDK="23"
TARGET_SDK="34"
KEY_ALIAS="nova-bdmv-cleaner"
STORE_PASS="novabdmvcleaner"

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/app/src/main"
BUILD="$ROOT/build"
DIST="${OUT_DIR:-$ROOT/dist}"
KEYSTORE="$ROOT/keystore/nova-bdmv-cleaner.jks"

step() { printf '\n== %s\n' "$1"; }
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

# ------------------------------------------------------------ toolchain
SDK_DIR="${SDK_DIR:-${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}}"
if [ -z "$SDK_DIR" ]; then
    for candidate in "$HOME/Android/Sdk" "$HOME/Library/Android/sdk" /opt/android-sdk /usr/lib/android-sdk; do
        if [ -d "$candidate/build-tools" ]; then SDK_DIR="$candidate"; break; fi
    done
fi
[ -n "$SDK_DIR" ] && [ -d "$SDK_DIR/build-tools" ] || die "Android SDK not found, set SDK_DIR"

BUILD_TOOLS="$(ls -1 "$SDK_DIR/build-tools" | grep -E '^[0-9]+(\.[0-9]+)+$' | sort -V | tail -n 1)"
[ -n "$BUILD_TOOLS" ] || die "no build-tools inside $SDK_DIR/build-tools"
BT="$SDK_DIR/build-tools/$BUILD_TOOLS"

PLATFORM=""
for name in $(ls -1 "$SDK_DIR/platforms" 2>/dev/null | grep -E '^android-[0-9]+$'); do
    [ -f "$SDK_DIR/platforms/$name/android.jar" ] || continue
    if [ "$name" = "android-$TARGET_SDK" ]; then PLATFORM="$name"; break; fi
    PLATFORM="$name"
done
[ -n "$PLATFORM" ] || die "no android.jar inside $SDK_DIR/platforms"

ANDROID_JAR="$SDK_DIR/platforms/$PLATFORM/android.jar"
AAPT2="$BT/aapt2"
D8="$BT/d8"
ZIPALIGN="$BT/zipalign"
APKSIGNER="$BT/apksigner"

if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/javac" ]; then
    JAVAC="$JAVA_HOME/bin/javac"; JAR="$JAVA_HOME/bin/jar"; KEYTOOL="$JAVA_HOME/bin/keytool"
else
    JAVAC="javac"; JAR="jar"; KEYTOOL="keytool"
fi

echo "SDK         : $SDK_DIR"
echo "build-tools : $BUILD_TOOLS"
echo "platform    : $PLATFORM"
echo "java        : $JAVAC"

# ---------------------------------------------------------------- clean
step "clean"
rm -rf "$BUILD"
mkdir -p "$BUILD/gen" "$BUILD/classes" "$BUILD/dex" "$DIST"

step "aapt2 compile"
"$AAPT2" compile --dir "$APP/res" -o "$BUILD/res.zip"

step "aapt2 link"
UNSIGNED="$BUILD/app-unsigned.apk"
"$AAPT2" link \
    -o "$UNSIGNED" \
    -I "$ANDROID_JAR" \
    --manifest "$APP/AndroidManifest.xml" \
    -A "$APP/assets" \
    -R "$BUILD/res.zip" \
    --java "$BUILD/gen" \
    --min-sdk-version "$MIN_SDK" \
    --target-sdk-version "$TARGET_SDK" \
    --version-code "$VERSION_CODE" \
    --version-name "$VERSION_NAME" \
    --auto-add-overlay

step "javac"
find "$APP/java" "$BUILD/gen" -name '*.java' > "$BUILD/sources.txt"
"$JAVAC" -source 8 -target 8 -nowarn -encoding UTF-8 \
    -bootclasspath "$ANDROID_JAR" \
    -d "$BUILD/classes" \
    @"$BUILD/sources.txt"

step "d8"
find "$BUILD/classes" -name '*.class' > "$BUILD/classes.txt"
"$D8" --min-api "$MIN_SDK" --lib "$ANDROID_JAR" --output "$BUILD/dex" @"$BUILD/classes.txt"

step "package classes.dex"
( cd "$BUILD/dex" && "$JAR" uf "$UNSIGNED" classes.dex )

step "zipalign"
ALIGNED="$BUILD/app-aligned.apk"
"$ZIPALIGN" -p -f 4 "$UNSIGNED" "$ALIGNED"

step "sign"
if [ ! -f "$KEYSTORE" ]; then
    mkdir -p "$(dirname "$KEYSTORE")"
    echo "creating $KEYSTORE"
    "$KEYTOOL" -genkeypair -keystore "$KEYSTORE" -alias "$KEY_ALIAS" \
        -storepass "$STORE_PASS" -keypass "$STORE_PASS" \
        -keyalg RSA -keysize 2048 -validity 10950 \
        -dname "CN=Nova BDMV Cleaner, OU=oldshanshi, O=oldshanshi, C=CN"
fi

APK="$DIST/nova-bdmv-cleaner-v$VERSION_NAME.apk"
"$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias "$KEY_ALIAS" \
    --ks-pass "pass:$STORE_PASS" \
    --key-pass "pass:$STORE_PASS" \
    --out "$APK" \
    "$ALIGNED"
"$APKSIGNER" verify --print-certs "$APK"

step "done"
ls -lh "$APK"
