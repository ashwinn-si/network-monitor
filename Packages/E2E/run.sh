#!/bin/sh
# Usage: ./run.sh [work folder]. Needs Google Chrome, Node and internet access.
# A debug build, because the test reaches internal hooks with @testable.
cd "$(dirname "$0")" || exit 1
swift build -j 4 -q || exit 1
exec .build/debug/E2E "$@"
