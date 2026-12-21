#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
if [ -f Package.resolved ]; then
  node -e '
    const { pins } = JSON.parse(require("node:fs").readFileSync("Package.resolved", "utf8"))
    if (!Array.isArray(pins) || pins.length) throw new Error("Expected no package dependencies")
  '
fi
