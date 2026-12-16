#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
native="$PWD/native-mac"
mkdir -p "$native/.build"
export TMPDIR="$native/.build"
npm exec -- tsc -p native-mac/tsconfig.json
swiftc -parse-as-library "$native/Sources/Vault.swift" "$native/tests/VaultChecks.swift" -o "$native/.build/vault-checks"
"$native/.build/vault-checks"
swiftc -O -parse-as-library "$native"/Sources/{Vault,Library,PaperStyle}.swift "$native/tests/Responsiveness.swift" -o "$native/.build/latency"
"$native/.build/latency"
bash "$native/build.sh"
fixture=$(mktemp -d "$native/.build/smoke.XXXXXX")
printf 'Isolated test output: %s\n' "$fixture"
"$native/dist/Vellum Native.app/Contents/MacOS/VellumNative" --self-test --vault "$fixture/vault" --screenshot "$fixture/window.png"
