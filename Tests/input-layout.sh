#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build/ModuleCache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path Build/ModuleCache \
    Sources/{DesktopSlide,InputLayout,SharedInput}.swift Tests/InputLayoutTests.swift -o Build/InputLayoutTests
Build/InputLayoutTests
