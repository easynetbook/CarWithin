#!/bin/bash
# 在 macOS (GitHub Actions runner) 上把「亿联」补丁编译成 unsigned IPA。
# 由 .github/workflows/build-yilian.yml 调用；也可在本机 Mac 直接运行。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
echo "== 工程根目录: $ROOT =="

# 1) 确认是官方基线；若补丁已应用则跳过，保证可重复运行。
if grep -q "yilianEnabled" App/ReceiverConfiguration.swift; then
  echo "== 检测到补丁已应用，跳过 patch =="
else
  echo "== 应用亿联补丁 =="
  for p in build/*.patch; do
    patch -p1 < "$p"
  done
  cp build/YilianOutput.swift App/YilianOutput.swift
fi

# 2) 用官方脚本重新生成工程（脚本用 glob('App/*.swift')，自动纳入 YilianOutput.swift）。
#    保留官方 Bundle ID，不设 DEVELOPMENT_TEAM —— 产出未签名 IPA，交给 Sideloadly 重签。
echo "== 生成 Xcode 工程 =="
python3 Tools/generate_project.py

# 3) 编译 iOS 真机 Release 版，完全关闭签名。
echo "== xcodebuild 编译（device / Release / 无签名）=="
BUILD_DIR="$ROOT/build/derived"
xcodebuild \
  -project TDSCarKit.xcodeproj \
  -scheme TDSCarKit \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$BUILD_DIR" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  IPHONEOS_DEPLOYMENT_TARGET=16.0 \
  build

APP="$BUILD_DIR/Build/Products/Release-iphoneos/TDSCarKit.app"
if [ ! -d "$APP" ]; then
  echo "!! 找不到编译产物: $APP" >&2
  exit 1
fi

# 4) 打包成 unsigned IPA（Payload/TDSCarKit.app → zip）。
echo "== 打包 IPA =="
STAGE="$ROOT/build/ipa/Payload"
rm -rf "$ROOT/build/ipa"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/TDSCarKit.app"
# 移除签名残留（若有），保证是未签名包，供 Sideloadly 重签。
rm -rf "$STAGE/TDSCarKit.app/_CodeSignature" "$STAGE/TDSCarKit.app/embedded.mobileprovision"
cd "$ROOT/build/ipa"
zip -q -r ../CarWithin-1.0.6-yilian-unsigned.ipa Payload
cd "$ROOT"

IPA="$ROOT/build/CarWithin-1.0.6-yilian-unsigned.ipa"
echo "== IPA 生成: $IPA =="
ls -lh "$IPA"
shasum -a 256 "$IPA" | tee "$ROOT/build/SHA256.txt"

# 5) 核对包内参数，确认补丁确实编进去了。
echo "== 核对 Info.plist =="
python3 - "$APP" <<'PY'
import sys, pathlib, plistlib
app = pathlib.Path(sys.argv[1])
info = plistlib.loads((app/"Info.plist").read_bytes())
for k in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion", "MinimumOSVersion"):
    print(f"{k} = {info.get(k)}")
PY
echo "== 完成 =="
