#!/bin/bash
# Everything needed before opening the project in Xcode (needs Homebrew).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || brew install xcodegen
scripts/fetch-vlckit.sh
xcodegen generate
