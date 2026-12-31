#!/usr/bin/env bash
# Battery+ — install the BCM4377b (Intel MacBook Air 9,1 / T2) suspend fix.
# Run as your normal user:   bash extras/wifi-suspend-fix/apply.sh
# An installed sleep hook that isn't Battery+'s own is kept; --force replaces it.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HOOK=/usr/lib/systemd/system-sleep/battery-plus-wifi-suspend-fix
RULE=/etc/udev/rules.d/81-battery-plus-disable-wifi-wakeup.rules
# sha256 of every hook version Battery+ has shipped, so an older one is still
# upgraded but a hook someone customised is not overwritten. Add the new hash
# here and in revert.sh whenever the hook changes.
SHIPPED_HOOKS="b73677d9c63f49f170f3c16343bfc43650273ae22e51b104d5d485ce77c72ebd"

force=false
case "${1:-}" in
  "") ;;
  --force) force=true ;;
  *) echo "usage: $0 [--force]" >&2; exit 2 ;;
esac

[ "$(id -u)" -ne 0 ] || { echo "Run as your normal user, not root — it calls sudo itself."; exit 1; }

if ! lspci -nn 2>/dev/null | grep -q '14e4:4488'; then
  echo "This machine doesn't report a BCM4377b (PCI 14e4:4488) Wi-Fi adapter —"
  echo "this fix is specific to that chip and is unlikely to help here."
  read -rp "Install anyway? [y/N] " a
  [[ ${a,,} == y ]] || { echo "aborted"; exit 0; }
fi

PCI_ADDR_RE='^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$'

# Install one file from this checkout as root, without root ever opening a
# path inside the checkout. The checkout is caller-writable, so a same-UID
# process could swap a source for a symlink to a root-only file (or for
# other bytes) between any check and root's open, and root would then copy
# whatever it found into a system file: world-readable, and for the sleep
# hook, executed as root on every suspend.
#
# So this unprivileged shell opens the source once as fd 3 (refusing a
# symlink, then confirming fd 3 is the inode the path named), fingerprints
# the bytes through that fd, and hands root that same fd as stdin. Root only
# ever receives bytes this user could read. Root stages them in a mktemp
# file in the destination directory (O_EXCL, 0600 root:root from the first
# byte, so neither systemd nor udev picks it up), refuses them unless they
# match the fingerprint, and only then sets the mode and renames over DEST.
#
#   root_install SRC DEST MODE
root_install() {
  local src=$1 dest=$2 mode=$3 src_id fd_id sha
  if [ -L "$src" ] || [ ! -f "$src" ]; then
    echo "Refusing: $src is not a regular file (symlink?). Nothing was installed." >&2
    exit 1
  fi
  exec 3<"$src"
  src_id=$(/usr/bin/stat -c %d:%i -- "$src")
  fd_id=$(/usr/bin/stat -L -c %d:%i -- "/proc/$$/fd/3")
  if [ ! -f "/proc/$$/fd/3" ] || [ "$src_id" != "$fd_id" ]; then
    echo "Refusing: $src changed while it was being opened. Nothing was installed." >&2
    exit 1
  fi
  sha=$(/usr/bin/sha256sum < "/proc/$$/fd/3" | /usr/bin/cut -d' ' -f1)
  sudo /usr/bin/bash -c '
    set -euo pipefail
    dest=$1 mode=$2 want=$3
    stage=
    trap '\''rm -f -- ${stage:+"$stage"}'\'' EXIT
    fail() { echo "Refusing to install $dest: $*" >&2; exit 1; }

    [[ $mode =~ ^[0-7]{3}$ ]] || fail "bad mode"
    [[ $want =~ ^[0-9a-f]{64}$ ]] || fail "malformed fingerprint"

    umask 022
    mkdir -p -- "${dest%/*}"
    umask 077
    stage=$(mktemp "$dest.XXXXXX")
    head -c 1048576 > "$stage"
    chown root:root "$stage"
    [ "$(sha256sum "$stage" | cut -d" " -f1)" = "$want" ] \
      || fail "the source changed while installing"
    chmod "$mode" "$stage"
    mv -f -- "$stage" "$dest"
    stage=
  ' _ "$dest" "$mode" "$sha" <&3
  exec 3<&-
}

# True if a hook is installed that Battery+ never shipped. One that can't be
# read counts as custom: when in doubt, leave it alone.
hook_is_custom() {
  [ -e "$HOOK" ] || [ -L "$HOOK" ] || return 1
  local sha
  sha=$(/usr/bin/sha256sum < "$HOOK" | /usr/bin/cut -d' ' -f1) || return 0
  [[ " $SHIPPED_HOOKS " != *" $sha "* ]]
}

keep_hook=false
if ! $force && hook_is_custom; then keep_hook=true; fi

echo "This will:"
if $keep_hook; then
  cat <<EOF
  • keep      $HOOK
                (it isn't a version Battery+ installed, so it may be a
                customised fix; to replace it, run ./apply.sh --force)
EOF
else
  cat <<EOF
  • install   $HOOK
                (unloads brcmfmac before suspend, reloads it after resume —
                works around a known PCI power-management timeout on this
                chip that can otherwise crash-loop suspend and drain the
                battery in hours)
EOF
fi
cat <<EOF
  • install   $RULE
                (stops the Wi-Fi card being armed as a suspend wakeup source)

Undo anytime with ./revert.sh
EOF
read -rp $'\nProceed? [y/N] ' a
[[ ${a,,} == y ]] || { echo "aborted"; exit 0; }

$keep_hook || root_install "$HERE/battery-plus-wifi-suspend-fix" "$HOOK" 755
root_install "$HERE/81-disable-wifi-wakeup.rules" "$RULE" 644
sudo udevadm control --reload
# lspci comes from the caller's PATH: only pass on a well-formed address.
addr=$(lspci -Dnn 2>/dev/null | awk '/14e4:4488/{print $1; exit}' || true)
if [[ $addr =~ $PCI_ADDR_RE ]]; then
  sudo udevadm trigger --action=add --subsystem-match=pci --sysname-match="$addr" || true
fi

cat <<EOF

Done. Verify next time the laptop sleeps:
  cat /sys/power/suspend_stats
  journalctl -t battery-plus-wifi-suspend-fix -b
EOF
