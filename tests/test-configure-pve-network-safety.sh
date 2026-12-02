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
cat > "$BIN/mv" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${PVE_TEST_FAIL_PENDING_INSTALL:-0} == 1 ]]; then
  source=''
  destination=''
  for argument in "$@"; do
    [[ $argument == -- ]] && continue
    [[ $argument == */interfaces.new.stage.* ]] && source=$argument
    destination=$argument
  done
  if [[ -n $source && $destination == */interfaces.new ]]; then
    echo 'injected pending-file install failure' >&2
    exit 1
  fi
fi
exec /bin/mv "$@"
EOF
chmod 0755 "$BIN/mv"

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

# A PVE-generated pending snapshot without vmbr0 is synchronized, so
# pvenetcommit cannot replace the staged bridge with stale content.
new_root pending-auto
cp "$WORK/pending-auto/etc/network/interfaces" "$WORK/pending-auto/etc/network/interfaces.new"
run_configure "$WORK/pending-auto" PVE_TEST_ROUTE_DEV=enp2s0 >/dev/null
cmp -s "$WORK/pending-auto/etc/network/interfaces" "$WORK/pending-auto/etc/network/interfaces.new"
cp "$WORK/pending-auto/etc/network/interfaces" "$WORK/pending-auto/staged"
mv "$WORK/pending-auto/etc/network/interfaces.new" "$WORK/pending-auto/etc/network/interfaces"
grep -Eq '^[[:space:]]*iface[[:space:]]+vmbr0[[:space:]]+inet[[:space:]]+dhcp$' \
  "$WORK/pending-auto/etc/network/interfaces"
cmp -s "$WORK/pending-auto/staged" "$WORK/pending-auto/etc/network/interfaces"

# Do not create a pending file when PVE did not create one first.
new_root no-pending
run_configure "$WORK/no-pending" PVE_TEST_ROUTE_DEV=enp2s0 >/dev/null
test ! -e "$WORK/no-pending/etc/network/interfaces.new"

# An operator-authored pending vmbr0 is rejected before any file or backup changes.
new_root pending-conflict
cat > "$WORK/pending-conflict/etc/network/interfaces.new" <<'EOF'
auto lo
iface lo inet loopback

auto vmbr0
iface vmbr0 inet static
    address 192.0.2.99/24
EOF
cp "$WORK/pending-conflict/etc/network/interfaces" "$WORK/pending-conflict/interfaces.before"
cp "$WORK/pending-conflict/etc/network/interfaces.new" "$WORK/pending-conflict/interfaces.new.before"
if run_configure "$WORK/pending-conflict" PVE_TEST_ROUTE_DEV=enp2s0 >/dev/null 2>&1; then
  echo 'FAIL: accepted a hand-authored pending vmbr0 stanza' >&2
  exit 1
fi
cmp -s "$WORK/pending-conflict/interfaces.before" "$WORK/pending-conflict/etc/network/interfaces"
cmp -s "$WORK/pending-conflict/interfaces.new.before" "$WORK/pending-conflict/etc/network/interfaces.new"
test ! -e "$WORK/pending-conflict/etc/network/interfaces.first-boot-proxmox.bak"
env PATH="$BIN:$PATH" PVE_NETWORK_TEST_ROOT="$WORK/pending-conflict" PVE_IP_BIN="$BIN/ip" \
  PVE_IFQUERY_BIN="$BIN/ifquery" "$ROOT/scripts/configure-pve-network.sh" --route-only >/dev/null
cmp -s "$WORK/pending-conflict/interfaces.before" "$WORK/pending-conflict/etc/network/interfaces"
cmp -s "$WORK/pending-conflict/interfaces.new.before" "$WORK/pending-conflict/etc/network/interfaces.new"
test ! -e "$WORK/pending-conflict/etc/network/interfaces.first-boot-proxmox.bak"

# A failed pending-file install rolls back the main file and preserves the
# pre-existing pending snapshot.
new_root pending-install-failure
cp "$WORK/pending-install-failure/etc/network/interfaces" \
  "$WORK/pending-install-failure/etc/network/interfaces.new"
cat > "$WORK/pending-install-failure/etc/network/interfaces.d/vmbr0" <<'EOF'
auto vmbr0
iface vmbr0 inet dhcp
    bridge-ports enp2s0
    bridge-stp off
    bridge-fd 0
EOF
cp "$WORK/pending-install-failure/etc/network/interfaces" "$WORK/pending-install-failure/interfaces.before"
cp "$WORK/pending-install-failure/etc/network/interfaces.new" "$WORK/pending-install-failure/interfaces.new.before"
cp "$WORK/pending-install-failure/etc/network/interfaces.d/vmbr0" "$WORK/pending-install-failure/interfaces.d-vmbr0.before"
if run_configure "$WORK/pending-install-failure" PVE_TEST_ROUTE_DEV=enp2s0 \
  PVE_TEST_FAIL_PENDING_INSTALL=1 >/dev/null 2>&1; then
  echo 'FAIL: accepted a failed atomic pending-file install' >&2
  exit 1
fi
cmp -s "$WORK/pending-install-failure/interfaces.before" \
  "$WORK/pending-install-failure/etc/network/interfaces"
cmp -s "$WORK/pending-install-failure/interfaces.new.before" \
  "$WORK/pending-install-failure/etc/network/interfaces.new"
cmp -s "$WORK/pending-install-failure/interfaces.before" \
  "$WORK/pending-install-failure/etc/network/interfaces.first-boot-proxmox.bak"
cmp -s "$WORK/pending-install-failure/interfaces.d-vmbr0.before" \
  "$WORK/pending-install-failure/etc/network/interfaces.d/vmbr0"
test ! -e "$WORK/pending-install-failure/etc/network/interfaces.d-vmbr0.first-boot-proxmox.bak"

printf 'PASS: uplink conflicts, route-only safety, pending interfaces synchronization/rejection, and post-replacement rollback.\n'
