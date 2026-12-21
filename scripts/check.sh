#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# Swift Testing requires full Xcode when standalone Command Line Tools are selected.
if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(xcode-select -p)" = /Library/Developer/CommandLineTools ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
./scripts/format-check.sh
./scripts/lint.sh
contract=$(./scripts/contract.sh)
./scripts/test.sh
./scripts/test-ios.sh
./scripts/audit.sh
DUCKPANEL_CONTRACT=${DUCKPANEL_CONTRACT:-$contract} ./scripts/conformance.sh
