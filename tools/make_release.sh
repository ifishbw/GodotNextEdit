#!/usr/bin/env bash
# Builds dist/next_edit-<version>.zip from the last commit (same as make_release.ps1,
# for Linux and macOS) and checks it against the Godot Asset Library / Asset Store rules.
# Commit your changes first: only committed files go into the zip.
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version="\([^"]*\)".*/\1/p' addons/next_edit/plugin.cfg)
[ -n "$version" ] || { echo "No version in plugin.cfg" >&2; exit 1; }

if [ -n "$(git status --porcelain -- addons)" ]; then
  echo "warning: addons/ has uncommitted changes; they are NOT in the zip:" >&2
  git status --porcelain -- addons >&2
fi

mkdir -p dist
zip="dist/next_edit-$version.zip"
git archive --format=zip -o "$zip" HEAD
listing=$(unzip -Z1 "$zip")

fail=0
check() { # check <description> <condition-exit-status>
  if [ "$2" -eq 0 ]; then echo "ok    $1"; else echo "FAIL  $1" >&2; fail=1; fi
}
has()  { grep -qx "$1" <<<"$listing"; }
lacks() { ! grep -Eq "$1" <<<"$listing"; }

has "addons/next_edit/plugin.cfg"; check "plugin.cfg under addons/next_edit/" $?
has "addons/next_edit/LICENSE";    check "LICENSE inside the plugin folder" $?
has "addons/next_edit/README.md";  check "README.md inside the plugin folder" $?
! grep -Ev '^addons/(next_edit/.*)?$' <<<"$listing" | grep -q .; check "nothing outside addons/next_edit/" $?
lacks '(\.git|\.DS_Store|Thumbs\.db|__MACOSX|\.gitignore|\.gitattributes)'; check "no junk files (.git*, .DS_Store, Thumbs.db)" $?
grep -q "^## $version " CHANGELOG.md; check "CHANGELOG.md has an entry for $version" $?
grep -Eq "Copyright \(C\) [0-9]{4}" addons/next_edit/LICENSE; check "license has a year and copyright holder" $?

[ "$fail" -eq 0 ] || { echo "Release checks failed." >&2; exit 1; }
echo
echo "Built $zip ($(du -h "$zip" | cut -f1)), commit $(git rev-parse HEAD)"
