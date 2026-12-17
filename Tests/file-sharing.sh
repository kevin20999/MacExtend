#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build
xcrun swiftc -swift-version 5 -parse-as-library Sources/{Wire,USBNetwork,NumericPairing,MacProfile,Brightness,WiredTrust,LinkChoice,FileSharing}.swift Tests/FileSharingTests.swift -o Build/FileSharingTests
Build/FileSharingTests
