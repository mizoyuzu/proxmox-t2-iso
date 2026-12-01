#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf -- "$WORK"' EXIT
BIN="$WORK/bin"
mkdir -p "$BIN"

cat > "$BIN/ip" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  '-4 route get 1.1.1.1') printf '1.1.1.1 via 192.0.2.1 dev enp2s0 src 192.0.2.25 uid 0\n' ;;
  '-4 route show default') printf 'default via 192.0.2.1 dev enp2s0 proto dhcp\n' ;;
  '-o -4 addr show dev enp2s0 scope global') printf '2: enp2s0 inet 192.0.2.25/24 scope global enp2s0\n' ;;
  *) printf 'unexpected ip arguments: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
cat > "$BIN/ifquery" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  -i)
    grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' "$2"
    ;;
  vmbr0)
    [[ ${PVE_TEST_FAIL_REREAD:-0} != 1 ]] || exit 1
    grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' \
      "${PVE_NETWORK_TEST_ROOT:?}/etc/network/interfaces"
    ;;
  --list)
    grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp' \
      "${PVE_NETWORK_TEST_ROOT:?}/etc/network/interfaces" && printf 'lo\nvmbr0\n'
    ;;
  *) printf 'unexpected ifquery arguments: %s\n' "$*" >&2; exit 2 ;;
esac
EOF
chmod 0755 "$BIN/ip" "$BIN/ifquery"

new_root() {
  local name=$1 root=$WORK/$1
  mkdir -p "$root/etc/network/interfaces.d" "$root/sys/class/net/enp2s0/device"
  printf 'auto lo\niface lo inet loopback\n\nauto enp2s0\niface enp2s0 inet dhcp\n    metric 100\n\nsource /etc/network/interfaces.d/*\n' \
    > "$root/etc/network/interfaces"
  printf '02:00:00:00:00:02\n' > "$root/sys/class/net/enp2s0/address"
}

run_configure() {
  local root=$1
  shift
  env PATH="$BIN:$PATH" PVE_NETWORK_TEST_ROOT="$root" PVE_IP_BIN="$BIN/ip" \
    PVE_IFQUERY_BIN="$BIN/ifquery" "$@" "$ROOT/scripts/configure-pve-network.sh"
}

# An included DHCP definition for the selected uplink must stop bridge staging.
new_root included-dhcp
printf 'iface enp2s0 inet dhcp\n    metric 50\n' > "$WORK/included-dhcp/etc/network/interfaces.d/uplink"
cp "$WORK/included-dhcp/etc/network/interfaces" "$WORK/included-dhcp/before"
if run_configure "$WORK/included-dhcp" PVE_TEST_ROUTE_DEV=enp2s0 >/dev/null 2>&1; then
  echo 'FAIL: accepted an interfaces.d DHCP stanza competing for the selected NIC' >&2
  exit 1
fi
cmp -s "$WORK/included-dhcp/before" "$WORK/included-dhcp/etc/network/interfaces"
test ! -e "$WORK/included-dhcp/etc/network/interfaces.first-boot-proxmox.bak"

# Any other iface definition for the uplink is also ambiguous, not just DHCP.
new_root included-static
printf 'iface enp2s0 inet static\n    address 192.0.2.99/24\n' > "$WORK/included-static/etc/network/interfaces.d/uplink"
if run_configure "$WORK/included-static" PVE_TEST_ROUTE_DEV=enp2s0 >/dev/null 2>&1; then
  echo 'FAIL: accepted a conflicting interfaces.d static stanza for the selected NIC' >&2
  exit 1
fi

# A post-replacement ifquery failure restores the original interfaces file.
new_root restore
cp "$WORK/restore/etc/network/interfaces" "$WORK/restore/before"
if run_configure "$WORK/restore" PVE_TEST_ROUTE_DEV=enp2s0 PVE_TEST_FAIL_REREAD=1 >/dev/null 2>&1; then
  echo 'FAIL: accepted a failed post-replacement ifquery reread' >&2
  exit 1
fi
cmp -s "$WORK/restore/before" "$WORK/restore/etc/network/interfaces"
cmp -s "$WORK/restore/before" "$WORK/restore/etc/network/interfaces.first-boot-proxmox.bak"

printf 'PASS: interfaces.d uplink conflicts are rejected and failed ifquery rereads restore the original interfaces file.\n'
