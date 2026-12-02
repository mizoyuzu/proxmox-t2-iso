#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT

command -v cpio >/dev/null 2>&1 || {
  echo 'SKIP: test-inspect-iso.sh requires cpio to create real archive fixtures.'
  exit 0
}

MOCK_BIN="$WORK/mock-bin"
MINIMAL_BIN="$WORK/minimal-bin"
FIXTURE="$WORK/iso-tree"
MAIN_ROOT="$WORK/main-initrd"
PRESEED_ROOT="$WORK/preseed-initrd"
mkdir -p "$MOCK_BIN" "$MINIMAL_BIN" \
  "$FIXTURE/install.amd" "$FIXTURE/boot/grub" "$FIXTURE/t2/debs" \
  "$MAIN_ROOT/lib/modules/7.0.14-30-pve-t2/kernel/drivers/platform/apple/t2bce" \
  "$PRESEED_ROOT" "$WORK/archive-build"
printf 'synthetic ISO fixture\n' > "$WORK/test.iso"
printf 'fixture kernel\n' > "$FIXTURE/install.amd/vmlinuz"
printf 'package fixture\n' > "$FIXTURE/t2/debs/proxmox-kernel-7.0.14-30-pve-t2_7.0.14-30_amd64.deb"

cat > "$PRESEED_ROOT/preseed.cfg" <<'PRESEED'
d-i localechooser/languagelist select ja
d-i debian-installer/language string ja
d-i partman/early_command string true
d-i partman-auto/expert_recipe string pve-final :: 2048 2048 2048 ext4 .
PRESEED
cat > "$PRESEED_ROOT/preseed-manual.cfg" <<'PRESEED'
d-i localechooser/languagelist select ja
d-i debian-installer/language string ja
PRESEED

make_preseed_archives() {
  (cd "$PRESEED_ROOT" && printf '%s\n' preseed.cfg | cpio -o -H newc --quiet) \
    > "$FIXTURE/install.amd/preseed-auto.cpio"
  (cd "$PRESEED_ROOT" && printf '%s\n' preseed-manual.cfg | cpio -o -H newc --quiet) \
    > "$FIXTURE/install.amd/preseed-manual.cpio"
}

make_main_initrd() {
  local include_module=$1
  printf 'kernel/drivers/platform/apple/t2bce/t2bce_core.ko:\n' \
    > "$MAIN_ROOT/lib/modules/7.0.14-30-pve-t2/modules.dep"
  if [[ "$include_module" == 1 ]]; then
    printf 'fixture module\n' \
      > "$MAIN_ROOT/lib/modules/7.0.14-30-pve-t2/kernel/drivers/platform/apple/t2bce/t2bce_core.ko"
  else
    rm -f -- "$MAIN_ROOT/lib/modules/7.0.14-30-pve-t2/kernel/drivers/platform/apple/t2bce/t2bce_core.ko"
  fi
  (cd "$MAIN_ROOT" && find . -print0 | cpio --null -o -H newc --quiet) > "$WORK/archive-build/main.cpio"
  gzip -c "$WORK/archive-build/main.cpio" > "$FIXTURE/install.amd/initrd.gz"
  cat "$FIXTURE/install.amd/preseed-auto.cpio" "$FIXTURE/install.amd/initrd.gz" \
    > "$FIXTURE/install.amd/initrd-t2auto"
  cat "$FIXTURE/install.amd/preseed-manual.cpio" "$FIXTURE/install.amd/initrd.gz" \
    > "$FIXTURE/install.amd/initrd-t2manual"
}

make_preseed_archives
make_main_initrd 1

cat > "$FIXTURE/boot/grub/grub.cfg" <<'GRUB'
set default="Install"
menuentry --hotkey=i 'Install' {
  linux /install.amd/vmlinuz --- quiet
  initrd /install.amd/initrd.gz
}
menuentry --hotkey=t 'Automated install (T2)' {
  linux /install.amd/vmlinuz auto=true preseed/file=/preseed.cfg --- quiet
  initrd /install.amd/initrd-t2auto
}
menuentry --hotkey=m 'Manual install (T2)' {
  linux /install.amd/vmlinuz auto=true preseed/file=/preseed-manual.cfg --- quiet
  initrd /install.amd/initrd-t2manual
}
GRUB

cat > "$MOCK_BIN/xorriso" <<'XORRISO'
#!/usr/bin/env bash
set -Eeuo pipefail
dest=${@: -1}
mkdir -p "$dest"
cp -a "$FIXTURE_ISO_TREE/." "$dest/"
XORRISO
cat > "$MOCK_BIN/strings" <<'STRINGS'
#!/usr/bin/env bash
printf '%s\n' 'Linux version 7.0.14-30-pve-t2 (fixture)'
STRINGS
chmod 0755 "$MOCK_BIN/xorriso" "$MOCK_BIN/strings"
ln -s "$(command -v bash)" "$MINIMAL_BIN/bash"
ln -s "$(command -v dirname)" "$MINIMAL_BIN/dirname"
ln -s "$(command -v stat)" "$MINIMAL_BIN/stat"

run_inspector() {
  PATH="$MOCK_BIN:$PATH" FIXTURE_ISO_TREE="$FIXTURE" "$ROOT/tests/inspect-iso.sh" "$@"
}

if ! run_inspector --require-tools --max-initrd-mib 1 --max-iso-mib 1 \
  "$WORK/test.iso" > "$WORK/pass.log" 2>&1; then
  cat "$WORK/pass.log" >&2
  echo 'FAIL: synthetic ISO should pass inspection' >&2
  exit 1
fi
grep -q 'PASS: GRUB has one stock Install, one auto and one manual entry' "$WORK/pass.log"
grep -q 'PASS: listed .* members from /install.amd/initrd.gz' "$WORK/pass.log"
grep -q 'PASS: listed .* members from /install.amd/preseed-auto.cpio' "$WORK/pass.log"
grep -q 'PASS: listed .* members from /install.amd/preseed-manual.cpio' "$WORK/pass.log"
grep -q 'PASS: verified /install.amd/initrd-t2auto as the auto preseed cpio followed by the main initrd.' "$WORK/pass.log"
grep -q 'PASS: verified /install.amd/initrd-t2manual as the manual preseed cpio followed by the main initrd.' "$WORK/pass.log"
grep -q 'PASS: per-mode preseed cpios contain only their Japanese preseed; auto partman settings stay out of manual mode.' "$WORK/pass.log"

cp -- "$FIXTURE/boot/grub/grub.cfg" "$WORK/good-grub.cfg"
sed -i "/menuentry --hotkey=m 'Manual install (T2)'/,/^}/d" "$FIXTURE/boot/grub/grub.cfg"
if run_inspector "$WORK/test.iso" > "$WORK/fail-grub.log" 2>&1; then
  cat "$WORK/fail-grub.log" >&2
  echo 'FAIL: inspector accepted an ISO fixture without its manual GRUB entry' >&2
  exit 1
fi
grep -q 'expected one top-level T2 manual entry, found 0' "$WORK/fail-grub.log"
cp -- "$WORK/good-grub.cfg" "$FIXTURE/boot/grub/grub.cfg"

sed -i "/menuentry --hotkey=m 'Manual install (T2)'/,/^}/s#initrd-t2manual#initrd-t2auto#" "$FIXTURE/boot/grub/grub.cfg"
if run_inspector "$WORK/test.iso" > "$WORK/fail-shared-initrd.log" 2>&1; then
  cat "$WORK/fail-shared-initrd.log" >&2
  echo 'FAIL: inspector accepted a manual entry sharing the automatic initrd' >&2
  exit 1
fi
grep -q 'manual entry must use exactly /install.amd/initrd-t2manual' "$WORK/fail-shared-initrd.log"
cp -- "$WORK/good-grub.cfg" "$FIXTURE/boot/grub/grub.cfg"

make_main_initrd 0
if run_inspector --require-tools "$WORK/test.iso" > "$WORK/fail-member.log" 2>&1; then
  cat "$WORK/fail-member.log" >&2
  echo 'FAIL: inspector accepted an initrd missing t2bce_core.ko' >&2
  exit 1
fi
grep -q '/install.amd/initrd.gz does not contain t2bce_core.ko' "$WORK/fail-member.log"
make_main_initrd 1

printf 'fixture automatic preseed\n' > "$MAIN_ROOT/preseed.cfg"
make_main_initrd 1
if run_inspector "$WORK/test.iso" > "$WORK/fail-main-preseed.log" 2>&1; then
  cat "$WORK/fail-main-preseed.log" >&2
  echo 'FAIL: inspector accepted a main initrd with an auto-loadable preseed.cfg' >&2
  exit 1
fi
grep -q 'contains a root-level preseed.cfg' "$WORK/fail-main-preseed.log"
rm -f -- "$MAIN_ROOT/preseed.cfg"
make_main_initrd 1

(cd "$PRESEED_ROOT" && printf '%s\n' preseed.cfg preseed-manual.cfg | cpio -o -H newc --quiet) \
  > "$FIXTURE/install.amd/preseed-auto.cpio"
cat "$FIXTURE/install.amd/preseed-auto.cpio" "$FIXTURE/install.amd/initrd.gz" \
  > "$FIXTURE/install.amd/initrd-t2auto"
if run_inspector "$WORK/test.iso" > "$WORK/fail-mixed-cpio.log" 2>&1; then
  cat "$WORK/fail-mixed-cpio.log" >&2
  echo 'FAIL: inspector accepted an automatic cpio containing the manual preseed' >&2
  exit 1
fi
grep -q 'must contain only preseed.cfg' "$WORK/fail-mixed-cpio.log"
make_preseed_archives
make_main_initrd 1

skip_output=$(PATH="$MINIMAL_BIN" "$ROOT/tests/inspect-iso.sh" "$WORK/test.iso" 2>&1)
grep -q '^SKIP: ISO inspection needs: xorriso cpio' <<< "$skip_output"
if PATH="$MINIMAL_BIN" "$ROOT/tests/inspect-iso.sh" --require-tools "$WORK/test.iso" > "$WORK/strict.log" 2>&1; then
  echo 'FAIL: --require-tools accepted a missing xorriso/cpio environment' >&2
  exit 1
fi
grep -q 'xorriso cpio (--require-tools is set)' "$WORK/strict.log"

echo 'PASS: ISO inspector checks separate per-mode cpio archives and preseed content, rejects missing members/mixed preseed/GRUB modes, and supports optional/strict tool requirements.'
