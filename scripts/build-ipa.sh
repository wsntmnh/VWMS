#!/bin/bash
# build-ipa.sh — build 上汽仓储 VWMS (single app target) unsigned and
# package it as an unsigned IPA.
#
# Usage: bash scripts/build-ipa.sh  (run from the repo root)
# Output: build/VWMS-unsigned.ipa
set -euo pipefail

cd "$(dirname "$0")/.."

echo "=== Build unit tests (compile check; no simulator on this runner) ==="
mkdir -p build
if ! xcodebuild build-for-testing -project VWMS.xcodeproj \
  -scheme VWMS \
  -configuration Debug \
  -sdk iphoneos \
  -derivedDataPath build/dd-test \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  > build/test-build.log 2>&1; then
  echo "❌ 测试编译失败，错误如下："
  grep -B3 -A8 -E "error:" build/test-build.log | head -150
  exit 1
fi
tail -5 build/test-build.log

echo "=== Build (unsigned app bundle, Release) ==="
xcodebuild -project VWMS.xcodeproj \
  -scheme VWMS \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

echo "=== Package Payload ==="
APP_PATH="build/dd/Build/Products/Release-iphoneos/VWMS.app"
if [ ! -d "$APP_PATH" ]; then
  echo "❌ 找不到 $APP_PATH"
  exit 1
fi
mkdir -p build/Payload
rm -rf build/Payload/VWMS.app
cp -R "$APP_PATH" build/Payload/
# 相机权限说明：原生扫码要用，缺了扫码会被系统拒绝。
/usr/bin/plutil -remove NSCameraUsageDescription build/Payload/VWMS.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert NSCameraUsageDescription -string '扫描车架号和条码，快速填入查询、入库、出库页面。' build/Payload/VWMS.app/Info.plist
# 声明支持简体中文，系统弹窗才显示中文；zh-Hans.lproj 也在源码里，双保险。
/usr/bin/plutil -remove CFBundleLocalizations build/Payload/VWMS.app/Info.plist 2>/dev/null || true
/usr/bin/plutil -insert CFBundleLocalizations -xml '<array><string>zh-Hans</string><string>en</string></array>' build/Payload/VWMS.app/Info.plist
cd build
rm -f VWMS-unsigned.ipa
zip -qr VWMS-unsigned.ipa Payload
ls -lh VWMS-unsigned.ipa
echo "✅ build/VWMS-unsigned.ipa"
