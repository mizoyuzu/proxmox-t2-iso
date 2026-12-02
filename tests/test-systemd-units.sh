#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ready="$ROOT/scripts/pve-management-ready.service"
grep -Fxq 'Type=simple' "$ready" ||
  fail 'pve-management-ready.service must use Type=simple'
grep -Fxq 'Restart=on-failure' "$ready" ||
  fail 'pve-management-ready.service must retry failed readiness checks'
grep -Fxq 'RestartSec=30s' "$ready" ||
  fail 'pve-management-ready.service must retry after 30 seconds'
grep -Eq '^After=.*first-boot-proxmox\.service' "$ready" ||
  fail 'pve-management-ready.service must start after first-boot-proxmox.service'
grep -Fxq 'ConditionPathExists=/var/lib/first-boot-proxmox.done' "$ready" ||
  fail 'pve-management-ready.service must require the first-boot completion marker'
grep -Fxq 'ConditionPathExists=/var/lib/first-boot-proxmox.status' "$ready" ||
  fail 'pve-management-ready.service must require the first-boot status file'

# systemd rejects Restart=always and Restart=on-success on Type=oneshot;
# Restart=on-failure is permitted (systemd v257+), so allow it.
for unit in "$ready" "$ROOT/scripts/first-boot-proxmox.service"; do
  unit_type=$(sed -n 's/^Type=//p' "$unit" | head -n 1)
  unit_restart=$(sed -n 's/^Restart=//p' "$unit" | head -n 1)
  if [[ $unit_type == oneshot && $unit_restart =~ ^(always|on-success)$ ]]; then
    fail "$(basename -- "$unit"): Type=oneshot does not allow Restart=$unit_restart"
  fi
done

if command -v systemd-analyze >/dev/null 2>&1; then
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  for unit in first-boot-proxmox.service pve-management-ready.service; do
    sed 's#^ExecStart=.*#ExecStart=/bin/true#' "$ROOT/scripts/$unit" > "$work/$unit"
  done
  systemd-analyze verify --man=no "$work/first-boot-proxmox.service" "$work/pve-management-ready.service" ||
    fail 'systemd-analyze rejected a management unit'
fi

printf 'PASS: management units keep a loadable Type/Restart combination and readiness ordering.\n'
