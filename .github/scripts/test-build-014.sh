#!/usr/bin/env bash
set -Eeuo pipefail

mkdir -p test-results

# Wait for ADB and Android framework readiness before issuing commands.
adb wait-for-device
BOOTED=""
for attempt in $(seq 1 90); do
  BOOTED="$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
  if [ "$BOOTED" = "1" ]; then
    break
  fi
  sleep 5
done
if [ "$BOOTED" != "1" ]; then
  echo "FAIL: Android framework did not finish booting." | tee test-results/failure.txt
  adb devices -l > test-results/adb-devices.txt 2>&1 || true
  exit 1
fi

adb devices -l > test-results/adb-devices.txt
adb install -r apks/build-014-app-debug.apk 2>&1 | tee test-results/install.txt
adb logcat -c
adb shell am force-stop dev.feiyu.faar || true

set +e
adb shell am start -W -n dev.feiyu.faar/.FaarControlCenterActivity > test-results/activity-start.txt 2>&1
START_STATUS=$?
set -e

sleep 15
adb logcat -d -v threadtime > test-results/logcat.txt 2>&1 || true
adb shell dumpsys activity activities > test-results/activities.txt 2>&1 || true
adb shell pidof dev.feiyu.faar > test-results/app-pid.txt 2>&1 || true

if grep -E -q 'FATAL EXCEPTION|Fatal signal|Process: dev[.]feiyu[.]faar' test-results/logcat.txt; then
  echo "FAIL: Android reported an application crash." | tee test-results/failure.txt
  exit 1
fi
if [ "$START_STATUS" -ne 0 ]; then
  echo "FAIL: launcher activity could not be started." | tee test-results/failure.txt
  exit 1
fi
if [ ! -s test-results/app-pid.txt ]; then
  echo "FAIL: application process is not running." | tee test-results/failure.txt
  exit 1
fi
if ! grep -q 'dev.feiyu.faar' test-results/activities.txt; then
  echo "FAIL: application activity was not found in the activity dump." | tee test-results/failure.txt
  exit 1
fi
echo "PASS: APK installed, app process is running, and an app activity is present." | tee test-results/result.txt
