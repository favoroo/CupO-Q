#!/bin/bash
# POC helper: install the debug APK on the connected Android TV and drive the
# TVBox .jar bridge selfCheck over ADB, printing per-step results for the
# go/no-go decision. Requires: adb device connected + TVBox spider jar pushed.
set -e
ADB="${ADB:-/Users/a1/Library/Android/sdk/platform-tools/adb}"
APK="${APK:-build/app/outputs/flutter-apk/app-debug.apk}"
JAR_URL="${JAR_URL:-https://img2.gelonghui.com/library/e8e98-1943892b-5e65-47df-a8e0-5e11db6adde1.png}"
SPIDER="${SPIDER:-FirstAid}"
PKG=com.cupo.x

echo "== devices"; "$ADB" devices
echo "== install"; "$ADB" install -r "$APK"
echo "== push spider jar";
TMP=$(mktemp -d); curl -sSL -o "$TMP/spider.jar" "$JAR_URL"
unzip -t "$TMP/spider.jar" >/dev/null && echo "jar ok"
"$ADB" push "$TMP/spider.jar" /data/local/tmp/tvbox_spider.jar
"$ADB" shell run-as $PKG mkdir -p files/tvbox_jars || true
"$ADB" shell "run-as $PKG cp /data/local/tmp/tvbox_spider.jar files/tvbox_jars/spider.jar" || \
  echo "note: fall back to app-private download path if run-as is blocked"
echo "== launch app"; "$ADB" shell monkey -p $PKG -c android.intent.category.LAUNCHER 1 >/dev/null
echo "== logcat filter"; "$ADB" logcat -c
"$ADB" logcat -d -s CupoTVBoxJar:V | tail -40
echo
echo "Next: trigger selfCheck from the app (debug only) with:"
echo "  channel com.cupo.x/tvbox_jar  method selfCheck  args {className:"$SPIDER", ext:""}"
echo "Expected steps map: home/category/search/detail/play with no ERROR entries."
rm -rf "$TMP"
