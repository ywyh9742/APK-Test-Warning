#!/usr/bin/env bash
set -Eeuo pipefail

PACKAGE="dev.feiyu.faar"
ACTIVITY="dev.feiyu.faar/.MainActivity"
APK="test-results/Android-AI-Access-0.2.8-build-639.apk"
# Use the GitHub Release Asset API endpoint, not browser_download_url.
# The browser download URL returned HTTP 404 in the runner although the public asset exists.
APK_ASSET_API_URL="https://api.github.com/repos/ywyh9742/Android-AI-Access/releases/assets/924433718"
EXPECTED_SIZE_BYTES="67724908"
EXPECTED_SHA256="8527401f6352be6476dc52d2cb68be6139628c0809771db5f8e259e098d98805"

mkdir -p test-results

if [ -z "${ANDROID_AI_ACCESS_GITHUB_RELEASE_TOKEN:-}" ]; then
  echo "FAIL: missing Actions secret ANDROID_AI_ACCESS_GITHUB_RELEASE_TOKEN; the APK source repository is private." | tee test-results/failure.txt
  exit 1
fi

echo "Downloading the exact Build #639 APK through the authenticated Release Asset API..."
if ! curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
  --header "Authorization: Bearer ${ANDROID_AI_ACCESS_GITHUB_RELEASE_TOKEN}" \
  --header "Accept: application/octet-stream" \
  --header "X-GitHub-Api-Version: 2022-11-28" \
  --write-out 'HTTP_STATUS=%{http_code}\\n' \
  "$APK_ASSET_API_URL" --output "${APK}.part" > test-results/download-http.txt; then
  rm -f "${APK}.part"
  echo "FAIL: authenticated GitHub Release Asset API download failed (asset ID 924433718)." | tee test-results/failure.txt
  exit 1
fi
mv "${APK}.part" "$APK"

ACTUAL_SIZE_BYTES="$(stat -c '%s' "$APK")"
echo "APK size: ${ACTUAL_SIZE_BYTES} bytes (expected ${EXPECTED_SIZE_BYTES})" | tee test-results/apk-size.txt
if [ "$ACTUAL_SIZE_BYTES" != "$EXPECTED_SIZE_BYTES" ]; then
  echo "FAIL: downloaded APK size does not match the published release asset." | tee test-results/failure.txt
  exit 1
fi
printf '%s  %s\n' "$EXPECTED_SHA256" "$APK" | sha256sum --check | tee test-results/apk-integrity.txt

echo "Waiting for Android emulator..."
adb wait-for-device
BOOTED=""
for attempt in $(seq 1 90); do
  BOOTED="$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  [ "$BOOTED" = "1" ] && break
  sleep 5
done
if [ "$BOOTED" != "1" ]; then
  echo "FAIL: Android framework did not finish booting." | tee test-results/failure.txt
  adb devices -l > test-results/adb-devices.txt 2>&1 || true
  exit 1
fi

adb devices -l > test-results/adb-devices.txt
adb install -r "$APK" 2>&1 | tee test-results/install.txt
adb shell dumpsys package "$PACKAGE" > test-results/package-before.txt 2>&1 || true
adb shell am force-stop "$PACKAGE" || true

# This is a debug APK. Seed only the legal acceptance and runtime master switch
# so the emulator can enter the same screen-capture path without human setup.
if ! adb shell run-as "$PACKAGE" id > test-results/run-as.txt 2>&1; then
  echo "FAIL: Build #639 is not debuggable; test preferences cannot be seeded safely." | tee test-results/failure.txt
  exit 1
fi
cat > test-results/faar_legal.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map><string name="accepted_version">4.4.0</string></map>
EOF
cat > test-results/faar_settings.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map><boolean name="runtime_master_enabled" value="true" /></map>
EOF
adb push test-results/faar_legal.xml /data/local/tmp/faar_legal.xml >/dev/null
adb push test-results/faar_settings.xml /data/local/tmp/faar_settings.xml >/dev/null
adb shell run-as "$PACKAGE" mkdir -p shared_prefs
adb shell run-as "$PACKAGE" cp /data/local/tmp/faar_legal.xml shared_prefs/faar_legal.xml
adb shell run-as "$PACKAGE" cp /data/local/tmp/faar_settings.xml shared_prefs/faar_settings.xml
adb shell am force-stop "$PACKAGE" || true

adb logcat -c
set +e
adb shell am start -W -n "$ACTIVITY" --ez open_screen_capture true > test-results/activity-start.txt 2>&1
START_STATUS=$?
set -e
sleep 5
adb shell uiautomator dump /sdcard/build-639-window-before.xml > test-results/ui-dump-before.txt 2>&1 || true
adb pull /sdcard/build-639-window-before.xml /tmp/build-639-window-before.xml >/dev/null 2>&1 || true

# Approve the Android MediaProjection system prompt inside the isolated emulator.
if python3 - <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

path = "/tmp/build-639-window-before.xml"
try:
    root = ET.parse(path).getroot()
except Exception as exc:
    print(f"Could not parse system permission dialog: {exc}")
    sys.exit(2)

accepted = {"start now", "立即开始", "开始录制"}
for node in root.iter("node"):
    text = (node.attrib.get("text") or "").strip().casefold()
    desc = (node.attrib.get("content-desc") or "").strip().casefold()
    if node.attrib.get("clickable") != "true":
        continue
    if text not in accepted and desc not in accepted:
        continue
    bounds = node.attrib.get("bounds", "")
    match = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", bounds)
    if not match:
        continue
    x1, y1, x2, y2 = map(int, match.groups())
    print(f"Found explicit MediaProjection approval control: {text or desc} at {bounds}")
    print((x1 + x2) // 2, (y1 + y2) // 2)
    sys.exit(0)

print("MediaProjection approval button was not found in the visible UI hierarchy.")
sys.exit(2)
PY
then
  PROMPT_STATUS=0
else
  PROMPT_STATUS=$?
fi
if [ "$PROMPT_STATUS" -eq 0 ]; then
  # Coordinates are emitted by the XML parser above; resolve them again without relying on UI layout constants.
  read -r TAP_X TAP_Y < <(python3 - <<'PY'
import re
import xml.etree.ElementTree as ET
accepted = {"start now", "立即开始", "开始录制"}
for node in ET.parse("/tmp/build-639-window-before.xml").getroot().iter("node"):
    text = (node.attrib.get("text") or "").strip().casefold()
    desc = (node.attrib.get("content-desc") or "").strip().casefold()
    if node.attrib.get("clickable") == "true" and (text in accepted or desc in accepted):
        m = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.attrib.get("bounds", ""))
        if m:
            x1,y1,x2,y2 = map(int,m.groups())
            print((x1+x2)//2, (y1+y2)//2)
            break
PY
)
  adb shell input tap "$TAP_X" "$TAP_Y"
  echo "Approved MediaProjection prompt at $TAP_X,$TAP_Y" | tee test-results/projection-consent.txt
else
  echo "FAIL: MediaProjection system approval prompt did not appear or could not be identified." | tee test-results/failure.txt
fi

sleep 18
rm -f /tmp/build-639-window-before.xml
adb logcat -b all -d -v threadtime > test-results/logcat.txt 2>&1 || true
adb shell dumpsys activity services "$PACKAGE" > test-results/activity-services.txt 2>&1 || true
adb shell dumpsys media_projection > test-results/media-projection.txt 2>&1 || true
adb shell dumpsys activity exit-info "$PACKAGE" > test-results/exit-info.txt 2>&1 || true
adb shell dumpsys activity activities > test-results/activities.txt 2>&1 || true
adb shell pidof "$PACKAGE" > test-results/app-pid.txt 2>&1 || true
adb shell dumpsys package "$PACKAGE" > test-results/package-after.txt 2>&1 || true

if [ "$PROMPT_STATUS" -ne 0 ]; then
  exit 1
fi
if [ "$START_STATUS" -ne 0 ]; then
  echo "FAIL: launcher activity could not be started." | tee test-results/failure.txt
  exit 1
fi
if [ ! -s test-results/app-pid.txt ]; then
  echo "FAIL: app process exited after the MediaProjection flow." | tee test-results/failure.txt
  exit 1
fi
if ! grep -E -q 'ProjectionService|projection' test-results/activity-services.txt test-results/media-projection.txt; then
  echo "FAIL: no active ProjectionService / MediaProjection session was found after consent." | tee test-results/failure.txt
  exit 1
fi
if grep -E -q 'FATAL EXCEPTION|Fatal signal|Process: dev[.]feiyu[.]faar' test-results/logcat.txt; then
  echo "FAIL: Android reported an application crash." | tee test-results/failure.txt
  exit 1
fi

echo "PASS: Build #639 accepted MediaProjection consent and retained an active app/projection service." | tee test-results/result.txt
