#!/bin/zsh
# Build a desktop-only Developer ID app, notarize it, and create a stapled ZIP.
set -euo pipefail
if (( $# != 1 )) || [[ -z ${SIGN_IDENTITY:-} || -z ${NOTARY_PROFILE:-} ]]; then
  print -u2 'Usage: SIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=profile scripts/make-distribution.zsh NEW_OUTPUT_DIR'
  exit 2
fi
repo=${0:A:h:h}
destination=${1:A}
[[ ! -e "$destination" && ! -L "$destination" ]] || { print -u2 'Choose a new output directory.'; exit 2; }
mkdir -p "$destination"

SKIP_HOME=1 DISTRIBUTION_SIGNING=1 "${0:A:h}/make-app.zsh" "$destination"
app="$destination/Threshold XR.app"
upload="$destination/Threshold-XR-notary-upload.zip"
archive="$destination/Threshold-XR.zip"
/usr/bin/ditto -c -k --norsrc --keepParent "$app" "$upload"
/usr/bin/python3 -B "$repo/release/audit-desktop.py" "$app" "$upload"
/usr/bin/xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" --wait
/usr/bin/xcrun stapler staple "$app"
/usr/bin/xcrun stapler validate "$app"
/usr/sbin/spctl --assess --type execute --verbose "$app"
/usr/bin/ditto -c -k --norsrc --keepParent "$app" "$archive"
/usr/bin/python3 -B "$repo/release/audit-desktop.py" "$app" "$archive"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
/usr/bin/ditto -x -k "$archive" "$scratch"
/usr/bin/codesign --verify --deep --strict "$scratch/Threshold XR.app"
/usr/bin/xcrun stapler validate "$scratch/Threshold XR.app"
print "Verified distribution: $archive"
