#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
FIXTURE="$ROOT/tests/fixtures/partman-t2-guard"
GUARD="$ROOT/scripts/partman-t2-guard.sh"
WORK=$(mktemp -d /tmp/partman-t2-guard-test.XXXXXX)
trap 'rm -rf "$WORK"' EXIT HUP INT TERM

PARTMAN_ROOT="$WORK/partman"
DEVICES="$PARTMAN_ROOT/devices"
TARGET_DIR="$DEVICES/=dev=nvme0n1"
OTHER_DIR="$DEVICES/=dev=sda"
STATE_DIR="$WORK/state"
PARTMAN_CHOICES="$PARTMAN_ROOT/lib/partman/automatically_partition/20biggest_free/choices"
WRONG_CHOICES="$PARTMAN_ROOT/lib/partman/automatically_partition/biggest_free/choices"
mkdir -p "$PARTMAN_ROOT" "$TARGET_DIR" "$OTHER_DIR" "$STATE_DIR"
cp -R "$FIXTURE/." "$PARTMAN_ROOT/"
[ -x "$PARTMAN_CHOICES" ] || { echo "FAIL: fixture is missing executable Debian 20biggest_free/choices" >&2; exit 1; }
[ ! -e "$WRONG_CHOICES" ] || { echo "FAIL: fixture contains the invalid unnumbered biggest_free path" >&2; exit 1; }
printf '%s\n' /dev/nvme0n1 > "$TARGET_DIR/device"
printf '%s\n' gpt > "$TARGET_DIR/label"
printf '%s\n' /dev/sda > "$OTHER_DIR/device"
printf '%s\n' gpt > "$OTHER_DIR/label"

run_guard() {
  T2_PARTMAN_ROOT="$PARTMAN_ROOT" T2_PARTMAN_STATE_DIR="$STATE_DIR" \
    PARTMAN_DEVICE_DIR="$1" PARTMAN_FREE_ID=free PARTMAN_FREE_BYTES="$2" \
    "$GUARD" > "$WORK/output" 2>&1
}

# Exercise the fixture's reuse filtering and finite-size expansion semantics.
sh -c '
  . "$1"
  scheme="10 10 -1 ext4 method{ format }
5 5 5 ext4 \$reuse{ 1 } method{ format }"
  filter_reused
  [ "$scheme" = "10 10 -1 ext4 method{ format }" ] || exit 1
  case "$scheme_reused" in *"\$reuse{"*) ;; *) exit 2 ;; esac
  scheme="10 20 -1 ext4 method{ format }
10 10 10 linux-swap method{ swap }"
  free_size=100
  expand_scheme
  printf "%s\n" "$scheme" | grep -q "^90 100 -1 ext4 method{ format }$" || exit 3
  printf "%s\n" "$scheme" | grep -q "^10 0 10 linux-swap method{ swap }$" || exit 4
' sh "$FIXTURE/lib/partman/lib/recipes.sh" || {
  echo "FAIL: fixture recipe reuse/expansion behavior diverges from expected partman semantics" >&2
  exit 1
}

# Debian partman-auto 177 keeps this selector in the numbered menu directory
# automatically_partition/20biggest_free; preseeding uses the name minus the
# numeric prefix ("biggest_free"), but the executable lives at the numbered path.
mv "$PARTMAN_CHOICES" "$WORK/choices"
mkdir -p "${WRONG_CHOICES%/*}"
cp "$WORK/choices" "$WRONG_CHOICES"
if run_guard "$TARGET_DIR" 40000000000; then
  echo "FAIL: guard accepted a selector available only at the wrong unnumbered biggest_free path" >&2
  exit 1
else
  status=$?
fi
[ "$status" -eq 255 ] || { cat "$WORK/output" >&2; echo "FAIL: missing-selector exit was $status, expected 255" >&2; exit 1; }
grep -q 'Debian biggest_free selector is missing' "$WORK/output"
rm -f "$WRONG_CHOICES"
rmdir "${WRONG_CHOICES%/*}"
mv "$WORK/choices" "$PARTMAN_CHOICES"

if run_guard "$OTHER_DIR" 40000000000; then
  echo "FAIL: guard accepted the global biggest_free candidate on /dev/sda" >&2
  exit 1
else
  status=$?
fi
[ "$status" -eq 255 ] || { cat "$WORK/output" >&2; echo "FAIL: wrong-disk guard exit was $status, expected 255" >&2; exit 1; }
grep -q 'selected /dev/sda instead of /dev/nvme0n1' "$WORK/output"
grep -q 'No disk has been partitioned' "$WORK/output"

# pve-final has 27,137 MB minimum, fixed 2 GiB /boot, and a 36 MiB PV reserve.
if run_guard "$TARGET_DIR" 27174748735; then
  echo "FAIL: guard accepted an area without the required final PV reserve" >&2
  exit 1
else
  status=$?
fi
[ "$status" -eq 255 ] || { cat "$WORK/output" >&2; echo "FAIL: size guard exit was $status, expected 255" >&2; exit 1; }
grep -q '0 MB finite growth and 36 MiB for the final pve PV' "$WORK/output" || { cat "$WORK/output" >&2; exit 1; }

if ! run_guard "$TARGET_DIR" 27174748736; then
  cat "$WORK/output" >&2
  echo "FAIL: guard rejected the exact recipe fit, expansion, and reserve fixture" >&2
  exit 1
fi

# The decoder must use the staged expert_recipe, not a hard-coded fixture scheme.
changed_recipe='pve-final :: 512 512 512 free $iflabel{ gpt } method{ efi } format{ } . 2048 2048 2048 ext4 method{ format } mountpoint{ /boot } . 4096 4096 4096 linux-swap method{ swap } format{ } . 20481 20481 32768 ext4 method{ format } mountpoint{ / } . 1 1 -1 free method{ lvm } vg_name{ pve } .'
if T2_PARTMAN_EXPERT_RECIPE="$changed_recipe" run_guard "$TARGET_DIR" 27174748736; then
  echo "FAIL: guard ignored the changed expert_recipe minimum size" >&2
  exit 1
else
  status=$?
fi
[ "$status" -eq 255 ] || { cat "$WORK/output" >&2; echo "FAIL: changed-recipe exit was $status, expected 255" >&2; exit 1; }
grep -q '27138 MB minimum' "$WORK/output"

echo "PASS: fixture matches Debian 20biggest_free layout; wrong path and unsafe recipes fail; safe target passes"
