#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
"$ROOT/scripts/build.sh"
APP="$ROOT/dist/AgentDesk.app/Contents/MacOS/AgentDesk"
"$APP" --brand-test
"$APP" --sprite-test
"$APP" --self-test
"$APP" --rename-test
"$APP" --latency-test
"$APP" --dynamic-test
"$APP" --conversation-test
"$APP" --timeline-test
"$APP" --bridge-test --bridge-real-expiry
"$APP" --dot-events-test --dot-real-expiry
/usr/bin/python3 "$ROOT/tests/test_dot_publisher.py"
"$APP" --chatgpt-links-test
"$APP" --chatgpt-work-test
/usr/bin/python3 "$ROOT/tests/test_dot_publisher.py" 'ChatGPT Work'
