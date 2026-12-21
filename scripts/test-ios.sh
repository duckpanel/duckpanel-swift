#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -z ${DEVELOPER_DIR:-} && $(xcode-select -p) == /Library/Developer/CommandLineTools ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

device=$(xcrun simctl list devices available | awk '
  /^-- / { ios = ($2 == "iOS") }
  ios && $1 == "iPhone" && !found {
    found = 1
    print substr($(NF-1), 2, 36), $NF
  }')
if [[ -z $device ]]; then
  echo "SKIP iOS simulator tests: no available iPhone or installed iOS runtime"
  exit 0
fi

for platform in iOS tvOS watchOS visionOS; do
  xcodebuild build -quiet -scheme Duckpanel -destination "generic/platform=$platform Simulator"
  echo "PASS $platform Simulator build"
done

read -r udid state <<< "$device"
if [[ $state == "(Shutdown)" ]]; then
  trap 'xcrun simctl shutdown "$udid" || true' EXIT
fi
xcodebuild test -scheme duckpanel-swift-Package -parallel-testing-enabled NO \
  -destination "platform=iOS Simulator,id=$udid"
echo "PASS iOS Simulator tests"
