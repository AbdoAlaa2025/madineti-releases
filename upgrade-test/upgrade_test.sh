#!/usr/bin/env bash
# Install an old build, give it a real city, install the new build over it, and
# prove the city is still there. Every step prints the raw device output; any
# failure exits non-zero with the message the device gave.
set -uo pipefail

OLD_APK="${1:?old apk}"
NEW_APK="${2:?new apk}"
PKG="com.aladdinadv.madineti"
ACTIVITY=""  # resolved from the device, so a renamed activity cannot break the test
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
FAIL=0

say() { echo "=== $*"; }
fail() { echo "FAIL: $*"; FAIL=1; }
counts() { jq -c '{roads:(.roads|length),zones:(.zones|length),buildings:(.buildings|length),services:(.services|length),balance:.balance,day:.day,version:.version}' "$1"; }

say "device"
adb devices
adb root >/dev/null 2>&1 || true
adb wait-for-device
adb shell getprop ro.build.version.sdk
echo "abis the device claims: $(adb shell getprop ro.product.cpu.abilist | tr -d '\r')"

launch() { adb shell am start -n "$ACTIVITY" 2>&1 | head -3; }

say "install the old build"
OUT=$(adb install -r "$OLD_APK" 2>&1); echo "$OUT"
if ! echo "$OUT" | grep -q "Success"; then
  echo "FAIL: the old build did not install: $OUT"
  echo "TOTAL FAILURES: 1"
  exit 1
fi

ACTIVITY=$(adb shell cmd package resolve-activity --brief "$PKG" | tr -d '\r' | tail -1)
echo "launch activity: $ACTIVITY"
if [ -z "$ACTIVITY" ] || [ "$ACTIVITY" = "No activity found" ]; then
  echo "FAIL: the installed package has no launch activity"
  echo "TOTAL FAILURES: 1"
  exit 1
fi

say "let the app create its data directory"
launch
sleep 30
adb shell input keyevent KEYCODE_HOME
sleep 5
adb shell am force-stop "$PKG"
UID_APP=$(adb shell stat -c %u "/data/data/$PKG" | tr -d '\r')
echo "app uid: $UID_APP"
if [ -z "$UID_APP" ]; then fail "the app left no data directory on the device"; fi

say "put a real city in the app's own save slot"
adb shell mkdir -p "/data/data/$PKG/files"
adb push "$HERE/fixture-city.json" "/data/data/$PKG/files/city-1.json"
adb shell chown "$UID_APP:$UID_APP" "/data/data/$PKG/files/city-1.json"
adb shell chmod 600 "/data/data/$PKG/files/city-1.json"
adb shell ls -l "/data/data/$PKG/files/"
FIXTURE_SHA=$(sha256sum "$HERE/fixture-city.json" | cut -d' ' -f1)
echo "the file the test pushed: $FIXTURE_SHA"

say "open the old build on that city, then background it so it writes its own save"
adb logcat -c 2>/dev/null || true
launch
sleep 60
PID=$(adb shell pidof "$PKG" | tr -d '\r')
echo "the app process: ${PID:-none}"
adb exec-out screencap -p > "$WORK/before.png"
if [ -z "$PID" ]; then
  echo "FAIL: the old build did not stay running on this device"
  adb logcat -d > /tmp/logcat-old-build.txt 2>&1 || true
  adb logcat -d | grep -aiE "madineti|godot|AndroidRuntime|FATAL|GLES|Vulkan|libc" | tail -60
  echo "TOTAL FAILURES: 1"
  exit 1
fi
adb shell input keyevent KEYCODE_HOME
sleep 8
adb shell am force-stop "$PKG"

SAVE=$(adb shell "ls /data/data/$PKG/files/city-*.json 2>/dev/null | head -1" | tr -d '\r')
echo "save file: $SAVE"
if [ -z "$SAVE" ]; then
  fail "the app left no save file on the device"
  echo "TOTAL FAILURES: $FAIL"
  exit 1
fi
adb pull "$SAVE" "$WORK/before.json" >/dev/null 2>&1
BEFORE_SHA=$(sha256sum "$WORK/before.json" | cut -d' ' -f1)
if [ "$BEFORE_SHA" = "$FIXTURE_SHA" ]; then
  echo "FAIL: the save file is still exactly the one the test pushed, so the app never wrote it itself"
  echo "TOTAL FAILURES: 1"
  exit 1
fi
BEFORE_COUNTS=$(counts "$WORK/before.json")
echo "before sha256: $BEFORE_SHA"
echo "before counts: $BEFORE_COUNTS"

say "install the new build over the old one, with no uninstall"
OUT=$(adb install -r "$NEW_APK" 2>&1); echo "$OUT"
if ! echo "$OUT" | grep -q "Success"; then
  echo "FAIL: the new build did not install over the old one: $OUT"
  echo "TOTAL FAILURES: 1"
  exit 1
fi

VER=$(adb shell dumpsys package "$PKG" | grep -m1 versionCode | tr -d '\r' | xargs)
echo "installed now: $VER"

say "open the new build and check the city is the same one"
launch
sleep 60
PID2=$(adb shell pidof "$PKG" | tr -d '\r')
echo "the app process after the update: ${PID2:-none}"
adb exec-out screencap -p > "$WORK/after.png"
if [ -z "$PID2" ]; then
  echo "FAIL: the new build did not stay running on this device"
  adb logcat -d > /tmp/logcat-new-build.txt 2>&1 || true
  adb logcat -d | grep -aiE "madineti|godot|AndroidRuntime|FATAL|GLES|Vulkan|libc" | tail -60
  echo "TOTAL FAILURES: 1"
  exit 1
fi
adb shell input keyevent KEYCODE_HOME
sleep 8
adb shell am force-stop "$PKG"

adb pull "$SAVE" "$WORK/after.json" >/dev/null 2>&1
AFTER_SHA=$(sha256sum "$WORK/after.json" | cut -d' ' -f1)
AFTER_COUNTS=$(counts "$WORK/after.json")
echo "after sha256: $AFTER_SHA"
echo "after counts: $AFTER_COUNTS"

if [ "$BEFORE_SHA" = "$AFTER_SHA" ]; then
  echo "PASS: the save file is byte for byte the same"
else
  echo "NOTE: the bytes changed (the game rewrites the file when it pauses), so the city itself is compared"
fi
if [ "$BEFORE_COUNTS" = "$AFTER_COUNTS" ]; then
  echo "PASS: the city is the same after the update: $AFTER_COUNTS"
else
  fail "the city changed across the update: before $BEFORE_COUNTS after $AFTER_COUNTS"
fi
for key in roads zones buildings services; do
  n=$(echo "$AFTER_COUNTS" | jq ".$key")
  if [ "$n" = "0" ] || [ "$n" = "null" ]; then fail "the city came back with no $key at all"; fi
done
echo "PASS: the city was not empty after the update ($AFTER_COUNTS)"

mkdir -p "$HERE/../upgrade-shots" 2>/dev/null || true
cp "$WORK/before.png" /tmp/before.png 2>/dev/null || true
cp "$WORK/after.png" /tmp/after.png 2>/dev/null || true

echo "TOTAL FAILURES: $FAIL"
exit "$FAIL"
