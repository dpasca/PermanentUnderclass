#!/bin/zsh
# Offline tests: synthetic fixtures only, no network, microphone, Keychain
# writes or user settings.
set -euo pipefail
cd "$(dirname "$0")/.."
swift test "$@"
