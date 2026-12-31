#!/usr/bin/env bash
# Battery+ — remove the BCM4377b suspend fix. Run as your normal user.
# A sleep hook that isn't Battery+'s own is kept; --force removes it too.
set -euo pipefail

HOOK=/usr/lib/systemd/system-sleep/battery-plus-wifi-suspend-fix
RULE=/etc/udev/rules.d/81-battery-plus-disable-wifi-wakeup.rules
# sha256 of every hook version Battery+ has shipped. Keep in step with apply.sh.
SHIPPED_HOOKS="b73677d9c63f49f170f3c16343bfc43650273ae22e51b104d5d485ce77c72ebd"

force=false
case "${1:-}" in
  "") ;;
  --force) force=true ;;
  *) echo "usage: $0 [--force]" >&2; exit 2 ;;
esac

hook_is_custom() {
  [ -e "$HOOK" ] || [ -L "$HOOK" ] || return 1
  local sha
  sha=$(/usr/bin/sha256sum < "$HOOK" | /usr/bin/cut -d' ' -f1) || return 0
  [[ " $SHIPPED_HOOKS " != *" $sha "* ]]
}

keep_hook=false
if ! $force && hook_is_custom; then keep_hook=true; fi

$keep_hook || sudo rm -f "$HOOK"
sudo rm -f "$RULE"
sudo udevadm control --reload

if $keep_hook; then
  echo "Kept $HOOK:"
  echo "it isn't a version Battery+ installed. Undo it with whatever put it there,"
  echo "or run ./revert.sh --force to remove it anyway."
  echo "Removed the udev rule; the card is re-armable as a wakeup source on next boot."
else
  echo "Removed the Wi-Fi suspend fix. brcmfmac will stay bound across suspend again,"
  echo "and the card is re-armable as a wakeup source on next boot."
fi
