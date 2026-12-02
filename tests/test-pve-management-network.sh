#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
BIN="$TEST_ROOT/bin"
mkdir -p "$BIN"

cat > "$BIN/ip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
route_dev=${PVE_TEST_ROUTE_DEV:-enp2s0}
route_ip=${PVE_TEST_ROUTE_IP:-192.0.2.25}
case "$*" in
  '-4 route get 1.1.1.1') printf '1.1.1.1 via 192.0.2.1 dev %s src %s uid 0\n' "$route_dev" "$route_ip" ;;
  '-4 route show default') printf 'default via 192.0.2.1 dev %s proto dhcp src %s metric 100\n' "$route_dev" "$route_ip" ;;
  '-o -4 addr show dev '*)
    [[ ${PVE_TEST_NO_VM_ADDR:-0} == 1 ]] && exit 0
    printf '2: %s inet %s/24 scope global dynamic %s\n' "${6:-$route_dev}" "$route_ip" "${6:-$route_dev}"
    ;;
  *) printf 'unexpected ip args: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
cat > "$BIN/ifquery" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
root=${PVE_NETWORK_TEST_ROOT:?}
printf '%s\n' "$*" >> "$root/ifquery.log"
if [[ ${PVE_TEST_IFQUERY_POST_FAIL:-0} == 1 && ${1:-} != -i ]]; then
  exit 1
fi
case "${1:-}" in
  -i)
    file=${2:?}; iface=${3:?}
    [[ $iface == vmbr0 ]] && grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' "$file"
    ;;
  vmbr0)
    grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' "$root/etc/network/interfaces"
    ;;
  --list)
    if grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' "$root/etc/network/interfaces"; then
      printf 'lo\nvmbr0\n'
    else
      printf 'lo\n'
    fi
    ;;
  *) printf 'unexpected ifquery args: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
chmod 0755 "$BIN/ip" "$BIN/ifquery"

new_root() {
  local name=$1 root
  root=$TEST_ROOT/$name
  mkdir -p "$root/etc/network/interfaces.d" "$root/sys/class/net/enp1s0/device" "$root/sys/class/net/enp2s0/device"
  printf 'auto lo\niface lo inet loopback\n\nallow-hotplug enp1s0 enp2s0\niface enp1s0 inet dhcp\n    metric 100\niface enp2s0 inet dhcp\n    metric 200\n\nsource /etc/network/interfaces.d/*\n\nauto eth9\niface eth9 inet manual\n' > "$root/etc/network/interfaces"
  printf '127.0.0.1 localhost\n127.0.1.1 pve-mbp\n192.0.2.10 pve-mbp.local pve-mbp\n' > "$root/etc/hosts"
  printf '02:00:00:00:00:01\n' > "$root/sys/class/net/enp1s0/address"
  printf '02:00:00:00:00:02\n' > "$root/sys/class/net/enp2s0/address"
}

run_configure() {
  local root=$1 dev=$2 ip=$3
  shift 3
  env PATH="$BIN:$PATH" PVE_NETWORK_TEST_ROOT="$root" PVE_TEST_ROUTE_DEV="$dev" PVE_TEST_ROUTE_IP="$ip" \
    PVE_IP_BIN="$BIN/ip" PVE_IFQUERY_BIN="$BIN/ifquery" "$@" "$ROOT/scripts/configure-pve-network.sh"
}

# Two NICs are present; select the one owning the usable default route.
new_root routed
output=$(run_configure "$TEST_ROOT/routed" enp2s0 192.0.2.25)
[[ $output == 'enp2s0 192.0.2.25' ]]
grep -Fxq 'iface enp2s0 inet manual' "$TEST_ROOT/routed/etc/network/interfaces"
if grep -Eq '^iface enp2s0 inet dhcp' "$TEST_ROOT/routed/etc/network/interfaces"; then
  printf 'FAIL: selected uplink still has a DHCP stanza outside vmbr0.\n' >&2
  exit 1
fi
grep -Fxq 'iface enp1s0 inet dhcp' "$TEST_ROOT/routed/etc/network/interfaces"
grep -Fxq 'iface eth9 inet manual' "$TEST_ROOT/routed/etc/network/interfaces"
grep -Fxq '    bridge-ports enp2s0' "$TEST_ROOT/routed/etc/network/interfaces"
grep -Fxq 'vmbr0' <(env PATH="$BIN:$PATH" PVE_NETWORK_TEST_ROOT="$TEST_ROOT/routed" "$BIN/ifquery" --list)
grep -Fq -- '-i ' "$TEST_ROOT/routed/ifquery.log"
test -f "$TEST_ROOT/routed/etc/network/interfaces.first-boot-proxmox.bak"

# Rerun after the bridge has its lease and refresh /etc/hosts to the new address.
mkdir -p "$TEST_ROOT/routed/sys/class/net/vmbr0/brif/enp2s0"
printf '02:00:00:00:00:02\n' > "$TEST_ROOT/routed/sys/class/net/vmbr0/address"
printf 'pve-mbp\n' > "$TEST_ROOT/routed/etc/hostname"
mkdir -p "$TEST_ROOT/routed/var/lib"
touch "$TEST_ROOT/routed/var/lib/first-boot-proxmox.done"
before=$(cat "$TEST_ROOT/routed/etc/network/interfaces")
output=$(run_configure "$TEST_ROOT/routed" vmbr0 192.0.2.99)
[[ $output == 'enp2s0 192.0.2.99' ]]
[[ $(cat "$TEST_ROOT/routed/etc/network/interfaces") == "$before" ]]
env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_TEST_ROUTE_IP=192.0.2.99 \
  PVE_IP_BIN="$BIN/ip" "$ROOT/scripts/sync-pve-mbp-hosts.sh" >/dev/null
grep -Fxq '192.0.2.99 pve-mbp.local pve-mbp' "$TEST_ROOT/routed/etc/hosts"
grep -Fxq '127.0.0.1 localhost' "$TEST_ROOT/routed/etc/hosts"
if grep -q '^192\.0\.2\.10 .*pve-mbp' "$TEST_ROOT/routed/etc/hosts"; then
  printf 'FAIL: stale management address remains in /etc/hosts.\n' >&2
  exit 1
fi
if grep -Eq '^[0-9]+(\.[0-9]+){3}$' "$TEST_ROOT/routed/etc/hosts"; then
  printf 'FAIL: an address-only line remains after removing the managed hostname.\n' >&2
  exit 1
fi
cp "$TEST_ROOT/routed/etc/hosts" "$TEST_ROOT/routed/hosts.before-timeout"
env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_TEST_NO_VM_ADDR=1 PVE_HOST_SYNC_WAIT_SECONDS=0 PVE_HOST_SYNC_POLL_SECONDS=1 \
  PVE_IP_BIN="$BIN/ip" "$ROOT/scripts/sync-pve-mbp-hosts.sh" >/dev/null 2>&1
cmp -s "$TEST_ROOT/routed/hosts.before-timeout" "$TEST_ROOT/routed/etc/hosts"
printf 'pve-renamed\n' > "$TEST_ROOT/routed/etc/hostname"
cp "$TEST_ROOT/routed/etc/hosts" "$TEST_ROOT/routed/hosts.before-rename"
env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_TEST_ROUTE_IP=198.51.100.15 \
  PVE_IP_BIN="$BIN/ip" "$ROOT/scripts/sync-pve-mbp-hosts.sh" 198.51.100.15 >/dev/null 2>&1
cmp -s "$TEST_ROOT/routed/hosts.before-rename" "$TEST_ROOT/routed/etc/hosts"
printf 'pve-mbp\n' > "$TEST_ROOT/routed/etc/hostname"

# Migrate the exact previous interfaces.d stanza and keep its live bridge MAC.
new_root legacy
mkdir -p "$TEST_ROOT/legacy/sys/class/net/vmbr0/brif/enp2s0"
printf '02:00:00:00:00:02\n' > "$TEST_ROOT/legacy/sys/class/net/vmbr0/address"
printf 'auto vmbr0\niface vmbr0 inet dhcp\n    bridge-ports enp2s0\n    bridge-stp off\n    bridge-fd 0\n' > "$TEST_ROOT/legacy/etc/network/interfaces.d/vmbr0"
run_configure "$TEST_ROOT/legacy" enp2s0 192.0.2.25 >/dev/null
grep -Fxq '    hwaddress ether 02:00:00:00:00:02' "$TEST_ROOT/legacy/etc/network/interfaces"
test ! -e "$TEST_ROOT/legacy/etc/network/interfaces.d/vmbr0"
test -f "$TEST_ROOT/legacy/etc/network/interfaces.d-vmbr0.first-boot-proxmox.bak"

# A legacy file that also defines other interfaces must not be migrated away,
# because the generated candidate would recreate only vmbr0.
new_root legacy-extra
printf 'auto vmbr0\niface vmbr0 inet dhcp\n    bridge-ports enp2s0\n    bridge-stp off\n    bridge-fd 0\n\nauto vmbr1\niface vmbr1 inet static\n    address 198.51.100.2/24\n' > "$TEST_ROOT/legacy-extra/etc/network/interfaces.d/vmbr0"
cp "$TEST_ROOT/legacy-extra/etc/network/interfaces" "$TEST_ROOT/legacy-extra/before"
if run_configure "$TEST_ROOT/legacy-extra" enp2s0 192.0.2.25 >/dev/null 2>&1; then
  printf 'FAIL: migrated a legacy bridge file with extra interface definitions.\n' >&2
  exit 1
fi
cmp -s "$TEST_ROOT/legacy-extra/before" "$TEST_ROOT/legacy-extra/etc/network/interfaces"
test -f "$TEST_ROOT/legacy-extra/etc/network/interfaces.d/vmbr0"
test ! -e "$TEST_ROOT/legacy-extra/etc/network/interfaces.d-vmbr0.first-boot-proxmox.bak"

# ifupdown2 recognizes stanza keywords regardless of indentation, so an
# indented extra interface must be rejected as well.
new_root legacy-indented
printf 'auto vmbr0\niface vmbr0 inet dhcp\n    bridge-ports enp2s0\n    bridge-stp off\n    bridge-fd 0\n    iface vmbr1 inet static\n        address 198.51.100.3/24\n' > "$TEST_ROOT/legacy-indented/etc/network/interfaces.d/vmbr0"
cp "$TEST_ROOT/legacy-indented/etc/network/interfaces" "$TEST_ROOT/legacy-indented/before"
if run_configure "$TEST_ROOT/legacy-indented" enp2s0 192.0.2.25 >/dev/null 2>&1; then
  printf 'FAIL: migrated a legacy bridge file with an indented extra interface.\n' >&2
  exit 1
fi
cmp -s "$TEST_ROOT/legacy-indented/before" "$TEST_ROOT/legacy-indented/etc/network/interfaces"
test -f "$TEST_ROOT/legacy-indented/etc/network/interfaces.d/vmbr0"
test ! -e "$TEST_ROOT/legacy-indented/etc/network/interfaces.d-vmbr0.first-boot-proxmox.bak"

# A failed replacement restores this attempt's input, not a stale historical
# backup that predates an operator edit.
new_root rollback
run_configure "$TEST_ROOT/rollback" enp2s0 192.0.2.25 >/dev/null
cp "$TEST_ROOT/rollback/etc/network/interfaces.first-boot-proxmox.bak" "$TEST_ROOT/rollback/historical.bak"
printf '\n# operator edit after the historical backup\n' >> "$TEST_ROOT/rollback/etc/network/interfaces"
cp "$TEST_ROOT/rollback/etc/network/interfaces" "$TEST_ROOT/rollback/expected"
if run_configure "$TEST_ROOT/rollback" enp2s0 192.0.2.25 PVE_TEST_IFQUERY_POST_FAIL=1 >/dev/null 2>&1; then
  printf 'FAIL: accepted a replacement whose vmbr0 could not be reread.\n' >&2
  exit 1
fi
cmp -s "$TEST_ROOT/rollback/expected" "$TEST_ROOT/rollback/etc/network/interfaces"
cmp -s "$TEST_ROOT/rollback/historical.bak" "$TEST_ROOT/rollback/etc/network/interfaces.first-boot-proxmox.bak"
if compgen -G "$TEST_ROOT/rollback/etc/network/interfaces.rollback.*" >/dev/null; then
  printf 'FAIL: the pre-replacement snapshot was not removed after rollback.\n' >&2
  exit 1
fi

# A configured custom bridge and the internal T2 NCM interface fail safely.
new_root custom
printf '\nauto vmbr0\niface vmbr0 inet static\n    address 192.0.2.77/24\n    bridge-ports enp1s0\n' >> "$TEST_ROOT/custom/etc/network/interfaces"
cp "$TEST_ROOT/custom/etc/network/interfaces" "$TEST_ROOT/custom/before"
if run_configure "$TEST_ROOT/custom" enp2s0 192.0.2.25 >/dev/null 2>&1; then
  printf 'FAIL: accepted a custom vmbr0 stanza.\n' >&2
  exit 1
fi
cmp -s "$TEST_ROOT/custom/before" "$TEST_ROOT/custom/etc/network/interfaces"

new_root internal
mkdir -p "$TEST_ROOT/internal/sys/class/net/enp3s0/device"
printf 'ac:de:48:00:11:22\n' > "$TEST_ROOT/internal/sys/class/net/enp3s0/address"
cp "$TEST_ROOT/internal/etc/network/interfaces" "$TEST_ROOT/internal/before"
if run_configure "$TEST_ROOT/internal" enp3s0 198.51.100.8 >/dev/null 2>&1; then
  printf 'FAIL: accepted a T2 internal NCM interface as the uplink.\n' >&2
  exit 1
fi
cmp -s "$TEST_ROOT/internal/before" "$TEST_ROOT/internal/etc/network/interfaces"

# Readiness is scoped to the current boot and checks vmbr0, name resolution,
# SSH, PVE services, local-lvm and HTTPS reachability after a reboot.
mkdir -p "$TEST_ROOT/routed/var/lib" "$TEST_ROOT/routed/proc/sys/kernel/random"
printf 'old-boot\n' > "$TEST_ROOT/routed/var/lib/first-boot-proxmox.staged-boot-id"
printf 'awaiting-reboot old-boot\n' > "$TEST_ROOT/routed/var/lib/first-boot-proxmox.status"
printf 'new-boot\n' > "$TEST_ROOT/routed/proc/sys/kernel/random/boot_id"
cat > "$BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'systemctl %s\n' "$*" >> "$PVE_MANAGEMENT_TEST_ROOT/readiness.calls"
[[ ${1:-} == is-active && ${2:-} == --quiet ]] || exit 2
[[ ${PVE_TEST_SYSTEMCTL_FAIL:-} != "${3:-}" ]]
EOF
cat > "$BIN/pvesm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'pvesm %s\n' "$*" >> "$PVE_MANAGEMENT_TEST_ROOT/readiness.calls"
[[ ${PVE_TEST_PVESM_FAIL:-0} != 1 ]] || exit 1
printf 'Name Type Status Total Used Available\nlocal-lvm lvmthin active 100 1 99\n'
EOF
cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'curl %s\n' "$*" >> "$PVE_MANAGEMENT_TEST_ROOT/readiness.calls"
[[ " $* " == *" https://127.0.0.1:8006/ "* && " $* " == *" --insecure "* ]] || exit 2
[[ ${PVE_TEST_CURL_FAIL:-0} != 1 ]]
EOF
cat > "$BIN/getent" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'getent %s\n' "$*" >> "$PVE_MANAGEMENT_TEST_ROOT/readiness.calls"
[[ ${PVE_TEST_GETENT_FAIL:-0} != 1 ]] || exit 1
printf '192.0.2.99 STREAM pve-mbp\n'
EOF
printf '#!/usr/bin/env bash\n[[ $1 == -r ]] || exit 2\nprintf "%%s\\n" "${PVE_TEST_KERNEL:-7.0.14-30-pve-t2}"\n' > "$BIN/uname"
cat > "$BIN/lsmod" <<'EOF'
#!/usr/bin/env bash
printf 'Module Size Used by\n'
if [[ ${PVE_TEST_MISSING_CORE:-0} != 1 ]]; then printf 't2bce_core 123 0\n'; fi
if [[ ${PVE_TEST_MISSING_VHCI:-0} != 1 ]]; then printf 't2bce_vhci 123 0\n'; fi
EOF
cat > "$BIN/modinfo" <<'EOF'
#!/usr/bin/env bash
[[ ${1:-} == zfs && ${PVE_TEST_NO_ZFS:-0} != 1 ]]
EOF
chmod 0755 "$BIN/systemctl" "$BIN/pvesm" "$BIN/curl" "$BIN/getent" "$BIN/uname" "$BIN/lsmod" "$BIN/modinfo"
: > "$TEST_ROOT/routed/readiness.calls"
env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_IP_BIN="$BIN/ip" \
  PVE_SYSTEMCTL_BIN="$BIN/systemctl" PVE_STORAGE_BIN="$BIN/pvesm" PVE_CURL_BIN="$BIN/curl" PVE_GETENT_BIN="$BIN/getent" \
  PVE_UNAME_BIN="$BIN/uname" PVE_LSMOD_BIN="$BIN/lsmod" PVE_MODINFO_BIN="$BIN/modinfo" \
  PVE_TEST_ROUTE_DEV=vmbr0 PVE_TEST_ROUTE_IP=192.0.2.99 "$ROOT/scripts/verify-pve-management-ready.sh" >/dev/null
grep -Fxq 'ready new-boot 192.0.2.99' "$TEST_ROOT/routed/var/lib/first-boot-proxmox.status"
for gate in 'systemctl is-active --quiet ssh' 'systemctl is-active --quiet pve-cluster' \
  'systemctl is-active --quiet pvedaemon' 'systemctl is-active --quiet pveproxy' \
  'systemctl is-active --quiet pvestatd' 'pvesm status' 'getent ahostsv4 pve-mbp' \
  'curl --silent --show-error --insecure --fail'; do
  if ! grep -Fq "$gate" "$TEST_ROOT/routed/readiness.calls"; then
    printf 'FAIL: successful readiness run did not consult gate: %s\n' "$gate" >&2
    exit 1
  fi
done

run_readiness_failure() {
  local boot=$1
  shift
  printf '%s\n' "$boot" > "$TEST_ROOT/routed/proc/sys/kernel/random/boot_id"
  if env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_IP_BIN="$BIN/ip" \
    PVE_SYSTEMCTL_BIN="$BIN/systemctl" PVE_STORAGE_BIN="$BIN/pvesm" PVE_CURL_BIN="$BIN/curl" PVE_GETENT_BIN="$BIN/getent" \
    PVE_UNAME_BIN="$BIN/uname" PVE_LSMOD_BIN="$BIN/lsmod" PVE_MODINFO_BIN="$BIN/modinfo" \
    PVE_TEST_ROUTE_DEV=vmbr0 PVE_TEST_ROUTE_IP=192.0.2.99 "$@" "$ROOT/scripts/verify-pve-management-ready.sh" >/dev/null 2>&1; then
    printf 'FAIL: readiness accepted an invalid T2 kernel/module state (%s).\n' "$boot" >&2
    exit 1
  fi
  grep -Fxq "not-ready $boot" "$TEST_ROOT/routed/var/lib/first-boot-proxmox.status"
}
run_readiness_failure wrong-kernel PVE_TEST_KERNEL=7.0.14-30-pve
run_readiness_failure missing-vhci PVE_TEST_MISSING_VHCI=1
run_readiness_failure missing-zfs PVE_TEST_NO_ZFS=1

run_readiness_gate_failure() {
  local boot=$1 reason=$2 expected_call=$3
  shift 3
  printf '%s\n' "$boot" > "$TEST_ROOT/routed/proc/sys/kernel/random/boot_id"
  : > "$TEST_ROOT/routed/readiness.calls"
  if env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_IP_BIN="$BIN/ip" \
    PVE_SYSTEMCTL_BIN="$BIN/systemctl" PVE_STORAGE_BIN="$BIN/pvesm" PVE_CURL_BIN="$BIN/curl" PVE_GETENT_BIN="$BIN/getent" \
    PVE_UNAME_BIN="$BIN/uname" PVE_LSMOD_BIN="$BIN/lsmod" PVE_MODINFO_BIN="$BIN/modinfo" \
    PVE_TEST_ROUTE_DEV=vmbr0 PVE_TEST_ROUTE_IP=192.0.2.99 "$@" \
    "$ROOT/scripts/verify-pve-management-ready.sh" > "$TEST_ROOT/readiness-failure.log" 2>&1; then
    printf 'FAIL: readiness accepted failed gate (%s).\n' "$boot" >&2
    exit 1
  fi
  grep -Fq "$reason" "$TEST_ROOT/readiness-failure.log" || {
    cat "$TEST_ROOT/readiness-failure.log" >&2
    printf 'FAIL: readiness failed for the wrong reason (%s).\n' "$boot" >&2
    exit 1
  }
  grep -Fq "$expected_call" "$TEST_ROOT/routed/readiness.calls" || {
    printf 'FAIL: readiness did not consult expected gate (%s).\n' "$expected_call" >&2
    exit 1
  }
  grep -Fxq "not-ready $boot" "$TEST_ROOT/routed/var/lib/first-boot-proxmox.status"
}
run_readiness_gate_failure failed-systemctl 'ssh.service is not active' \
  'systemctl is-active --quiet ssh' PVE_TEST_SYSTEMCTL_FAIL=ssh
run_readiness_gate_failure failed-getent 'name resolution for pve-mbp' \
  'getent ahostsv4 pve-mbp' PVE_TEST_GETENT_FAIL=1
run_readiness_gate_failure failed-pvesm 'local-lvm is not active' \
  'pvesm status' PVE_TEST_PVESM_FAIL=1
run_readiness_gate_failure failed-curl 'local HTTPS management endpoint did not respond' \
  'curl --silent --show-error --insecure --fail' PVE_TEST_CURL_FAIL=1

# A later boot without vmbr0 must replace the old ready result with its failure.
printf 'later-boot\n' > "$TEST_ROOT/routed/proc/sys/kernel/random/boot_id"
if env PATH="$BIN:$PATH" PVE_MANAGEMENT_TEST_ROOT="$TEST_ROOT/routed" PVE_IP_BIN="$BIN/ip" \
  PVE_SYSTEMCTL_BIN="$BIN/systemctl" PVE_STORAGE_BIN="$BIN/pvesm" PVE_CURL_BIN="$BIN/curl" PVE_GETENT_BIN="$BIN/getent" \
  PVE_TEST_ROUTE_DEV=enp2s0 PVE_TEST_ROUTE_IP=192.0.2.99 "$ROOT/scripts/verify-pve-management-ready.sh" >/dev/null 2>&1; then
  printf 'FAIL: kept stale ready state after a boot without vmbr0.\n' >&2
  exit 1
fi
grep -Fxq 'not-ready later-boot' "$TEST_ROOT/routed/var/lib/first-boot-proxmox.status"

grep -Fq 'ExecStartPre=/usr/local/sbin/sync-pve-mbp-hosts.sh' "$ROOT/scripts/pve-cluster-hosts-sync.conf"
if grep -Fq 'pvecm updatecerts --force' "$ROOT/scripts"/pve-* 2>/dev/null; then
  printf 'FAIL: a management script forces PVE certificate regeneration.\n' >&2
  exit 1
fi

printf 'PASS: wired-route selection, PVE-managed bridge migration/reread, DHCP IP refresh, and post-reboot readiness\n'
