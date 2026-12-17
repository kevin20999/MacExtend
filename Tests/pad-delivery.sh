#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build/ModuleCache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path Build/ModuleCache \
 Sources/{Video,Wire,WiredTrust,NumericPairing,MacProfile,Brightness}.swift iPad/PadProtocol.swift Tests/PadDelivery.swift -o Build/PadDelivery
Build/PadDelivery
