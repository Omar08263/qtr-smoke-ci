#!/usr/bin/env bash
# Qatarat Masr v3.1.2 (noads build) — runtime smoke test on Redroid arm64.
# App: com.dynamo.egypt_trains / 3.1.2 (21), launcher .MainActivity (Flutter).
# Build under test: genuine Play 3.1.2 with the 6 AdMob load calls removed
# (banner x1, rewarded x2, app-open x2, interstitial x1) — statically verified.
# This run proves at runtime: installs, launches, navigates without crashing,
# and shows no ads / fires no ad-load traffic in logcat.
# APK comes from this repo's release asset (48 MB — not committed to git).
set -u
mkdir -p artifacts
exec > >(tee artifacts/run.log) 2>&1

APK="Qatarat-Masr-v3.1.2-noads-v2.apk"
APK_SHA256="ff9a4dd23e6eff5b7a980c83eea821604972f4bb8c058f8a7fcaeee26da35a7a"
APK_SIZE=48224217
TAG="qatarat-3.1.2-noads-v2-test"
PKG="com.dynamo.egypt_trains"
ACT="com.dynamo.egypt_trains/.MainActivity"
DEV="localhost:5555"
INSTALL_OK=0
ALIVE_END=0

echo "== host =="
uname -m
nproc; free -h | head -2; df -h . | tail -1
docker --version || echo "NO DOCKER"
if ! command -v adb >/dev/null; then
  echo "adb missing — installing"
  sudo apt-get update -qq && sudo apt-get install -y -qq adb || echo "apt adb install FAILED"
fi
adb --version | head -1 || echo "adb STILL MISSING"

echo "== download APK from release asset =="
if command -v gh >/dev/null; then
  gh release download "$TAG" --repo Omar08263/qtr-smoke-ci --pattern "$APK" --clobber 2>&1 | tail -3 || true
fi
if [ ! -f "$APK" ]; then
  echo "gh download failed — trying direct public URL"
  curl -L --fail -o "$APK" "https://github.com/Omar08263/qtr-smoke-ci/releases/download/$TAG/$APK" 2>&1 | tail -3 || true
fi
ls -la "$APK" 2>&1
ACTUAL_SIZE=$(stat -c%s "$APK" 2>/dev/null || echo 0)
echo "expected size $APK_SIZE, actual $ACTUAL_SIZE"
if [ "$ACTUAL_SIZE" != "$APK_SIZE" ]; then
  echo "APK SIZE MISMATCH — download incomplete or wrong file"
  echo "RESULT: APK_DOWNLOAD_FAILED" > artifacts/RESULT.md
  exit 1
fi
echo "$APK_SHA256  $APK" | sha256sum -c - 2>&1 || { echo "SHA256 MISMATCH"; echo "RESULT: APK_SHA256_MISMATCH" > artifacts/RESULT.md; exit 1; }

echo "== kernel modules (binder/ashmem) =="
sudo modprobe binder_linux devices="binder,hwbinder,vndbinder" 2>&1 || echo "binder_linux modprobe FAILED (may be built-in or absent)"
sudo modprobe ashmem_linux 2>&1 || echo "ashmem_linux modprobe FAILED (may be built-in or absent)"
ls -l /dev/binder* /dev/ashmem 2>&1 || echo "NO binder/ashmem devices after modprobe"

echo "== pull Redroid arm64 image =="
docker pull redroid/redroid:13.0.0-latest 2>&1 | tail -5
docker image inspect redroid/redroid:13.0.0-latest --format '{{.Architecture}} {{.Os}}' 2>&1

echo "== start Redroid =="
MOUNTS=""
for d in binder hwbinder vndbinder ashmem; do
  if [ -e "/dev/$d" ]; then MOUNTS="$MOUNTS -v /dev/$d:/dev/$d"; fi
done
echo "device mounts:$MOUNTS"
# shellcheck disable=SC2086
docker run -d --privileged --name redroid $MOUNTS -p 5555:5555 \
  redroid/redroid:13.0.0-latest androidboot.redroid_gpu_mode=guest 2>&1
sleep 5
docker ps --filter name=redroid --format '{{.Status}} {{.Image}}' 2>&1
docker logs redroid 2>&1 | tail -20 || true

echo "== wait for adb + boot_completed (up to 600s) =="
BOOT_OK=0
for i in $(seq 1 60); do
  adb connect "$DEV" >/dev/null 2>&1 || true
  if adb -s "$DEV" shell getprop sys.boot_completed 2>/dev/null | grep -q '1'; then
    BOOT_OK=1; echo "boot_completed after ~$((i * 10))s"; break
  fi
  sleep 10
done
if [ "$BOOT_OK" != "1" ]; then
  echo "REDROID DID NOT BOOT in 600s"
  docker logs redroid > artifacts/redroid-docker.log 2>&1 || true
  adb -s "$DEV" shell getprop 2>&1 | head -20 || true
  echo "RESULT: REDROID_BOOT_FAILED" > artifacts/RESULT.md
  exit 1
fi

echo "== device identity (must be arm64) =="
adb -s "$DEV" shell getprop ro.product.cpu.abi
adb -s "$DEV" shell getprop ro.build.version.release
adb -s "$DEV" shell getprop ro.product.model
adb -s "$DEV" shell uname -m
adb -s "$DEV" shell wm size

echo "== install APK =="
adb -s "$DEV" logcat -c 2>&1 || true
adb -s "$DEV" install -r -g "$APK" 2>&1 | tee artifacts/install.log
if ! grep -q "Success" artifacts/install.log; then
  echo "install attempt 1 failed, retrying once after 30s"
  sleep 30
  adb -s "$DEV" install -r -g "$APK" 2>&1 | tee -a artifacts/install.log
fi
if grep -q "Success" artifacts/install.log; then
  INSTALL_OK=1
  echo "INSTALL: SUCCESS"
else
  echo "INSTALL: FAILED"
fi
adb -s "$DEV" shell pm path "$PKG" 2>&1 | tee -a artifacts/install.log || true
adb -s "$DEV" shell dumpsys package "$PKG" 2>/dev/null | grep -E "versionCode|versionName" | head -5 || true

shot() {
  local name="$1"
  adb -s "$DEV" exec-out screencap -p > "artifacts/$name" 2>/dev/null || true
  ls -la "artifacts/$name" 2>&1 || true
}

alive() {
  adb -s "$DEV" shell pidof "$PKG" 2>/dev/null | tr -d '\r'
}

focus() {
  adb -s "$DEV" shell dumpsys window windows 2>/dev/null | grep -i "mCurrentFocus" | head -2 || true
}

if [ "$INSTALL_OK" = "1" ]; then
  # Screen size for tap coordinates (fractions of the real size).
  SIZE=$(adb -s "$DEV" shell wm size 2>/dev/null | grep -oE '[0-9]+x[0-9]+' | tail -1)
  W=${SIZE%x*}; H=${SIZE#*x}
  [ -z "${W:-}" ] && W=720; [ -z "${H:-}" ] && H=1280
  echo "screen: ${W}x${H}"
  CX=$((W / 2)); CY=$((H / 2))
  LOWY=$((H * 3 / 4)); HIGHY=$((H / 4))

  echo "== launch MainActivity =="
  adb -s "$DEV" shell am start -W -n "$ACT" 2>&1 | tee artifacts/launch.log || true

  echo "== +20s: first screen =="
  sleep 20
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  focus | tee -a artifacts/launch.log
  shot screen-01-launch.png

  echo "== +30s more: settled home =="
  sleep 30
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  focus | tee -a artifacts/launch.log
  shot screen-02-home.png

  echo "== navigate: tap center =="
  adb -s "$DEV" shell input tap "$CX" "$CY" 2>&1 || true
  sleep 6
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  shot screen-03-tap-center.png

  echo "== navigate: swipe up (scroll) =="
  adb -s "$DEV" shell input swipe "$CX" "$LOWY" "$CX" "$HIGHY" 400 2>&1 || true
  sleep 5
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  shot screen-04-scroll.png

  echo "== navigate: tap lower area =="
  adb -s "$DEV" shell input tap "$CX" "$LOWY" 2>&1 || true
  sleep 6
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  focus | tee -a artifacts/launch.log
  shot screen-05-tap-lower.png

  echo "== navigate: back, then tap upper area =="
  adb -s "$DEV" shell input keyevent KEYCODE_BACK 2>&1 || true
  sleep 4
  adb -s "$DEV" shell input tap "$CX" "$HIGHY" 2>&1 || true
  sleep 6
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  shot screen-06-tap-upper.png

  echo "== idle 30s (app-open ad would fire on resume/launch if present) =="
  adb -s "$DEV" shell input keyevent KEYCODE_HOME 2>&1 || true
  sleep 8
  adb -s "$DEV" shell am start -W -n "$ACT" 2>&1 | tee -a artifacts/launch.log || true
  sleep 22
  echo "pid: $(alive)" | tee -a artifacts/launch.log
  focus | tee -a artifacts/launch.log
  shot screen-07-resume.png

  if [ -n "$(alive)" ]; then ALIVE_END=1; fi
  echo "ALIVE_AT_END: $ALIVE_END" | tee -a artifacts/launch.log
fi

echo "== capture logcat =="
adb -s "$DEV" logcat -d > artifacts/logcat.txt 2>&1 || echo "logcat -d FAILED"
adb -s "$DEV" logcat -d -b crash > artifacts/logcat-crash.txt 2>&1 || true
docker logs redroid > artifacts/redroid-docker.log 2>&1 || true
wc -l artifacts/logcat.txt artifacts/logcat-crash.txt 2>&1 || true

echo "== crash scan =="
grep -i -B2 -A40 "FATAL EXCEPTION" artifacts/logcat.txt > artifacts/fatal.txt 2>/dev/null || true
if [ -s artifacts/fatal.txt ]; then
  echo "FATAL EXCEPTION FOUND:"
  cat artifacts/fatal.txt
else
  echo "no FATAL EXCEPTION in logcat"
fi
grep -iE "AndroidRuntime|Process: $PKG|has died|Force finishing" artifacts/logcat.txt | head -40 > artifacts/runtime-lines.txt 2>/dev/null || true
cat artifacts/runtime-lines.txt 2>/dev/null || true

echo "== ad evidence scan (load/show/traffic must be absent) =="
grep -inE "doubleclick|googleads|googlesyndication|pagead2|onAdLoaded|onAdShowedFullScreenContent|onAdFailedToLoad|Ad failed to load|loadAd\(|InterstitialAd|RewardedAd|AppOpenAd|BannerAd|MobileAds|AdsMobileSdk|ads\.google|admob" artifacts/logcat.txt > artifacts/ad-lines.txt 2>/dev/null || true
if [ -s artifacts/ad-lines.txt ]; then
  echo "AD-RELATED LINES (inspect: init-only lines are expected, load/show/traffic are failures):"
  cat artifacts/ad-lines.txt
else
  echo "no ad-related lines at all in logcat"
fi
AD_LOAD_COUNT=$(grep -ciE "doubleclick|googleads|googlesyndication|pagead2|onAdLoaded|onAdShowedFullScreenContent|onAdFailedToLoad|Ad failed to load|loadAd\(" artifacts/logcat.txt 2>/dev/null || true)
AD_LOAD_COUNT=${AD_LOAD_COUNT:-0}
echo "AD_LOAD_TRAFFIC_LINES: $AD_LOAD_COUNT"

FATAL_FOUND=no; [ -s artifacts/fatal.txt ] && FATAL_FOUND=yes
{
  echo "RESULT: install_ok=$INSTALL_OK alive_at_end=$ALIVE_END fatal_found=$FATAL_FOUND ad_load_traffic_lines=$AD_LOAD_COUNT"
  echo "device: $(adb -s "$DEV" shell getprop ro.product.model 2>/dev/null | tr -d '\r') Android $(adb -s "$DEV" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r') abi $(adb -s "$DEV" shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r')"
  echo "apk: $APK sha256 $APK_SHA256"
  echo "screenshots: screen-01-launch.png screen-02-home.png screen-03-tap-center.png screen-04-scroll.png screen-05-tap-lower.png screen-06-tap-upper.png screen-07-resume.png"
} | tee artifacts/RESULT.md

docker rm -f redroid >/dev/null 2>&1 || true

if [ "$INSTALL_OK" = "1" ] && [ "$ALIVE_END" = "1" ] && [ "$FATAL_FOUND" = "no" ] && [ "$AD_LOAD_COUNT" = "0" ]; then
  echo "DONE: install + launch + navigate OK, no crash, no ad load traffic"
  exit 0
fi
echo "DONE WITH FAILURES: install_ok=$INSTALL_OK alive_at_end=$ALIVE_END fatal_found=$FATAL_FOUND ad_load_traffic_lines=$AD_LOAD_COUNT"
exit 1
