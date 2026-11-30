#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="$PROJECT_ROOT/.build/shared-audio-probe"
SPARKLE_DIR="$PROJECT_ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --build-only ) ]]; then
    echo "Usage: $0 [--build-only]" >&2
    exit 2
fi
if [[ ! -d "$SPARKLE_DIR/Sparkle.framework" ]]; then
    echo "Run ./scripts/test.sh first to resolve the Sparkle dependency." >&2
    exit 1
fi
mkdir -p "$OUTPUT_DIR" "$PROJECT_ROOT/.build/ModuleCache"
sources=()
for source in "$PROJECT_ROOT"/Sources/MyWallpaper/*.swift; do
    if [[ "${source##*/}" != MyWallpaperApp.swift ]]; then sources+=("$source"); fi
done
xcrun swiftc -parse-as-library -swift-version 6 \
    -module-cache-path "$PROJECT_ROOT/.build/ModuleCache" \
    -F "$SPARKLE_DIR" -framework Sparkle -Xlinker -rpath -Xlinker "$SPARKLE_DIR" \
    "${sources[@]}" "$PROJECT_ROOT/Tests/Integration/SharedAudioProbe.swift" \
    -o "$OUTPUT_DIR/shared-audio-probe"
if [[ "${1:-}" == --build-only ]]; then
    echo "Built $OUTPUT_DIR/shared-audio-probe"
    exit 0
fi
# Silent generated fixtures and this process's windows only; no app preferences or libraries.
exec "$OUTPUT_DIR/shared-audio-probe" "$OUTPUT_DIR"
