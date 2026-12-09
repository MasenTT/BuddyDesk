#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
"$ROOT/scripts/build.sh"
APP="$ROOT/dist/BuddyDesk.app/Contents/MacOS/BuddyDesk"
"$APP" --self-test
"$APP" --rename-test
"$APP" --latency-test
"$APP" --dynamic-test
