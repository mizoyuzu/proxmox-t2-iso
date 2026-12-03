#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

SOURCE="$WORK/firmware-source"
PAYLOAD="$WORK/iso-tree/t2/firmware"
INITRD="$WORK/initrd/lib/firmware"
mkdir -p "$SOURCE/brcm/nested" "$SOURCE/rtl_nic"
printf 'dummy Broadcom firmware\n' > "$SOURCE/brcm/nested/test.fw"
printf 'dummy RTL8156B firmware\n' > "$SOURCE/rtl_nic/rtl8156b-2.fw"

bash "$ROOT/scripts/stage-firmware.sh" "$SOURCE" "$PAYLOAD" "$INITRD"

for destination in "$PAYLOAD" "$INITRD"; do
  cmp "$SOURCE/brcm/nested/test.fw" "$destination/brcm/nested/test.fw"
  cmp "$SOURCE/rtl_nic/rtl8156b-2.fw" "$destination/rtl_nic/rtl8156b-2.fw"
  test ! -e "$destination/rtl8156b-2.fw"
done

# Exercise the exact archive packer used by remaster when cpio is available.
# This confirms the path survives packing as initrd-root/lib/firmware/....
if command -v cpio >/dev/null 2>&1; then
  SOURCE_DATE_EPOCH=946684800 bash "$ROOT/scripts/pack-reproducible-cpio.sh" \
    "$WORK/initrd" > "$WORK/initrd.cpio"
  listing=$(cpio -it < "$WORK/initrd.cpio" 2>/dev/null | sed 's#^\./##')
  grep -Fxq 'lib/firmware/rtl_nic/rtl8156b-2.fw' <<< "$listing"
  grep -Fxq 'lib/firmware/brcm/nested/test.fw' <<< "$listing"
else
  echo 'NOTE: cpio unavailable; archive-path assertion skipped.'
fi

echo 'PASS: firmware staging preserves nested brcm/ and rtl_nic/ paths in the ISO payload and installer initrd.'
