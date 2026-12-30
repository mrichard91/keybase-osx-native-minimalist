#!/bin/bash
# Build a publisher-authenticated, notarized artifact. No credential values are
# accepted on the command line: notarytool uses an existing Keychain profile.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
IDENTITY=""
NOTARY_PROFILE=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --identity) IDENTITY="${2:?Missing signing identity}"; shift 2 ;;
        --notary-profile) NOTARY_PROFILE="${2:?Missing Keychain profile}"; shift 2 ;;
        *) printf '%s\n' 'Usage: scripts/release-app.sh --identity "Developer ID Application: ..." --notary-profile NAME' >&2; exit 2 ;;
    esac
done
[ -n "$IDENTITY" ] && [ -n "$NOTARY_PROFILE" ] || {
    printf '%s\n' 'Both a Developer ID identity and an existing notarytool Keychain profile are required.' >&2
    exit 2
}
cd "$PROJECT_ROOT"
# Inspect this checkout, regardless of Git overrides inherited from an IDE,
# hook or parent shell. Enumerate names only; never print environment values.
while IFS= read -r release_git_variable; do
    case "$release_git_variable" in GIT_*) unset "$release_git_variable" ;; esac
done < <(compgen -e)
unset release_git_variable
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
REVISION="$(/usr/bin/git -c core.fsmonitor=false -c core.ignorestat=false -c core.hooksPath=/dev/null rev-parse --verify HEAD)"
check_source() { python3 scripts/check-release-source.py --root "$PROJECT_ROOT" --commit "$REVISION"; }
check_source
export KEYBASE_MINIMAL_RELEASE=1 KEYBASE_MINIMAL_SIGN_IDENTITY="$IDENTITY"
# The source check rejects ignored files, including bytecode caches the test
# suites would otherwise write beside the scripts.
export PYTHONDONTWRITEBYTECODE=1
source "$PROJECT_ROOT/scripts/backend-environment.sh"
bash scripts/test.sh
bash scripts/test-backend.sh
APP="$PROJECT_ROOT/build/release/Keybase Minimal.app"
bash scripts/build-app.sh --output "$APP"
python3 scripts/check-app-package.py --app "$APP" --release
"$APP/Contents/MacOS/KeybaseMinimal" --self-check
check_source
UPLOAD="$PROJECT_ROOT/build/release/notarization-upload.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$UPLOAD"
xcrun notarytool submit "$UPLOAD" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
/usr/sbin/spctl --assess --type execute --verbose=2 "$APP"
python3 scripts/check-app-package.py --app "$APP" --release
check_source
ARCH="$(go env GOARCH)"
ARCHIVE="$PROJECT_ROOT/build/release/Keybase-Minimal-macOS-$ARCH-${REVISION:0:12}.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
# Record the bare file name so the checksum verifies beside the download.
(cd "$(dirname "$ARCHIVE")" && /usr/bin/shasum -a 256 "$(basename "$ARCHIVE")") > "$ARCHIVE.sha256"
printf 'Notarized release artifact: %s\n' "$ARCHIVE"
