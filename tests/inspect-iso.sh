#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
Usage: tests/inspect-iso.sh [--require-tools] [--max-initrd-mib N] [--max-iso-mib N] ISO

Checks the remastered ISO's GRUB entries, installer kernel, initrd contents,
per-mode preseed archives, kernel image deb, and size limits. Missing
xorriso/cpio is a visible SKIP by default; --require-tools makes that
condition an error for CI.

Defaults: --max-initrd-mib 200 --max-iso-mib 4096
USAGE
}

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

require_positive_integer() {
  local name=$1 value=$2
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || fail "$name must be a positive integer (got '$value')"
}

require_tools=${ISO_INSPECT_REQUIRE_TOOLS:-0}
max_initrd_mib=200
max_iso_mib=4096

while (($#)); do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --require-tools)
      require_tools=1
      shift
      ;;
    --max-initrd-mib)
      (($# >= 2)) || fail '--max-initrd-mib requires a value'
      max_initrd_mib=$2
      shift 2
      ;;
    --max-iso-mib)
      (($# >= 2)) || fail '--max-iso-mib requires a value'
      max_iso_mib=$2
      shift 2
      ;;
    --)
      shift
      break
      ;;
    -* )
      fail "unknown option: $1"
      ;;
    *)
      break
      ;;
  esac
done

[[ $# -eq 1 ]] || { usage >&2; exit 2; }
iso=$1
[[ -f "$iso" && -r "$iso" ]] || fail "ISO is not a readable regular file: $iso"
require_positive_integer --max-initrd-mib "$max_initrd_mib"
require_positive_integer --max-iso-mib "$max_iso_mib"

iso_bytes=$(stat -c '%s' -- "$iso")
iso_limit=$((max_iso_mib * 1024 * 1024))
((iso_bytes <= iso_limit)) || fail "ISO is $((iso_bytes / 1024 / 1024)) MiB; limit is ${max_iso_mib} MiB"
printf 'PASS: ISO size %d MiB (limit %d MiB)\n' "$((iso_bytes / 1024 / 1024))" "$max_iso_mib"

missing_tools=()
for tool in xorriso cpio; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
if ((${#missing_tools[@]})); then
  message="ISO inspection needs: ${missing_tools[*]}"
  if [[ "$require_tools" == 1 ]]; then
    fail "$message (--require-tools is set)"
  fi
  printf 'SKIP: %s; install them or rerun with --require-tools in CI.\n' "$message"
  exit 0
fi
command -v strings >/dev/null 2>&1 || fail 'required command not found: strings (binutils)'
command -v python3 >/dev/null 2>&1 || fail 'required command not found: python3'
command -v gzip >/dev/null 2>&1 || fail 'required command not found: gzip'

work=$(mktemp -d "${TMPDIR:-/tmp}/inspect-pve-t2-iso.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
tree="$work/tree"
mkdir -p "$tree"
if ! xorriso -osirrox on -indev "$iso" -extract / "$tree" >"$work/xorriso.log" 2>&1; then
  cat "$work/xorriso.log" >&2
  fail 'xorriso could not extract the ISO filesystem'
fi
# xorriso restores the ISO's read-only modes; make the tree removable again.
chmod -R u+w "$tree"

vmlinuz="$tree/install.amd/vmlinuz"
[[ -f "$vmlinuz" ]] || fail 'ISO is missing /install.amd/vmlinuz'
mapfile -t t2_releases < <(
  strings -a "$vmlinuz" |
    grep -Eo '[0-9]+(\.[0-9]+)+-[[:alnum:].+~_-]*-pve-t2' |
    sort -u || true
)
((${#t2_releases[@]} > 0)) || fail '/install.amd/vmlinuz does not contain a *-pve-t2 kernel release string'
printf 'PASS: installer kernel release: %s\n' "${t2_releases[*]}"

grub_cfg="$tree/boot/grub/grub.cfg"
[[ -f "$grub_cfg" ]] || fail 'ISO is missing /boot/grub/grub.cfg'
if ! grub_report=$(python3 - "$grub_cfg" "$tree" <<'PY'
import os
import re
import shlex
import sys
from pathlib import Path

cfg = Path(sys.argv[1])
iso_root = Path(sys.argv[2]).resolve()
text = cfg.read_text(encoding="utf-8")
lines = text.splitlines()


def brace_delta(line):
    delta = 0
    quote = None
    escaped = False
    for char in line:
        if escaped:
            escaped = False
        elif char == "\\":
            escaped = True
        elif quote:
            if char == quote:
                quote = None
        elif char in "'\"":
            quote = char
        elif char == "#":
            break
        elif char == "{":
            delta += 1
        elif char == "}":
            delta -= 1
    return delta


entries = []
depth = 0
index = 0
while index < len(lines):
    if depth == 0 and re.match(r"\s*menuentry\b", lines[index]):
        block = []
        local_depth = 0
        saw_open = False
        while index < len(lines):
            line = lines[index]
            block.append(line)
            local_depth += brace_delta(line)
            saw_open = saw_open or "{" in line
            index += 1
            if saw_open and local_depth == 0:
                break
        if not saw_open or local_depth != 0:
            raise SystemExit("unterminated top-level GRUB menuentry")
        entries.append("\n".join(block))
        continue
    depth += brace_delta(lines[index])
    if depth < 0:
        raise SystemExit("unbalanced GRUB braces")
    index += 1


def header(block):
    return block.splitlines()[0]


def preseed_paths(block):
    return re.findall(r"preseed/file=([^\s]+)", block)


def initrd_paths(block):
    paths = []
    for line in block.splitlines():
        match = re.match(r"\s*initrd\s+(.+?)\s*$", line)
        if not match:
            continue
        try:
            words = shlex.split(match.group(1))
        except ValueError as exc:
            raise SystemExit(f"invalid GRUB initrd line: {exc}")
        paths.extend(words)
    return paths


def kernel_paths(block):
    return re.findall(r"(?m)^\s*(?:linux|linuxefi)\s+(\S+)", block)


stock = [b for b in entries if re.search(r"['\"]Install['\"]", header(b))]
auto = [
    b for b in entries
    if "--hotkey=t" in header(b)
    or re.search(r"automated?", header(b), re.IGNORECASE)
    or "preseed/file=/preseed.cfg" in b
]
manual = [
    b for b in entries
    if "--hotkey=m" in header(b)
    or re.search(r"manual", header(b), re.IGNORECASE)
    or "preseed/file=/preseed-manual.cfg" in b
]
if len(stock) != 1:
    raise SystemExit(f"expected one top-level stock Install entry, found {len(stock)}")
if len(auto) != 1:
    raise SystemExit(f"expected one top-level T2 automatic entry, found {len(auto)}")
if len(manual) != 1:
    raise SystemExit(f"expected one top-level T2 manual entry, found {len(manual)}")

if preseed_paths(stock[0]):
    raise SystemExit("stock Install entry must not pass a preseed file")
if preseed_paths(auto[0]) != ["/preseed.cfg"]:
    raise SystemExit("automatic entry must pass exactly preseed/file=/preseed.cfg")
if preseed_paths(manual[0]) != ["/preseed-manual.cfg"]:
    raise SystemExit("manual entry must pass exactly preseed/file=/preseed-manual.cfg")

for label, entry in (("stock", stock[0]), ("auto", auto[0]), ("manual", manual[0])):
    if "/install.amd/vmlinuz" not in kernel_paths(entry):
        raise SystemExit(f"{label} entry must use /install.amd/vmlinuz")
    paths = initrd_paths(entry)
    if not paths:
        raise SystemExit(f"{label} entry has no initrd command")
    for path in paths:
        if not path.startswith("/") or "$" in path:
            raise SystemExit(f"{label} entry has a non-literal ISO initrd path: {path}")
        candidate = (iso_root / path.lstrip("/")).resolve()
        if os.path.commonpath((str(iso_root), str(candidate))) != str(iso_root) or not candidate.is_file():
            raise SystemExit(f"{label} entry references missing or unsafe initrd path: {path}")

auto_initrds = initrd_paths(auto[0])
manual_initrds = initrd_paths(manual[0])
if auto_initrds != ["/install.amd/initrd-t2auto"]:
    raise SystemExit("automatic entry must use exactly /install.amd/initrd-t2auto")
if manual_initrds != ["/install.amd/initrd-t2manual"]:
    raise SystemExit("manual entry must use exactly /install.amd/initrd-t2manual")
if "/preseed.cfg" in manual[0]:
    raise SystemExit("manual entry must not reference the automatic preseed path")

print("PASS: GRUB has one stock Install, one auto and one manual entry; preseed routing is isolated.")
print("AUTO_INITRD=" + ",".join(auto_initrds))
PY
); then
  fail 'GRUB menu validation failed'
fi
printf '%s\n' "$grub_report"

mapfile -d '' -t initrd_files < <(
  find "$tree/install.amd" -maxdepth 1 -type f \
    \( -name 'initrd*' -o -name '*preseed*.cpio' \) -print0 | sort -z
)
((${#initrd_files[@]} > 0)) || fail 'ISO has no installer initrd/preseed cpio files under /install.amd'

initrd_limit=$((max_initrd_mib * 1024 * 1024))
for initrd in "${initrd_files[@]}"; do
  case "$(basename -- "$initrd")" in
    initrd*)
      size=$(stat -c '%s' -- "$initrd")
      ((size <= initrd_limit)) || fail "${initrd#"$tree"} is $((size / 1024 / 1024)) MiB; limit is ${max_initrd_mib} MiB"
      printf 'PASS: %s size %d MiB (limit %d MiB)\n' "${initrd#"$tree"}" "$((size / 1024 / 1024))" "$max_initrd_mib"
      ;;
  esac
done

main_initrd="$tree/install.amd/initrd.gz"
auto_preseed_archive="$tree/install.amd/preseed-auto.cpio"
manual_preseed_archive="$tree/install.amd/preseed-manual.cpio"
auto_combined_initrd="$tree/install.amd/initrd-t2auto"
manual_combined_initrd="$tree/install.amd/initrd-t2manual"
[[ -f "$main_initrd" ]] || fail 'ISO is missing /install.amd/initrd.gz'
[[ -f "$auto_preseed_archive" ]] || fail 'ISO is missing /install.amd/preseed-auto.cpio'
[[ -f "$manual_preseed_archive" ]] || fail 'ISO is missing /install.amd/preseed-manual.cpio'
[[ -f "$auto_combined_initrd" ]] || fail 'ISO is missing /install.amd/initrd-t2auto'
[[ -f "$manual_combined_initrd" ]] || fail 'ISO is missing /install.amd/initrd-t2manual'

main_members="$work/required-members-initrd.gz.txt"
auto_members="$work/required-members-preseed-auto.cpio.txt"
manual_members="$work/required-members-preseed-manual.cpio.txt"
archive_count=0
for archive in "${initrd_files[@]}"; do
  archive_name=$(basename -- "$archive")
  case "$archive_name" in
    *.cpio)
      member_list="$work/members-${archive_name}.txt"
      if ! cpio -it --quiet < "$archive" > "$member_list" 2>"$work/cpio.log"; then
        cat "$work/cpio.log" >&2
        fail "cpio could not list ${archive#"$tree"}"
      fi
      if [[ "$archive" == "$auto_preseed_archive" ]]; then
        cp -- "$member_list" "$auto_members"
      elif [[ "$archive" == "$manual_preseed_archive" ]]; then
        cp -- "$member_list" "$manual_members"
      fi
      printf 'PASS: listed %s members from %s\n' "$(wc -l < "$member_list")" "${archive#"$tree"}"
      archive_count=$((archive_count + 1))
      ;;
    *.gz)
      member_list="$work/members-${archive_name}.txt"
      if ! gzip -t -- "$archive"; then
        fail "gzip validation failed for ${archive#"$tree"}"
      fi
      if ! gzip -dc -- "$archive" | cpio -it --quiet > "$member_list" 2>"$work/cpio.log"; then
        cat "$work/cpio.log" >&2
        fail "could not list compressed cpio archive ${archive#"$tree"}"
      fi
      if [[ "$archive" == "$main_initrd" ]]; then
        cp -- "$member_list" "$main_members"
      fi
      printf 'PASS: listed %s members from %s\n' "$(wc -l < "$member_list")" "${archive#"$tree"}"
      archive_count=$((archive_count + 1))
      ;;
    initrd-t2auto|initrd-t2manual)
      # Each file is its mode's preseed cpio followed byte-for-byte by initrd.gz.
      # Validate both components independently instead of merging their names.
      if [[ "$archive_name" == initrd-t2auto ]]; then
        mode=auto
      else
        mode=manual
      fi
      preseed_archive="$tree/install.amd/preseed-$mode.cpio"
      preseed_size=$(stat -c '%s' -- "$preseed_archive")
      combined_size=$(stat -c '%s' -- "$archive")
      ((combined_size > preseed_size)) || fail "/install.amd/$archive_name is truncated before its gzip initrd"
      if ! cmp -n "$preseed_size" -- "$preseed_archive" "$archive" ||
        ! tail -c "+$((preseed_size + 1))" -- "$archive" | cmp -s -- "$main_initrd" -; then
        fail "/install.amd/$archive_name is not preseed-$mode.cpio followed by initrd.gz"
      fi
      printf 'PASS: verified /install.amd/%s as the %s preseed cpio followed by the main initrd.\n' "$archive_name" "$mode"
      archive_count=$((archive_count + 1))
      ;;
    initrd*)
      member_list="$work/members-${archive_name}.txt"
      if ! cpio -it --quiet < "$archive" > "$member_list" 2>"$work/cpio.log"; then
        cat "$work/cpio.log" >&2
        fail "cpio could not list raw archive ${archive#"$tree"}"
      fi
      printf 'PASS: listed %s members from %s\n' "$(wc -l < "$member_list")" "${archive#"$tree"}"
      archive_count=$((archive_count + 1))
      ;;
    *)
      # Ignore non-initrd cpio support files such as checksum metadata.
      ;;
  esac
done
((archive_count > 0)) || fail 'no raw newc or gzip-compressed cpio initrd could be listed'

for member in "$auto_members" "$manual_members" "$main_members"; do
  [[ -f "$member" ]] || fail "ISO archive could not be listed: ${member#"$work/"}"
done

normalized_members() {
  sed 's#^\./##' "$1" | sed '/^$/d' | LC_ALL=C sort
}
normalized_auto_members=$(normalized_members "$auto_members")
normalized_manual_members=$(normalized_members "$manual_members")
[[ "$normalized_auto_members" == "preseed.cfg" ]] ||
  fail "/install.amd/preseed-auto.cpio must contain only preseed.cfg, found: ${normalized_auto_members:-none}"
[[ "$normalized_manual_members" == "preseed-manual.cfg" ]] ||
  fail "/install.amd/preseed-manual.cpio must contain only preseed-manual.cfg, found: ${normalized_manual_members:-none}"

member_exists() {
  local member_list=$1 expression=$2
  grep -Eq -- "$expression" "$member_list"
}
member_exists "$main_members" '(^|/)t2bce_core\.ko(\.[^/]+)?$' ||
  fail '/install.amd/initrd.gz does not contain t2bce_core.ko'
member_exists "$main_members" '(^|/)modules\.dep$' ||
  fail '/install.amd/initrd.gz does not contain modules.dep'
if grep -Eq '^(\./)?preseed(-manual)?\.cfg$' "$main_members"; then
  fail '/install.amd/initrd.gz contains a root-level preseed.cfg that Debian would auto-load'
fi

extract_preseed() {
  local archive=$1 member=$2 output=$3
  if ! cpio -i --to-stdout --quiet "$member" < "$archive" > "$output" 2>"$work/cpio.log"; then
    cat "$work/cpio.log" >&2
    fail "could not extract $member from ${archive#"$tree"}"
  fi
  [[ -s "$output" ]] || fail "preseed member $member is empty"
  grep -Fq 'd-i localechooser/languagelist select ja' "$output" ||
    fail "preseed member $member does not select Japanese in localechooser"
  grep -Fq 'd-i debian-installer/language string ja' "$output" ||
    fail "preseed member $member does not select Japanese in debian-installer"
  if grep -Eq '^d-i passwd/(root-password|root-password-again|user-password|user-password-again)[[:space:]]' "$output"; then
    fail "preseed member $member must not embed account passwords"
  fi
}

extract_preseed "$auto_preseed_archive" preseed.cfg "$work/preseed.cfg"
extract_preseed "$manual_preseed_archive" preseed-manual.cfg "$work/preseed-manual.cfg"
grep -Fq '2048 2048 2048 ext4' "$work/preseed.cfg" &&
  grep -q '^d-i partman/early_command string' "$work/preseed.cfg" ||
  fail '/install.amd/preseed-auto.cpio does not contain the fixed /boot recipe and partman guard install'
if grep -Eq '^d-i partman-auto/|^d-i partman/choose_partition select finish|^d-i partman/early_command' "$work/preseed-manual.cfg"; then
  fail '/install.amd/preseed-manual.cpio must not contain automatic partman settings'
fi
printf 'PASS: per-mode preseed cpios contain only their Japanese preseed; auto partman settings stay out of manual mode.\n'
printf 'PASS: initrd.gz contains t2bce_core.ko and modules.dep and no root-level preseed.\n'

deb_dir="$tree/t2/debs"
[[ -d "$deb_dir" ]] || fail 'ISO is missing /t2/debs/'
mapfile -t image_debs < <(
  find "$deb_dir" -maxdepth 1 -type f \
    \( -name 'proxmox-kernel-*-pve-t2_*_amd64.deb' -o -name 'linux-image-*-pve-t2_*_amd64.deb' \) \
    -print | sort
)
((${#image_debs[@]} > 0)) || fail '/t2/debs/ has no *-pve-t2 amd64 kernel image deb'
printf 'PASS: T2 kernel image deb: %s\n' "${image_debs[*]#"$tree"/}"

printf 'PASS: ISO inspection complete: %s\n' "$iso"
