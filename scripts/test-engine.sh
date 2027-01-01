#!/usr/bin/env bash
# Tests the engine's Swift side on Linux, in the Swift Docker image, against a build of core/.
#
# Usage: test-engine.sh <build of core/> <its libraries> [swift test arguments]
set -euo pipefail

core="$(cd "$1" && pwd)"
libraries="$(cd "$2" && pwd)"
shift 2
here="$(cd "$(dirname "$0")/.." && pwd)"
fixtures="$here/.build/fixtures"

mkdir -p "$here/.build"
python3 "$here/Tests/QuireEngineTests/make_fixtures.py" "$fixtures"
exec docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$here:/src" -w /src \
  -v "$core:/core:ro" -v "$libraries:/libraries:ro" \
  --tmpfs /small:size=3m,mode=1777 -e QUIRE_SMALL_DISK=/small \
  -e QUIRE_CORE=/core -e QUIRE_DEPS=/libraries -e QUIRE_FIXTURES=/src/.build/fixtures \
  swift:6.3-noble swift test --scratch-path .build/engine "$@"
