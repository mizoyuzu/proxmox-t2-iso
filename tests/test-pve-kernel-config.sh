#!/usr/bin/env bash
# Offline tests for the PVE T2 image package/config/module verifier.
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
verifier="$repo_root/scripts/verify-pve-kernel.sh"
required_config="$repo_root/config-pve-t2-required.txt"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT

command -v dpkg-deb >/dev/null || {
  echo "dpkg-deb is required for the offline package verifier test" >&2
  exit 1
}

make_package() {
  local case_name="$1"
  local package_name="$2"
  local variant="$3"
  local module_layout="${4:-usr}"
  local root="$fixture/$case_name/root"
  local deb="$fixture/$case_name/proxmox-kernel-7.0.14-30-pve-t2_7.0.14-30_amd64.deb"
  local modules_root="$root/usr/lib/modules/7.0.14-30-pve-t2"
  if [[ "$module_layout" == legacy ]]; then
    modules_root="$root/lib/modules/7.0.14-30-pve-t2"
  fi
  mkdir -p "$root/DEBIAN" "$root/boot" "$modules_root/kernel/fixture"
  chmod 0755 "$root/DEBIAN"
  cat > "$root/DEBIAN/control" <<CONTROL
Package: $package_name
Version: 7.0.14-30
Architecture: amd64
Maintainer: Offline test <test@example.invalid>
Description: verifier fixture
CONTROL

  while IFS= read -r symbol || [[ -n "$symbol" ]]; do
    [[ -z "$symbol" || "$symbol" == \#* ]] && continue
    value=m
    [[ "$symbol" == CONFIG_STAGING ]] && value=y
    if [[ "$variant" == "missing-config" && "$symbol" == CONFIG_KVM ]]; then
      continue
    fi
    if [[ "$variant" == "wrong-t2-mode" && "$symbol" == CONFIG_T2BCE_CORE ]]; then
      value=y
    fi
    printf '%s=%s\n' "$symbol" "$value"
  done < "$required_config" > "$root/boot/config-7.0.14-30-pve-t2"

  local module
  for module in \
    t2bce_core.ko t2bce_vhci.ko t2bce_audio.ko t2bce_dma.ko t2bce_ave.ko \
    applesmc.ko apple-gmux.ko hid-appletb-kbd.ko hid-appletb-bl.ko appletbdrm.ko \
    zfs.ko spl.ko r8152.ko softdog.ko; do
    if [[ "$variant" == "missing-module" && "$module" == zfs.ko ]]; then
      continue
    fi
    if [[ "$variant" == "wrong-gmux-name" && "$module" == apple-gmux.ko ]]; then
      : > "$modules_root/kernel/fixture/apple_gmux.ko"
      continue
    fi
    : > "$modules_root/kernel/fixture/$module"
  done

  mkdir -p "$(dirname -- "$deb")"
  if ! dpkg-deb --root-owner-group --build "$root" "$deb" >/dev/null; then
    printf 'failed to build %s fixture image package with dpkg-deb\n' "$case_name" >&2
    return 1
  fi
  if [[ ! -f "$deb" ]]; then
    printf 'dpkg-deb reported success but did not create fixture package: %s\n' "$deb" >&2
    return 1
  fi
  built_deb=$deb
}

expect_failure() {
  local deb="$1"
  local expected="$2"
  local log="$fixture/failure.log"
  if "$verifier" "$deb" >"$log" 2>&1; then
    echo "expected verifier failure for $deb" >&2
    exit 1
  fi
  if ! grep -Fq -- "$expected" "$log"; then
    cat "$log" >&2
    echo "failure did not mention expected reason: $expected" >&2
    exit 1
  fi
}

make_package valid proxmox-kernel-7.0.14-30-pve-t2 valid
valid_deb=$built_deb
"$verifier" "$valid_deb"

make_package legacy proxmox-kernel-7.0.14-30-pve-t2 valid legacy
legacy_deb=$built_deb
"$verifier" "$legacy_deb"

make_package missing-config proxmox-kernel-7.0.14-30-pve-t2 missing-config
missing_config_deb=$built_deb
expect_failure "$missing_config_deb" "CONFIG_KVM is not enabled"

make_package wrong-t2-mode proxmox-kernel-7.0.14-30-pve-t2 wrong-t2-mode
wrong_t2_mode_deb=$built_deb
expect_failure "$wrong_t2_mode_deb" "CONFIG_T2BCE_CORE must be built as a module"

make_package missing-module proxmox-kernel-7.0.14-30-pve-t2 missing-module
missing_module_deb=$built_deb
expect_failure "$missing_module_deb" "required kernel module is missing: zfs.ko"

make_package wrong-gmux-name proxmox-kernel-7.0.14-30-pve-t2 wrong-gmux-name
wrong_gmux_deb=$built_deb
expect_failure "$wrong_gmux_deb" "required kernel module is missing: apple-gmux.ko"

make_package headers proxmox-headers-7.0.14-30-pve-t2 valid
headers_deb=$built_deb
expect_failure "$headers_deb" "unexpected Debian Package field"
headers_named_deb="${headers_deb/proxmox-kernel-/proxmox-headers-}"
mv -- "$headers_deb" "$headers_named_deb"
expect_failure "$headers_named_deb" "not a proxmox-kernel-*-pve-t2 image package"

make_package meta proxmox-kernel-7.0 valid
meta_deb=$built_deb
expect_failure "$meta_deb" "unexpected Debian Package field"

make_package signed-template proxmox-kernel-7.0.14-30-pve-t2-signed-template valid
signed_deb=$built_deb
# The filename intentionally looks like the image package: inspect package metadata too.
expect_failure "$signed_deb" "unexpected Debian Package field"

echo "PASS: offline PVE T2 verifier checks package type, config symbols, T2BCE module mode, and modules."
