#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
xcrun swiftc -swift-version 5 Sources/Finding.swift Sources/Scanner.swift Tests/Smoke.swift -o build/Smoke
build/Smoke
