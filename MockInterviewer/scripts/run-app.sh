#!/bin/zsh
# Builds and opens Mock Interviewer. Only a previous Mock Interviewer instance
# (bundle com.newtypekk.mockinterviewer) is asked to quit; PermanentUnderclass
# and every other app are left alone.
set -euo pipefail

package_dir="$(cd "$(dirname "$0")/.." && pwd)"
bundle_identifier="com.newtypekk.mockinterviewer"

/usr/bin/osascript -l JavaScript >/dev/null <<JXA || true
ObjC.import('AppKit')
const apps = \$.NSRunningApplication.runningApplicationsWithBundleIdentifier('$bundle_identifier')
for (let index = 0; index < apps.count; ++index) { apps.objectAtIndex(index).terminate }
JXA
sleep 0.5

app_path="$("$package_dir/scripts/build-app.sh" "${1:-debug}" | tail -n 1)"
open "$app_path"
