#!/usr/bin/env bash
set -Eeuo pipefail

REPO="ywyh9742/APK-Test-Warning"
PACKAGE="dev.feiyu.faar"
RESULTS="test-results"
mkdir -p "$RESULTS"

echo "Finding the newest published prerelease APK..."
curl --fail --silent --show-error --location \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer ${GH_TOKEN:?GH_TOKEN is required}" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/repos/$REPO/releases?per_page=100" \
  -o "$RESULTS/releases.json"

python3 - "$RESULTS/releases.json" "$RESULTS/release.env" <<'PY'
import json, sys
releases = json.load(open(sys.argv[1], encoding="utf-8"))
candidates = [r for r in releases if r.get("prerelease") and not r.get("draft")]
candidates.sort(key=lambda r: r.get("published_at") or "", reverse=True)
for release in candidates:
    apk = next((a for a in release.get("assets", []) if a.get("name", "").lower().endswith(".apk")), None)
    if apk:
        with open(sys.argv[2], "w", encoding="utf-8") as f:
            f.write("RELEASE_TAG=" + release["tag_name"] + "\n")
            f.write("APK_NAME=" + apk["name"] + "\n")
            f.write("APK_URL=" + apk["browser_download_url"] + "\n")
            f.write("APK_SIZE=" + str(apk["size"]) + "\n")
            f.write("APK_DIGEST=" + str(apk.get("digest") or "") + "\n")
        break
else:
    raise SystemExit("No published prerelease containing an APK was found.")
PY
source "$RESULTS/release.env"
{
  echo "Release: $RELEASE_TAG"
  echo "APK: $APK_NAME"
  echo "Expected size: $APK_SIZE"
  echo "Expected digest: $APK_DIGEST"
} | tee "$RESULTS/selected-release.txt"

APK="$RESULTS/$APK_NAME"
curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
  "$APK_URL" --output "$APK.part"
mv "$APK.part" "$APK"

ACTUAL_SIZE="$(stat -c '%s' "$APK")"
echo "$ACTUAL_SIZE" | tee "$RESULTS/apk-size.txt"
if [ "$ACTUAL_SIZE" != "$APK_SIZE" ]; then
  echo "FAIL: APK size mismatch." | tee "$RESULTS/failure.txt"
  exit 1
fi
if [[ "$APK_DIGEST" == sha256:* ]]; then
  EXPECTED_SHA="${APK_DIGEST#sha256:}"
  printf '%s  %s\n' "$EXPECTED_SHA" "$APK" | sha256sum --check | tee "$RESULTS/apk-integrity.txt"
else
  sha256sum "$APK" | tee "$RESULTS/apk-integrity.txt"
fi

echo "Waiting for Android emulator..."
adb wait-for-device
BOOTED=""
for attempt in $(seq 1 90); do
  BOOTED="$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  [ "$BOOTED" = "1" ] && break
  sleep 5
done
if [ "$BOOTED" != "1" ]; then
  echo "FAIL: Android framework did not finish booting." | tee "$RESULTS/failure.txt"
  adb devices -l > "$RESULTS/adb-devices.txt" 2>&1 || true
  exit 1
fi

adb devices -l > "$RESULTS/adb-devices.txt"
adb install -r "$APK" 2>&1 | tee "$RESULTS/install.txt"
adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-before.txt" 2>&1 || true
adb shell am force-stop "$PACKAGE" || true

if ! adb shell run-as "$PACKAGE" id > "$RESULTS/run-as.txt" 2>&1; then
  echo "FAIL: APK is not debuggable; cannot seed isolated test preferences." | tee "$RESULTS/failure.txt"
  exit 1
fi

cat > /tmp/faar_legal.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map><string name="accepted_version">4.3.0</string></map>
EOF
cat > /tmp/faar_settings.xml <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map><boolean name="runtime_master_enabled" value="true" /></map>
EOF
adb push /tmp/faar_legal.xml /data/local/tmp/faar_legal.xml >/dev/null
adb push /tmp/faar_settings.xml /data/local/tmp/faar_settings.xml >/dev/null
adb shell run-as "$PACKAGE" mkdir -p shared_prefs
adb shell run-as "$PACKAGE" cp /data/local/tmp/faar_legal.xml shared_prefs/faar_legal.xml
adb shell run-as "$PACKAGE" cp /data/local/tmp/faar_settings.xml shared_prefs/faar_settings.xml
adb shell am force-stop "$PACKAGE" || true

# Ask Android's PackageManager to launch the app by package and launcher
# intent. Do not parse a flattened component string: some platform versions can
# return a malformed/shortened component even while the installed manifest is valid.
adb shell cmd package query-activities --brief \
  -a android.intent.action.MAIN \
  -c android.intent.category.LAUNCHER \
  -p "$PACKAGE" > "$RESULTS/launcher-resolution.txt" 2>&1 || true
if ! grep -Fq "$PACKAGE" "$RESULTS/launcher-resolution.txt"; then
  echo "FAIL: no MAIN/LAUNCHER activity is registered for $PACKAGE." | tee "$RESULTS/failure.txt"
  adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-launcher-failure.txt" 2>&1 || true
  exit 1
fi

# Resolve the exact launcher component from PackageManager's query output,
# then launch that verified component explicitly. Package-scoped am start intents
# can fail to resolve on some emulator builds even when query-activities finds it.
LAUNCHER_COMPONENT="$(grep -Eo "$PACKAGE/[^[:space:]]+" "$RESULTS/launcher-resolution.txt" | head -n 1 || true)"
if [ -z "$LAUNCHER_COMPONENT" ]; then
  echo "FAIL: could not extract a launcher component for $PACKAGE." | tee "$RESULTS/failure.txt"
  adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-launcher-failure.txt" 2>&1 || true
  exit 1
fi
printf '%s\n' "$LAUNCHER_COMPONENT" | tee "$RESULTS/launcher-component.txt"

# MainActivity is not exported, so adb shell cannot start it directly.
# Start the public launcher, then tap the app's own "屏幕采集" status row,
# which performs the internal navigation to MainActivity and requests consent.
LAUNCHER_COMPONENT="$(grep -Eo "$PACKAGE/[^[:space:]]+" "$RESULTS/launcher-resolution.txt" | head -n 1 || true)"
if [ -z "$LAUNCHER_COMPONENT" ]; then
  echo "FAIL: could not extract launcher component for $PACKAGE." | tee "$RESULTS/failure.txt"
  adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-launcher-failure.txt" 2>&1 || true
  exit 1
fi
printf '%s\n' "$LAUNCHER_COMPONENT" | tee "$RESULTS/launcher-component.txt"

adb logcat -c
set +e
adb shell am start -W -n "$LAUNCHER_COMPONENT" > "$RESULTS/launcher-start.txt" 2>&1
START_STATUS=$?
set -e
if [ "$START_STATUS" -ne 0 ] || ! grep -q "Status: ok" "$RESULTS/launcher-start.txt"; then
  echo "FAIL: registered launcher activity did not start." | tee "$RESULTS/failure.txt"
  adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-launch-failure.txt" 2>&1 || true
  adb logcat -b all -d -v threadtime > "$RESULTS/launch-failure-logcat.txt" 2>&1 || true
  exit 1
fi

# The latest APK presents its own first-run legal consent screen. Exercise the real
# flow instead of bypassing it with preference injection: open both documents,
# return from each, check consent, and tap the enabled accept action.
tap_app_text() {
  local step="$1" needle="$2" remote="/sdcard/ui-$1.xml" local_xml="$RESULTS/ui-$1.xml"
  adb shell uiautomator dump "$remote" > "$RESULTS/ui-$1-dump-status.txt" 2>&1 || true
  adb pull "$remote" "$local_xml" >/dev/null 2>&1 || true
  local coords
  coords="$(python3 - "$local_xml" "$needle" <<'PY'
import re, sys, xml.etree.ElementTree as ET
try:
    root=ET.parse(sys.argv[1]).getroot()
except Exception as e:
    print(f"UI hierarchy unavailable: {e}",file=sys.stderr); sys.exit(1)
needle=sys.argv[2]
for node in root.iter("node"):
    text=(node.attrib.get("text") or "").strip()
    desc=(node.attrib.get("content-desc") or "").strip()
    if node.attrib.get("clickable")=="true" and (needle in text or needle in desc):
        m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",node.attrib.get("bounds",""))
        if m:
            x1,y1,x2,y2=map(int,m.groups())
            print((x1+x2)//2,(y1+y2)//2); sys.exit(0)
sys.exit(1)
PY
)" || {
    echo "FAIL: first-run consent UI did not expose clickable '$needle' at step $step." | tee "$RESULTS/failure.txt"
    adb shell screencap -p /sdcard/ui-failure.png >/dev/null 2>&1 || true
    adb pull /sdcard/ui-failure.png "$RESULTS/ui-failure-$step.png" >/dev/null 2>&1 || true
    exit 1
  }
  read -r x y <<< "$coords"
  echo "UI step $step: tap '$needle' at $x,$y" | tee -a "$RESULTS/legal-flow.txt"
  adb shell input tap "$x" "$y"
  sleep 2
}
tap_app_text legal-agreement "用户协议"
tap_app_text legal-agreement-return "阅读完毕，返回"
tap_app_text legal-disclaimer "免责声明"
tap_app_text legal-disclaimer-return "阅读完毕，返回"
tap_app_text legal-privacy "隐私说明"
tap_app_text legal-privacy-return "阅读完毕，返回"
tap_app_text legal-checkbox "我已阅读并同意用户协议、免责声明与隐私说明"
sleep 1
tap_app_text legal-accept "同意并进入"
echo "PASS: first-run legal consent flow completed." | tee "$RESULTS/legal-flow.txt"
sleep 6
# Android 15+ may display a one-time immersive-mode education overlay over the
# app after entering its edge-to-edge/full-screen launcher. Dismiss it before
# inspecting the underlying app hierarchy or tapping app controls.
if adb shell uiautomator dump /sdcard/immersive-overlay.xml >/dev/null 2>&1; then
  adb pull /sdcard/immersive-overlay.xml "$RESULTS/immersive-overlay.xml" >/dev/null 2>&1 || true
  if grep -q 'text="Got it"' "$RESULTS/immersive-overlay.xml"; then
    tap_app_text immersive-overlay-dismiss "Got it"
    echo "PASS: dismissed Android immersive-mode education overlay." | tee "$RESULTS/immersive-overlay.txt"
  fi
fi
sleep 2
# The home dashboard's "可配置项" is a shared catalog, while the screen-capture
# capability is listed on the Native tab. Navigate there through the real bottom
# navigation item before searching for the in-app entry.
adb shell uiautomator dump /sdcard/pre-native-ui.xml > "$RESULTS/pre-native-ui-dump-status.txt" 2>&1 || true
adb pull /sdcard/pre-native-ui.xml "$RESULTS/pre-native-ui.xml" >/dev/null 2>&1 || true
read -r NAV_X NAV_Y < <(python3 - "$RESULTS/pre-native-ui.xml" <<'PY'
import re,sys,xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
for node in root.iter("node"):
    if node.attrib.get("clickable")!="true": continue
    labels=[(n.attrib.get("text") or "").strip() for n in node.iter("node")]
    if "原生" in labels:
        m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",node.attrib.get("bounds",""))
        if m:
            x1,y1,x2,y2=map(int,m.groups()); print((x1+x2)//2,(y1+y2)//2); sys.exit(0)
sys.exit(1)
PY
) || {
  echo "FAIL: could not locate the Native tab in bottom navigation." | tee "$RESULTS/failure.txt"
  exit 1
}
echo "Opening Native tab at $NAV_X,$NAV_Y" | tee "$RESULTS/native-tab.txt"
adb shell input tap "$NAV_X" "$NAV_Y"
sleep 4
# The Native tab starts with device snapshots; the shared capability catalog
# is farther down its scrollable content. Search after each scroll rather than
# assuming the target is in the initially visible viewport.
TAP_COORDS=""
for attempt in $(seq 1 6); do
  adb shell uiautomator dump /sdcard/launcher-ui.xml > "$RESULTS/launcher-ui-dump-status.txt" 2>&1 || true
  adb pull /sdcard/launcher-ui.xml "$RESULTS/launcher-ui.xml" >/dev/null 2>&1 || true
  TAP_COORDS="$(python3 - "$RESULTS/launcher-ui.xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
except Exception as e:
    print(f"Could not parse launcher UI: {e}", file=sys.stderr)
    sys.exit(1)
for node in root.iter("node"):
    text = (node.attrib.get("text") or "").strip()
    desc = (node.attrib.get("content-desc") or "").strip()
    if "屏幕采集" in text or "屏幕采集" in desc:
        m = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.attrib.get("bounds", ""))
        if m:
            x1,y1,x2,y2 = map(int,m.groups())
            print((x1+x2)//2, (y1+y2)//2)
            sys.exit(0)
sys.exit(1)
PY
  )" && break || true
  if [ "$attempt" -lt 6 ]; then
    echo "Screen capture entry not in current Native viewport; scrolling catalog (attempt $attempt/6)." | tee -a "$RESULTS/native-tab.txt"
    adb shell input swipe 540 1450 540 520 650
    sleep 2
  fi
done
if [ -z "$TAP_COORDS" ]; then
  echo "FAIL: could not find the app's 屏幕采集 entry after scrolling the Native catalog." | tee "$RESULTS/failure.txt"
  adb shell screencap -p /sdcard/launcher-screen.png >/dev/null 2>&1 || true
  adb pull /sdcard/launcher-screen.png "$RESULTS/launcher-screen.png" >/dev/null 2>&1 || true
  exit 1
fi
read -r TAP_X TAP_Y <<< "$TAP_COORDS"
echo "Tapping in-app screen capture entry at $TAP_X,$TAP_Y" | tee "$RESULTS/screen-capture-entry-tap.txt"
adb shell input tap "$TAP_X" "$TAP_Y"
sleep 5
adb shell dumpsys activity activities > "$RESULTS/activities-after-entry.txt" 2>&1 || true
sleep 5
adb shell uiautomator dump /sdcard/projection-prompt.xml > "$RESULTS/ui-dump-status.txt" 2>&1 || true
adb pull /sdcard/projection-prompt.xml "$RESULTS/projection-prompt.xml" >/dev/null 2>&1 || true
adb shell screencap -p /sdcard/emulator-screen.png >/dev/null 2>&1 || true
adb pull /sdcard/emulator-screen.png "$RESULTS/emulator-screen.png" >/dev/null 2>&1 || true

if python3 - "$RESULTS/projection-prompt.xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
try:
    root = ET.parse(sys.argv[1]).getroot()
except Exception as e:
    print(f"Cannot read projection prompt: {e}")
    sys.exit(1)
accepted = {"start", "start now", "立即开始", "开始录制"}
for node in root.iter("node"):
    text = (node.attrib.get("text") or "").strip().casefold()
    desc = (node.attrib.get("content-desc") or "").strip().casefold()
    if node.attrib.get("clickable") == "true" and (text in accepted or desc in accepted):
        m = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.attrib.get("bounds", ""))
        if m:
            x1,y1,x2,y2 = map(int,m.groups())
            print((x1+x2)//2, (y1+y2)//2)
            sys.exit(0)
sys.exit(1)
PY
then
  read -r TAP_X TAP_Y < <(python3 - "$RESULTS/projection-prompt.xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
accepted = {"start", "start now", "立即开始", "开始录制"}
for node in ET.parse(sys.argv[1]).getroot().iter("node"):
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
  echo "Approved MediaProjection prompt at $TAP_X,$TAP_Y" | tee "$RESULTS/projection-consent.txt"
  PROMPT_STATUS=0
  START_STATUS=0
else
  echo "FAIL: MediaProjection approval prompt not found." | tee "$RESULTS/failure.txt"
  PROMPT_STATUS=1
fi

# Android 14+ may show a second system picker after the initial consent
# dialog when the request is configured for single-app sharing. Select this
# app explicitly; dismissing the first dialog is not a granted projection.
if [ "$PROMPT_STATUS" -eq 0 ]; then
  sleep 3
  adb shell uiautomator dump /sdcard/projection-app-selector.xml > "$RESULTS/projection-app-selector-dump-status.txt" 2>&1 || true
  adb pull /sdcard/projection-app-selector.xml "$RESULTS/projection-app-selector.xml" >/dev/null 2>&1 || true
  if grep -Fq 'Share or record an app' "$RESULTS/projection-app-selector.xml"; then
    read -r SELECT_X SELECT_Y < <(python3 - "$RESULTS/projection-app-selector.xml" <<'PY'
import re, sys, xml.etree.ElementTree as ET
root=ET.parse(sys.argv[1]).getroot()
for node in root.iter("node"):
    if node.attrib.get("clickable") != "true":
        continue
    labels=[(child.attrib.get("text") or "").strip() for child in node.iter("node")]
    if any("Android AI Access" in label for label in labels):
        m=re.fullmatch(r"\\[(\\d+),(\\d+)\\]\\[(\\d+),(\\d+)\\]",node.attrib.get("bounds",""))
        if m:
            x1,y1,x2,y2=map(int,m.groups())
            print((x1+x2)//2,(y1+y2)//2)
            sys.exit(0)
sys.exit(1)
PY
    ) || {
      echo "FAIL: Android single-app picker appeared but did not expose an Android AI Access tile." | tee "$RESULTS/failure.txt"
      exit 1
    }
    echo "Selecting Android AI Access in the system app picker at $SELECT_X,$SELECT_Y" | tee "$RESULTS/projection-app-selection.txt"
    adb shell input tap "$SELECT_X" "$SELECT_Y"
    sleep 8
    adb shell dumpsys activity activities > "$RESULTS/activities-after-app-selection.txt" 2>&1 || true
    adb shell screencap -p /sdcard/after-app-selection.png >/dev/null 2>&1 || true
    adb pull /sdcard/after-app-selection.png "$RESULTS/after-app-selection.png" >/dev/null 2>&1 || true
  fi
fi

sleep 18
rm -f /tmp/faar_legal.xml /tmp/faar_settings.xml
adb logcat -b all -d -v threadtime > "$RESULTS/logcat.txt" 2>&1 || true
adb shell dumpsys activity services "$PACKAGE" > "$RESULTS/activity-services.txt" 2>&1 || true
adb shell dumpsys media_projection > "$RESULTS/media-projection.txt" 2>&1 || true
adb shell dumpsys activity exit-info "$PACKAGE" > "$RESULTS/exit-info.txt" 2>&1 || true
adb shell dumpsys activity activities > "$RESULTS/activities.txt" 2>&1 || true
adb shell uiautomator dump /sdcard/projection-final-ui.xml > "$RESULTS/projection-final-ui-dump-status.txt" 2>&1 || true
adb pull /sdcard/projection-final-ui.xml "$RESULTS/projection-final-ui.xml" >/dev/null 2>&1 || true
adb shell screencap -p /sdcard/projection-final-screen.png >/dev/null 2>&1 || true
adb pull /sdcard/projection-final-screen.png "$RESULTS/projection-final-screen.png" >/dev/null 2>&1 || true
adb shell pidof "$PACKAGE" > "$RESULTS/app-pid.txt" 2>&1 || true
adb shell dumpsys package "$PACKAGE" > "$RESULTS/package-after.txt" 2>&1 || true

if [ "$PROMPT_STATUS" -ne 0 ] || [ "$START_STATUS" -ne 0 ] || [ ! -s "$RESULTS/app-pid.txt" ]; then
  echo "FAIL: MediaProjection prompt/session was not confirmed. App PID and activity state are included for diagnosis." | tee "$RESULTS/failure.txt"
  exit 1
fi
# A click on the first Android consent button is not proof of an active capture.
# Android 14+ may continue into a second app-selection screen. Require both the
# actual app-owned projection in dumpsys and the running foreground service.
if grep -Eiq 'Media Projection:[[:space:]]*null' "$RESULTS/media-projection.txt" ||
   ! grep -Fq "$PACKAGE" "$RESULTS/media-projection.txt"; then
  echo "FAIL: Android did not retain an active MediaProjection session for $PACKAGE; the consent prompt alone is insufficient." | tee "$RESULTS/failure.txt"
  exit 1
fi
if ! grep -Fq 'ProjectionService' "$RESULTS/activity-services.txt"; then
  echo "FAIL: ProjectionService is not present in ActivityManager's active service list." | tee "$RESULTS/failure.txt"
  exit 1
fi
if grep -Fq 'MediaProjectionAppSelectorActivity' "$RESULTS/activities.txt"; then
  echo "FAIL: Android is still showing the second MediaProjection app-selection screen." | tee "$RESULTS/failure.txt"
  exit 1
fi
if grep -E -q 'FATAL EXCEPTION|Fatal signal|Process: dev[.]feiyu[.]faar' "$RESULTS/logcat.txt"; then
  echo "FAIL: Android reported an application crash." | tee "$RESULTS/failure.txt"
  exit 1
fi

echo "PASS: $RELEASE_TAG retained an app-owned MediaProjection session and active ProjectionService." | tee "$RESULTS/result.txt"
