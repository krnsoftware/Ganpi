#!/bin/bash
# Build extras from the selected committed tree, never from local settings.
set -euo pipefail
export LC_ALL=C COPYFILE_DISABLE=1

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: $0 OUTPUT_DIR [COMMIT]" >&2
    exit 2
fi

repo=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)
commit=$(git -C "$repo" rev-parse --verify "${2:-HEAD}^{commit}")
mkdir -p "$1"
out=$(cd "$1" && pwd)
tmp=$(mktemp -d "$out/.ganpi-extras.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

source_dir="$tmp/source"
mkdir -p "$source_dir"
git -C "$repo" archive --format=tar "$commit" -- \
    Ganpi/Resources/default.ini Ganpi/Resources/usermenu.txt \
    Ganpi/Resources/Keymaps Ganpi/Resources/Keywords \
    Ganpi/Resources/completion Ganpi/Resources/Help \
    Ganpi/Libraries/libkindstring/vendor/libgrapheme/LICENSE-libgrapheme.txt \
    Ganpi.xcodeproj/project.pbxproj \
    ResourcesSrc/available_selectors.json \
    Scripts/generate_available_selectors.swift Extras/scripts \
    | /usr/bin/tar -xf - -C "$source_dir"

# Do not follow symlinks or package special files.
if [[ -n $(find "$source_dir" ! -type d ! -type f -print) ]]; then
    echo "Unexpected non-regular file in committed extras source" >&2
    exit 1
fi

pbx="$source_dir/Ganpi.xcodeproj/project.pbxproj"
setting() {
    awk -v key="$1" '$1 == key && $2 == "=" {
        value = $3
        gsub(/[;"]/, "", value)
        print value
    }' "$pbx" | sort -u
}
version=$(setting MARKETING_VERSION)
build=$(setting CURRENT_PROJECT_VERSION)
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build" =~ ^[0-9]+$ ]]; then
    echo "Missing or inconsistent project version/build in $commit" >&2
    exit 1
fi

name="extras-v$version-b$build.zip"
if [[ -e "$out/$name" || -L "$out/$name" ]]; then
    echo "Output already exists: $out/$name" >&2
    exit 1
fi

stage="$tmp/stage"
extras="$stage/extras"
resources="$source_dir/Ganpi/Resources"
mkdir -p "$extras"
cp "$resources/default.ini" "$resources/usermenu.txt" "$extras/"
for dir in Keymaps Keywords completion Help; do
    cp -R "$resources/$dir" "$extras/$dir"
done
cp "$source_dir/Ganpi/Libraries/libkindstring/vendor/libgrapheme/LICENSE-libgrapheme.txt" "$extras/Help/"
cp -R "$source_dir/Extras/scripts" "$extras/scripts"

# Generate the selector reference from the same release commit.
xcrun swift "$source_dir/Scripts/generate_available_selectors.swift" \
    "$source_dir/ResourcesSrc/available_selectors.json" \
    "$extras/Help/available_selectors.html"

# Finder metadata and development files do not belong in the distribution.
find "$extras" -depth \( -name '.DS_Store' -o -name '._*' -o -name '__MACOSX' \) -exec rm -rf {} +
find "$extras" -type d -exec chmod 755 {} +
find "$extras" -type f -exec chmod 644 {} +
find "$extras/scripts" -type f -name '*.sh' -exec chmod 755 {} +

(
    cd "$stage"
    find extras -print | sort | /usr/bin/zip -X -q "$tmp/$name" -@
)
/usr/bin/zip -T "$tmp/$name" >/dev/null
# The staging directory is on the output filesystem; never replace an existing ZIP.
mv -n "$tmp/$name" "$out/$name"
if [[ -e "$tmp/$name" ]]; then
    echo "Output already exists: $out/$name" >&2
    exit 1
fi
printf '%s\n' "$out/$name"
