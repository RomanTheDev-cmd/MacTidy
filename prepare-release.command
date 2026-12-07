#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { print -u2 'Apple Silicon macOS required.'; exit 1; }
: "${MACTIDY_SIGNING_KEY:?Set MACTIDY_SIGNING_KEY to the original local signing key path.}"
[[ -f "$MACTIDY_SIGNING_KEY" ]] || { print -u2 'Signing key not found.'; exit 1; }
# Refuse a mismatched key before spending time building; never copy the key.
swift Tools/verify-prepared-release.swift --key "$MACTIDY_SIGNING_KEY"
./test.command
./package.command
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Source/Info.plist)
for name in MacSpace MacTidy; do
    pkg="$name-$version-arm64.pkg"
    swift Tools/verify-prepared-release.swift "dist/$pkg" "dist/$pkg.sig"
    (cd dist && /usr/bin/shasum -a 256 -c "$pkg.sha256")
done
cmp "dist/MacSpace-$version-arm64.pkg" "dist/MacTidy-$version-arm64.pkg"
(cd dist && /usr/bin/shasum -a 256 -c ClamAV-1.5.4-source.tar.gz.sha256)
print 'Local release files verified. Nothing was published. Create a normal GitHub release v'"$version"' only after reviewing and testing the update.'
