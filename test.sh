#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
xcrun swiftc -swift-version 5 Sources/Finding.swift Sources/Cleanup.swift Sources/Scanner.swift \
    Sources/DiskWalker.swift Sources/FileKind.swift Sources/CatalogIndex.swift Sources/CatalogModel.swift \
    Sources/ScanPrivacy.swift Sources/Removal.swift Sources/ResidueScanner.swift Sources/SingleTarget.swift \
    Tests/*.swift -o build/Smoke
build/Smoke
