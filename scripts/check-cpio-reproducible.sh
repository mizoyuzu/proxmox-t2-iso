#!/usr/bin/env bash
# Exercise the cpio packer on independent copies of a small tree.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PACKER="$SCRIPT_DIR/pack-reproducible-cpio.sh"
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-946684800}
export SOURCE_DATE_EPOCH
for tree in "$WORK/one" "$WORK/two"; do
  mkdir -p "$tree/subdir"
  printf 'stable payload\n' > "$tree/subdir/payload.txt"
  printf '#!/bin/sh\nexit 0\n' > "$tree/run"
  chmod 0751 "$tree/run"
  ln -s subdir/payload.txt "$tree/payload-link"
done
find "$WORK/one" -depth -exec touch -h -d '@123456789' -- {} +
find "$WORK/two" -depth -exec touch -h -d '@987654321' -- {} +
[[ $(stat -c '%Y' "$WORK/one/run") != "$(stat -c '%Y' "$WORK/two/run")" ]]

"$PACKER" "$WORK/one" > "$WORK/one.cpio"
"$PACKER" "$WORK/two" > "$WORK/two.cpio"
sha_one=$(sha256sum "$WORK/one.cpio" | awk '{print $1}')
sha_two=$(sha256sum "$WORK/two.cpio" | awk '{print $1}')
printf 'SOURCE_DATE_EPOCH=%s\nfirst:  %s\nsecond: %s\n' "$SOURCE_DATE_EPOCH" "$sha_one" "$sha_two"
if [[ $sha_one != "$sha_two" ]]; then
  echo 'ERROR: independent cpio packings differ' >&2
  exit 1
fi

mkdir "$WORK/unpacked"
(cd "$WORK/unpacked" && cpio -idm --quiet < "$WORK/one.cpio")
[[ $(stat -c '%a' "$WORK/unpacked/run") == 751 ]]
[[ $(stat -c '%Y' "$WORK/unpacked/run") == "$SOURCE_DATE_EPOCH" ]]
[[ $(readlink "$WORK/unpacked/payload-link") == subdir/payload.txt ]]
cmp -- "$WORK/one/subdir/payload.txt" "$WORK/unpacked/subdir/payload.txt"
echo 'PASS: archive bytes match and executable mode/symlink/content are preserved.'
