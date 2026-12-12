#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build/ModuleCache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path Build/ModuleCache \
    Sources/Wire.swift Tests/InputWireTests.swift -o Build/InputWireTests
Build/InputWireTests
