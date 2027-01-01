#!/bin/bash
# Run from a checkout root, or pass GAZE_SOURCE_ROOT to benchmark another revision.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "${GAZE_SOURCE_ROOT:-$here/../../..}"
out="$PWD/.build/camera-benchmark"
mkdir -p "$out"
flags=(-O -whole-module-optimization -swift-version 6 -package-name gaze
    -target "$(uname -m)-apple-macosx26.0" -I "$out" -L "$out")

build_module() {
    local name="$1"
    shift
    swiftc "${flags[@]}" -enable-testing -module-name "$name" -parse-as-library \
        -emit-library -emit-module -emit-module-path "$out/$name.swiftmodule" \
        -o "$out/lib$name.dylib" -Xlinker -install_name -Xlinker "@rpath/lib$name.dylib" \
        Sources/"$name"/*.swift "$@"
}

build_module GazeCore
build_module GazeCamera -lGazeCore
build_module GazeRecognition Sources/GazeRecognition/Liveness/*.swift -lGazeCamera -lGazeCore
# Older comparison checkouts predate the batch diagnostic.
if grep -q 'var enrollmentBatchForTesting' Sources/GazeRecognition/FaceEmbedder.swift; then
    flags+=(-D REPORT_ENROLLMENT_BATCH)
fi
swiftc "${flags[@]}" -Xlinker -rpath -Xlinker @executable_path \
    -lGazeCore -lGazeCamera -lGazeRecognition "$here/main.swift" -o "$out/measure"
"$out/measure" "$@"
