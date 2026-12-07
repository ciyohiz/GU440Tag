#!/usr/bin/env bash
# 在 macOS 上一条命令出 IPA：bash build-ipa.sh
# 产物 build/NFCFrameTest.ipa，无签名但已注入 NFC entitlement，可直接丢给 TrollStore。
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="NFCFrameTest"
BUILD_DIR="build"
IPA="$BUILD_DIR/$APP_NAME.ipa"

command -v xcodebuild >/dev/null || { echo "缺少 Xcode"; exit 1; }
command -v xcodegen  >/dev/null || { echo "缺少 xcodegen：brew install xcodegen"; exit 1; }

xcodegen generate

xcodebuild \
  -project "$APP_NAME.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration Release \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -derivedDataPath "$BUILD_DIR/dd" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build

APP="$BUILD_DIR/dd/Build/Products/Release-iphoneos/$APP_NAME.app"
[ -d "$APP" ] || { echo "没找到构建产物：$APP"; exit 1; }

# 把 NFC entitlement 写进二进制。TrollStore 重签名时会保留它；
# 不注入的话，装上去 NFCTagReaderSession.readingAvailable 会是 false。
codesign --force --sign - --entitlements "$APP_NAME.entitlements" "$APP"

rm -rf "$BUILD_DIR/Payload" "$IPA"
mkdir -p "$BUILD_DIR/Payload"
cp -R "$APP" "$BUILD_DIR/Payload/"
( cd "$BUILD_DIR" && zip -qry "$APP_NAME.ipa" Payload )
rm -rf "$BUILD_DIR/Payload"

echo
echo "IPA: $(pwd)/$IPA"
echo "TrollStore 里选这个文件安装。装完打开 App，看底部是不是「Core NFC 可用」。"
