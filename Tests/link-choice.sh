#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build/ModuleCache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path Build/ModuleCache \
    Sources/{Wire,USBNetwork,NumericPairing,MacProfile,Brightness,WiredTrust,LinkChoice}.swift Tests/LinkChoiceTests.swift -o Build/LinkChoiceTests
Build/LinkChoiceTests
