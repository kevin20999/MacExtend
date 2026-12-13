#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build/ModuleCache
xcrun clang -fobjc-arc -DMAC_EXTEND_CHECK -c Sources/VirtualDisplay.m -o Build/FrameDeliveryDisplay.o
xcrun swiftc -swift-version 5 -parse-as-library -D MAC_EXTEND_CHECK \
    -module-cache-path Build/ModuleCache -import-objc-header Sources/VirtualDisplay.h \
    Sources/{Capture,DesktopSlide,InputLayout,InkQuality,Video,WhitePoint,Wire}.swift Tests/FrameDelivery.swift \
    Build/FrameDeliveryDisplay.o -o Build/FrameDelivery
Build/FrameDelivery
