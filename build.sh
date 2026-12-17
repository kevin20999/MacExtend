#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
build_dir="${MAC_EXTEND_BUILD_DIR:-Build}"
app="$build_dir/Mac 扩展屏.app"
executable="$app/Contents/MacOS/MacExtend"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" Build/ModuleCache

swift_optimization="-Onone"
clang_optimization="-O0"
if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
    swift_optimization="-O"
    clang_optimization="-O2"
fi

for architecture in arm64 x86_64; do
    target="$architecture-apple-macos11.0"
    xcrun clang -target "$target" -isysroot "$sdk" -fobjc-arc "$clang_optimization" \
        -c Sources/VirtualDisplay.m -o "$build_dir/VirtualDisplay-$architecture.o"
    xcrun clang -target "$target" -isysroot "$sdk" -fobjc-arc "$clang_optimization" \
        -c Sources/BooxUSB.m -o "$build_dir/BooxUSB-$architecture.o"
    xcrun swiftc -swift-version 5 -target "$target" -sdk "$sdk" \
        -module-cache-path Build/ModuleCache -import-objc-header Sources/MacExtend.h \
        "$swift_optimization" Sources/*.swift "$build_dir/BooxUSB-$architecture.o" -framework IOKit "$build_dir/VirtualDisplay-$architecture.o" \
        -Xlinker -weak_framework -Xlinker ScreenCaptureKit -o "$build_dir/MacExtend-$architecture"
done

cp Info.plist "$app/Contents/Info.plist"
cp Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
mkdir -p "$app/Contents/Resources/Devices"
cp Assets/Devices/*.png "$app/Contents/Resources/Devices/"
xcrun lipo -create "$build_dir/MacExtend-arm64" "$build_dir/MacExtend-x86_64" -output "$executable"

if [[ -n "${MAC_EXTEND_SIGN_IDENTITY:-}" ]]; then
    codesign --force --entitlements Audio.entitlements --options runtime --timestamp --sign "$MAC_EXTEND_SIGN_IDENTITY" "$app"
else
    codesign --force --entitlements Audio.entitlements --sign - "$app"
fi
codesign --verify --strict --deep --all-architectures "$app"
xcrun lipo -archs "$executable"
