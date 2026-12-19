#!/bin/zsh
# Builds the standalone Mock Interviewer app bundle from this package only.
# It never builds or touches the parent PermanentUnderclass package.
set -euo pipefail

package_dir="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${1:-debug}"
signing_identity="${MOCK_INTERVIEWER_SIGNING_IDENTITY:-}"

case "$configuration" in
    debug|release) ;;
    *)
        print -u2 "error: configuration must be 'debug' or 'release'"
        exit 1
        ;;
esac

cd "$package_dir"
swift build -c "$configuration" --product mock-interviewer
binary_dir="$(swift build -c "$configuration" --show-bin-path)"

app_dir="$package_dir/.build/MockInterviewer.app"
contents_dir="$app_dir/Contents"
if [[ "$app_dir" != "$package_dir/.build/MockInterviewer.app" ]]; then
    print -u2 "error: refusing to replace unexpected app bundle: $app_dir"
    exit 1
fi

/bin/rm -rf "$app_dir"
mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"
/usr/bin/install -m 0755 "$binary_dir/mock-interviewer" "$contents_dir/MacOS/mock-interviewer"
/usr/bin/install -m 0644 "$package_dir/AppBundle/Info.plist" "$contents_dir/Info.plist"
/usr/bin/install -m 0644 "$package_dir/README.md" "$contents_dir/Resources/README.md"

if [[ -z "$signing_identity" ]]; then
    signing_identity="$(
        security find-identity -v -p codesigning 2>/dev/null \
            | awk -F'"' '/Developer ID Application:/ { print $2; exit }'
    )"
fi
if [[ -z "$signing_identity" ]]; then
    signing_identity="-"
    print -u2 "warning: ad hoc signing; macOS may ask for microphone access again after rebuilding"
fi

touch "$app_dir"
codesign --force --sign "$signing_identity" "$app_dir"
codesign --verify --strict --verbose=1 "$app_dir"
print -u2 "Signed Mock Interviewer with: $signing_identity"
echo "$app_dir"
