#!/usr/bin/env bash
# Select the single installable PVE T2 kernel image package.
set -euo pipefail

if [[ $# -ne 1 || ! -d $1 ]]; then
  printf 'usage: %s KERNEL_DEB_DIR\n' "$0" >&2
  exit 2
fi

deb_dir=$(cd -- "$1" && pwd -P)
shopt -s nullglob
pve_candidates=()

for deb in "$deb_dir"/proxmox-kernel-*-pve-t2_*.deb; do
  [[ -f $deb ]] || continue
  package=$(dpkg-deb -f "$deb" Package)
  if [[ $package =~ ^proxmox-kernel-[0-9][A-Za-z0-9.+~:-]*-pve-t2$ ]] &&
     [[ ! $package =~ (headers|signed-template|meta) ]]; then
    pve_candidates+=("$deb")
  fi
done

candidates=("${pve_candidates[@]}")

if (( ${#candidates[@]} != 1 )); then
  printf 'ERROR: expected exactly one usable PVE T2 kernel image deb, found %d\n' \
    "${#candidates[@]}" >&2
  printf 'Candidates: %s\n' "${candidates[*]:-none}" >&2
  exit 1
fi

printf '%s\n' "${candidates[0]}"
