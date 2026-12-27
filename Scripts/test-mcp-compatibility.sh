#!/usr/bin/env bash
# Build a separate consumer with Swift 6.2.3+ so MCP never enters the SDK's own graph.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
ln -s "$root" "$work/licenseseat-swift"
mkdir -p "$work/App/Sources/Check"

cat > "$work/App/Package.swift" <<'SWIFT'
// swift-tools-version:6.2.3
import PackageDescription
let package = Package(
    name: "Check",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(path: "../licenseseat-swift"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0")
    ],
    targets: [
        .executableTarget(name: "Check", dependencies: [
            .product(name: "LicenseSeat", package: "licenseseat-swift"),
            .product(name: "MCP", package: "swift-sdk")
        ])
    ]
)
SWIFT

cat > "$work/App/Sources/Check/main.swift" <<'SWIFT'
import LicenseSeat
import MCP

print(LicenseSeatConfig.self, MCP.Client.self)
SWIFT

swift run --package-path "$work/App" --jobs "${SWIFT_JOBS:-4}" Check
