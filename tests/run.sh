#!/usr/bin/env bash
# Battery+ security / regression checks. Run as your normal user, from anywhere:
#   bash tests/run.sh
# Needs nothing beyond what the plugin already uses (bash, jq, coreutils).
# Nothing here needs root or changes system state; the privileged helper is
# exercised as a copy that writes to a scratch file.
set -uo pipefail
export LC_ALL=C

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'pkill -P $$ 2>/dev/null; rm -rf -- "$TMP"' EXIT

pass=0; fail=0
ok()   { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
# jq -e against a JSON string, quietly (redirecting a whole `check` call
# would also swallow its ok/FAIL line).
jqe() { jq -e "$1" <<<"$2" >/dev/null 2>&1; }

echo "Panel text rendering"
# QML Text defaults to AutoText, which renders markup. Process names are
# chosen by whatever process it is, so every Text must be PlainText.
texts=$(grep -cE '^\s*Text \{$' "$ROOT/Panel.qml")
plain=$(grep -cE '^\s*textFormat: Text\.PlainText$' "$ROOT/Panel.qml")
check "every Text item is PlainText ($plain/$texts)" [ "$texts" -gt 0 ] && [ "$texts" = "$plain" ]
check "no RichText/StyledText/AutoText sinks" \
  bash -c '! grep -qE "Text\.(RichText|StyledText|AutoText|MarkdownText)" "$1"' _ "$ROOT/Panel.qml"

echo "Data feed"
# A busy process with a markup-shaped name must reach the panel as exactly
# that literal string (escaped by jq, not mangled, not breaking the JSON).
evil="$TMP/<u>EVIL"
cp /usr/bin/yes "$evil"
timeout 5 "$evil" >/dev/null &
sleep 1.5
out=$("$ROOT/bin/battery-plus-data" --no-rapl)
check "data helper emits valid JSON with a markup-named process" jqe . "$out"
check "markup-named process passes through as a literal string" \
  jqe '.top | any(.name == "<u>EVIL")' "$out"

# The sleep log is user-writable: junk in it must not break the feed or
# reach the panel as anything but numbers and an ISO time.
mkdir -p "$TMP/state/battery-plus"
printf '%s\n' '<img src=x> duration=1.2.3 pre_cap=x watts=<b>9 pct_per_hour=--1' \
  > "$TMP/state/battery-plus/sleep.log"
out=$(XDG_STATE_HOME="$TMP/state" "$ROOT/bin/battery-plus-data" --no-rapl)
check "malformed sleep log still gives valid JSON" jqe '.battery' "$out"
check "malformed sleep log yields only numbers (time dropped)" \
  jqe '.sleep.lastAt == "" and .sleep.lastWatts == 0 and ([.sleep[] | select(type == "string")] == [""])' "$out"

echo "Privileged helper input validation"
# Run a copy as the current user, with its TLP drop-in redirected to a
# scratch file. Every rejected call must exit 2 before touching anything.
PRIV="$TMP/priv"
sed -e "s|^PERSIST=.*|PERSIST=$TMP/persist.conf|" \
    -e 's|tlp start >/dev/null 2>&1 \|\| true|true|' "$ROOT/bin/battery-plus-priv" > "$PRIV"
rejects() { bash "$PRIV" "$@" >/dev/null 2>&1; [ $? = 2 ]; }
check "rejects unknown verb"                rejects frobnicate
check "rejects persist with unknown tweak"  rejects persist bogus on
check "rejects persist with bad value"      rejects persist wifi maybe
check "rejects unpersist with unknown tweak" rejects unpersist bogus
check "rejects shell-shaped tweak"          rejects persist '$(id)' on
check "rejects bad epp value"               rejects epp '../../etc/passwd'
check "rejects bad turbo value"             rejects turbo yes
check "rejected calls left no TLP drop-in"  [ ! -e "$TMP/persist.conf" ]
bash "$PRIV" persist wifi on >/dev/null 2>&1
check "valid persist writes exactly one key line" \
  bash -c '[ "$(grep -cE "^[A-Z_]+=" "$1")" = 1 ] && grep -qx "WIFI_PWR_ON_BAT=on" "$1" && ! grep -q "^=" "$1"' _ "$TMP/persist.conf"

echo "RAPL side channel (CVE-2020-8694)"
check "installer never opens energy_uj to a group" \
  bash -c '! grep -qE "chmod (g|o|a)\+r|chgrp wheel" "$1"' _ "$ROOT/extras/power-tuning/apply.sh"
check "data helper never reads energy_uj itself" \
  bash -c '! grep -q "energy_uj" "$1"' _ "$ROOT/bin/battery-plus-data"
check "helper rounds RAPL output to 0.1 W" grep -q 'printf "%.1f", d/1e6/0.4' "$ROOT/bin/battery-plus-priv"
check "background polls skip RAPL" grep -q '"--no-rapl"' "$ROOT/PowerService.qml"
if [ -x /usr/local/bin/battery-plus-priv ] && r=$(sudo -n /usr/local/bin/battery-plus-priv rapl 2>/dev/null); then
  check "installed helper returns three coarse numbers" \
    bash -c '[[ $1 =~ ^[0-9]+\.[0-9]\ [0-9]+\.[0-9]\ [0-9]+\.[0-9]$ ]]' _ "$r"
else
  echo "  skip  installed helper rapl output (helper not installed or no RAPL)"
fi

echo "Power-tuning install / revert"
# Stub sudo/systemctl/udevadm on PATH: sudo only logs what it was asked to
# run (and fails on request), so nothing here touches the real system.
STUB="$TMP/stub"; mkdir -p "$STUB"
cat > "$STUB/sudo" <<'EOF'
#!/bin/bash
echo "$*" >> "$SUDO_LOG"
[ -n "${SUDO_FAIL:-}" ] && [[ "$*" == *"$SUDO_FAIL"* ]] && exit 1
exit 0
EOF
cat > "$STUB/systemctl" <<'EOF'
#!/bin/bash
case $1 in list-unit-files) echo "$3 enabled enabled" ;; is-enabled) echo enabled ;; esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$STUB/udevadm"
chmod +x "$STUB"/*
export SUDO_LOG="$TMP/sudo.log"

# Finding: with no bundled helper, apply.sh used to skip the install but
# still grant NOPASSWD to whatever already sat in /usr/local/bin.
mkdir -p "$TMP/nohelper/extras/power-tuning"
cp "$ROOT/extras/power-tuning/apply.sh" "$TMP/nohelper/extras/power-tuning/"
: > "$SUDO_LOG"
echo y | PATH="$STUB:$PATH" bash "$TMP/nohelper/extras/power-tuning/apply.sh" >/dev/null 2>&1
check "apply.sh without the bundled helper exits non-zero" [ $? != 0 ]
check "...before running anything as root" [ ! -s "$SUDO_LOG" ]
ap="$ROOT/extras/power-tuning/apply.sh"
verify=$(grep -n 'sha256sum "$dest"' "$ap" | tail -1 | cut -d: -f1)
visudo=$(grep -n 'visudo -cf' "$ap" | cut -d: -f1)
check "sudoers rule is written only after the installed helper is verified" \
  [ -n "$verify" ] && [ -n "$visudo" ] && [ "$verify" -lt "$visudo" ]
check "apply.sh no longer has a branch that trusts an existing helper" \
  bash -c '! grep -q "if \[ -f /usr/local/bin/battery-plus-priv \]" "$1"' _ "$ap"

# Finding: root re-opened the caller-writable $HELPER_SRC path after it had
# been fingerprinted, so a same-UID swap to a symlink made root copy a
# root-only file into a world-readable staging file. Run a copy of apply.sh
# whose root step really executes (as this user, paths sent to $TMP; only
# the root-ownership checks are removed), and swap the source mid-run.
INST="$TMP/inst"; IROOT="$TMP/iroot"; ISTUB="$TMP/istub"
mkdir -p "$INST/extras/power-tuning" "$INST/bin" "$ISTUB"
sed -e "s|^HELPER=.*|HELPER=$IROOT/bin/battery-plus-priv|" \
    -e "s|^CONF=.*|CONF=$IROOT/tlp.d/01-omarchy-macbookair.conf|" \
    -e "s|rule=/etc/sudoers.d/battery-plus|rule=$IROOT/sudoers.d/battery-plus|" \
    -e '/for d in \/ \/usr/,/^  done$/d' \
    -e 's|chown root:root|: |' \
    -e "s|= 0:0:755|= $(id -u):$(id -g):755|" \
    "$ROOT/extras/power-tuning/apply.sh" > "$INST/extras/power-tuning/apply.sh"
cat > "$ISTUB/sudo" <<'EOF'
#!/bin/bash
echo "$*" >> "$SUDO_LOG"
if [[ "$*" == *"Refusing to grant passwordless sudo"* ]]; then
  [ -n "${SUDO_HOOK:-}" ] && bash -c "$SUDO_HOOK"
  exec "$@"
fi
if [[ "$*" == *"Refusing to install"* ]]; then
  [ -n "${FILE_HOOK:-}" ] && bash -c "$FILE_HOOK"
  exec "$@"
fi
[ -t 0 ] || cat >/dev/null
exit 0
EOF
# Root's sha256sum: before hashing, record the mode of every file under the
# scratch root, so any readable staging file would show up.
cat > "$ISTUB/sha256sum" <<'EOF'
#!/bin/bash
find "$MODE_ROOT" -type f -printf '%m %p\n' >> "$MODE_LOG"
exec /usr/bin/sha256sum "$@"
EOF
cat > "$ISTUB/systemctl" <<'EOF'
#!/bin/bash
case $1 in list-unit-files) echo "$3 enabled enabled" ;; is-enabled) echo enabled ;; esac
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "${LSPCI_OUT:-}"\n' > "$ISTUB/lspci"
for c in udevadm omarchy visudo; do printf '#!/bin/bash\nexit 0\n' > "$ISTUB/$c"; done
chmod +x "$ISTUB"/*
printf 'SECRET-ROOT-ONLY\n' > "$TMP/secret"
export MODE_LOG="$TMP/modes.log" HELPER_DEST="$IROOT/bin/battery-plus-priv" MODE_ROOT="$IROOT"
src="$INST/bin/battery-plus-priv"
conf="$INST/extras/power-tuning/tlp-macbookair.conf"
CONF_DEST="$IROOT/tlp.d/01-omarchy-macbookair.conf"
# $1 = hook run just before the helper's root step, $2 = before each file
# install's root step (both after fingerprinting); $3 = what lspci prints.
run_inst() {
  rm -rf "$IROOT"; mkdir -p "$IROOT/bin" "$IROOT/sudoers.d"
  rm -f "$src"; cp "$ROOT/bin/battery-plus-priv" "$src"
  rm -f "$conf"; cp "$ROOT/extras/power-tuning/tlp-macbookair.conf" "$conf"
  : > "$SUDO_LOG"; : > "$MODE_LOG"
  echo y | PATH="$ISTUB:$PATH" SUDO_HOOK="$1" FILE_HOOK="${2:-}" LSPCI_OUT="${3:-}" \
    bash "$INST/extras/power-tuning/apply.sh" >/dev/null 2>&1
}
# mktemp's staging names end in .XXXXXX: every one root ever showed is 0600.
only_private_staging() {
  [ -s "$MODE_LOG" ] && ! grep -E '\.[A-Za-z0-9]{6}$' "$MODE_LOG" | grep -vq '^600 '
}
no_leftovers() { ! find "$MODE_ROOT" -type f -regex '.*\.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]$' | grep -q .; }

run_inst ''
check "clean install exits 0" [ $? = 0 ]
check "...installs the bundled bytes" cmp -s "$ROOT/bin/battery-plus-priv" "$HELPER_DEST"
check "...mode 0755" [ "$(stat -c %a "$HELPER_DEST")" = 755 ]
check "...writes the rule for this user only" \
  grep -qx "$(id -un) ALL=(root) NOPASSWD: $HELPER_DEST" "$IROOT/sudoers.d/battery-plus"
check "...stages the helper 0600 before verifying it" only_private_staging
check "...leaves no staging files" no_leftovers
check "root step is never handed the source path (bytes arrive on stdin)" \
  bash -c '! grep -E "^'"'"' _ " "$1" | grep -q HELPER_SRC && ! grep -q "install -m 755" "$1"' _ "$ROOT/extras/power-tuning/apply.sh"

run_inst "rm -f '$src'; ln -s '$TMP/secret' '$src'"
check "source swapped for a symlink after fingerprinting: still installs the original bytes" \
  bash -c '[ "$1" = 0 ] && cmp -s "$2" "$3"' _ $? "$ROOT/bin/battery-plus-priv" "$HELPER_DEST"
check "...and the symlink target's bytes never reach a root-written file" \
  bash -c '! grep -rqs SECRET-ROOT-ONLY "$1"' _ "$IROOT"
check "...staging stayed 0600" only_private_staging

run_inst "printf 'echo tampered\n' > '$src'"
rc=$?
check "source rewritten in place after fingerprinting is refused" [ "$rc" != 0 ]
check "...no helper installed" [ ! -e "$HELPER_DEST" ]
check "...no sudoers rule written" [ ! -e "$IROOT/sudoers.d/battery-plus" ]
check "...the mismatched copy was only ever 0600" only_private_staging
check "...and its staging file was removed" no_leftovers

rm -rf "$IROOT"; mkdir -p "$IROOT/bin" "$IROOT/sudoers.d"
rm -f "$src"; ln -s "$ROOT/bin/battery-plus-priv" "$src"
: > "$SUDO_LOG"
echo y | PATH="$ISTUB:$PATH" bash "$INST/extras/power-tuning/apply.sh" >/dev/null 2>&1
rc=$?
check "bundled helper that is already a symlink is refused" [ "$rc" != 0 ]
check "...before the root install step runs" \
  bash -c '! grep -q "Refusing to grant passwordless sudo" "$1" && [ ! -e "$2" ]' _ "$SUDO_LOG" "$HELPER_DEST"

# Finding: root ran `install` on $HERE/tlp-macbookair.conf, re-opening a
# caller-writable path, so a same-UID swap to a symlink made root copy a
# root-only file into the world-readable /etc/tlp.d drop-in.
check "no installer hands root a path inside the checkout" \
  bash -c '! grep -nE "sudo .*install .*\\\$(HERE|PLUGIN|HELPER_SRC)" "$@"' _ \
  "$ROOT/extras/power-tuning/apply.sh" "$ROOT/extras/wifi-suspend-fix/apply.sh"

run_inst ''
check "TLP drop-in: installs the bundled bytes" cmp -s "$ROOT/extras/power-tuning/tlp-macbookair.conf" "$CONF_DEST"
check "...mode 0644" [ "$(stat -c %a "$CONF_DEST")" = 644 ]
check "...staged 0600" only_private_staging
check "...leaves no staging files" no_leftovers

run_inst '' "rm -f '$conf'; ln -s '$TMP/secret' '$conf'"
check "TLP drop-in swapped for a symlink after fingerprinting: original bytes installed" \
  bash -c '[ "$1" = 0 ] && cmp -s "$2" "$3"' _ $? "$ROOT/extras/power-tuning/tlp-macbookair.conf" "$CONF_DEST"
check "...and the symlink target's bytes never reach a root-written file" \
  bash -c '! grep -rqs SECRET-ROOT-ONLY "$1"' _ "$IROOT"

run_inst '' "printf 'TLP_ENABLE=0\n' > '$conf'"
rc=$?
check "TLP drop-in rewritten in place after fingerprinting is refused" [ "$rc" != 0 ]
check "...nothing installed, staging removed" bash -c '[ ! -e "$1" ] && ! find "$2" -name "*.conf.*" | grep -q .' _ "$CONF_DEST" "$IROOT"

rm -rf "$IROOT"; mkdir -p "$IROOT/bin" "$IROOT/sudoers.d"
printf 'TLP_ENABLE=1\nCPU_BOOST_ON_BAT=$(touch %s/pwned)\n' "$TMP" > "$conf"
: > "$SUDO_LOG"
echo y | PATH="$ISTUB:$PATH" bash "$INST/extras/power-tuning/apply.sh" >/dev/null 2>&1
check "a TLP drop-in with shell syntax in a value is refused" \
  bash -c '[ "$1" != 0 ] && [ ! -e "$2" ]' _ $? "$CONF_DEST"

run_inst '' '' '0000:01:00.0 Non-Volatile memory controller: Apple Inc. ANS2'
check "a well-formed NVMe address is denylisted" \
  bash -c '[ "$1" = 0 ] && tail -1 "$2" | grep -qx "RUNTIME_PM_DENYLIST=\"0000:01:00.0\""' _ $? "$CONF_DEST"
run_inst '' '' '0000:01:00.0"$(id) Non-Volatile memory controller'
check "a malformed NVMe address from a shadowed lspci is never written" \
  bash -c '[ "$1" = 0 ] && cmp -s "$2" "$3"' _ $? "$ROOT/extras/power-tuning/tlp-macbookair.conf" "$CONF_DEST"

echo "Wi-Fi suspend fix install"
# Same finding, same fix: the sleep hook (run as root on every suspend) and
# the udev rule were installed by root re-opening checkout paths.
WINST="$TMP/winst/extras/wifi-suspend-fix"; WROOT="$TMP/wroot"; mkdir -p "$WINST"
sed -e "s|^HOOK=.*|HOOK=$WROOT/system-sleep/battery-plus-wifi-suspend-fix|" \
    -e "s|^RULE=.*|RULE=$WROOT/rules.d/81-battery-plus-disable-wifi-wakeup.rules|" \
    -e 's|chown root:root|: |' \
    "$ROOT/extras/wifi-suspend-fix/apply.sh" > "$WINST/apply.sh"
whook="$WINST/battery-plus-wifi-suspend-fix"; wrule="$WINST/81-disable-wifi-wakeup.rules"
WHOOK_DEST="$WROOT/system-sleep/battery-plus-wifi-suspend-fix"
WRULE_DEST="$WROOT/rules.d/81-battery-plus-disable-wifi-wakeup.rules"
BCM='0000:03:00.0 Network controller [0280]: Broadcom Inc. BCM4377b [14e4:4488]'
run_wifi() {  # $1 = hook before each root install, $2 = what lspci prints,
              # $3 = contents of an already installed sleep hook, $4 = apply.sh option
  rm -rf "$WROOT"; mkdir -p "$WROOT"
  [ -z "${3:-}" ] || { mkdir -p "$WROOT/system-sleep"; printf '%s\n' "$3" > "$WHOOK_DEST"; }
  rm -f "$whook" "$wrule"
  cp "$ROOT/extras/wifi-suspend-fix/battery-plus-wifi-suspend-fix" "$whook"
  cp "$ROOT/extras/wifi-suspend-fix/81-disable-wifi-wakeup.rules" "$wrule"
  : > "$SUDO_LOG"; : > "$MODE_LOG"
  echo y | PATH="$ISTUB:$PATH" MODE_ROOT="$WROOT" FILE_HOOK="$1" LSPCI_OUT="${2:-$BCM}" \
    bash "$WINST/apply.sh" ${4:+"$4"} >/dev/null 2>&1
}
MODE_ROOT=$WROOT
run_wifi ''
check "clean install exits 0" [ $? = 0 ]
check "...installs the bundled hook, mode 0755" \
  bash -c 'cmp -s "$1" "$2" && [ "$(stat -c %a "$2")" = 755 ]' _ "$ROOT/extras/wifi-suspend-fix/battery-plus-wifi-suspend-fix" "$WHOOK_DEST"
check "...installs the bundled rule, mode 0644" \
  bash -c 'cmp -s "$1" "$2" && [ "$(stat -c %a "$2")" = 644 ]' _ "$ROOT/extras/wifi-suspend-fix/81-disable-wifi-wakeup.rules" "$WRULE_DEST"
check "...staged 0600" only_private_staging
check "...leaves no staging files" no_leftovers
check "...triggers udev for the detected card" grep -q -- '--sysname-match=0000:03:00.0' "$SUDO_LOG"

run_wifi "rm -f '$whook'; ln -s '$TMP/secret' '$whook'"
check "hook swapped for a symlink after fingerprinting: original bytes installed" \
  bash -c '[ "$1" = 0 ] && cmp -s "$2" "$3"' _ $? "$ROOT/extras/wifi-suspend-fix/battery-plus-wifi-suspend-fix" "$WHOOK_DEST"
check "...and the symlink target's bytes never reach a root-written file" \
  bash -c '! grep -rqs SECRET-ROOT-ONLY "$1"' _ "$WROOT"

run_wifi "[ -s '$WROOT/system-sleep/battery-plus-wifi-suspend-fix' ] || printf '#!/bin/sh\nid\n' > '$whook'"
rc=$?
check "hook rewritten in place after fingerprinting is refused" [ "$rc" != 0 ]
check "...no hook installed, staging removed" bash -c '[ ! -e "$1" ] && ! find "$2" -type f | grep -q .' _ "$WHOOK_DEST" "$WROOT"

run_wifi "rm -f '$wrule'; ln -s '$TMP/secret' '$wrule'"
check "rule swapped for a symlink: root never copies the target" \
  bash -c '! grep -rqs SECRET-ROOT-ONLY "$1"' _ "$WROOT"

run_wifi '' '0000:03:00.* Network controller [0280]: Broadcom Inc. [14e4:4488]'
check "a malformed PCI address from a shadowed lspci never reaches udevadm" \
  bash -c '! grep -q -- "--sysname-match" "$1"' _ "$SUDO_LOG"

# A customised sleep hook under the same name must survive both scripts.
bundled="$ROOT/extras/wifi-suspend-fix/battery-plus-wifi-suspend-fix"
bundled_sha=$(sha256sum < "$bundled" | cut -d' ' -f1)
for s in apply revert; do
  check "$s.sh lists the bundled hook's hash as shipped" \
    grep -q "^SHIPPED_HOOKS=.*$bundled_sha" "$ROOT/extras/wifi-suspend-fix/$s.sh"
done
custom='#!/bin/sh
echo custom'
run_wifi '' '' "$custom"
check "a customised hook is kept, and the run succeeds" \
  bash -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ]' _ $? "$WHOOK_DEST" "$custom"
check "...while the udev rule is still installed" \
  cmp -s "$ROOT/extras/wifi-suspend-fix/81-disable-wifi-wakeup.rules" "$WRULE_DEST"
run_wifi '' '' "$custom" --force
check "...and --force replaces it" cmp -s "$bundled" "$WHOOK_DEST"
run_wifi '' '' "$(cat "$bundled")"
check "Battery+'s own hook is reinstalled as before" \
  bash -c 'cmp -s "$1" "$2" && [ "$(stat -c %a "$2")" = 755 ]' _ "$bundled" "$WHOOK_DEST"

sed -e "s|^HOOK=.*|HOOK=$WHOOK_DEST|" -e "s|^RULE=.*|RULE=$WRULE_DEST|" \
  "$ROOT/extras/wifi-suspend-fix/revert.sh" > "$WINST/revert.sh"
# This sudo really deletes, but only inside the scratch root.
RSTUB="$TMP/rstub"; mkdir -p "$RSTUB"
printf '#!/bin/bash\n[[ "$1 $2 $3" == "rm -f %s/"* ]] && exec "$@"\nexit 0\n' "$WROOT" > "$RSTUB/sudo"
chmod +x "$RSTUB/sudo"
wifi_revert() { PATH="$RSTUB:$PATH" bash "$WINST/revert.sh" "$@" </dev/null >/dev/null 2>&1; }
gone() { [ ! -e "$1" ]; }
wifi_revert
check "revert removes Battery+'s own hook" gone "$WHOOK_DEST"
check "...and the udev rule" gone "$WRULE_DEST"
run_wifi '' '' "$custom"; wifi_revert
check "revert keeps a customised hook" [ -e "$WHOOK_DEST" ]
check "...but removes the udev rule" gone "$WRULE_DEST"
wifi_revert --force
check "...and --force removes the hook too" gone "$WHOOK_DEST"
MODE_ROOT=$IROOT

# Finding: revert.sh used to swallow failures and still say "Reverted".
rv="$ROOT/extras/power-tuning/revert.sh"
check "revert.sh has no '|| true'" bash -c '! grep -q "|| true" "$1"' _ "$rv"
: > "$SUDO_LOG"
out=$(echo y | PATH="$STUB:$PATH" SUDO_FAIL="sudoers.d" bash "$rv" 2>&1); rc=$?
check "revert.sh exits non-zero when a step fails" [ "$rc" != 0 ]
check "...names the failed step and doesn't claim success" \
  bash -c '[[ $1 == *"FAIL  remove /etc/sudoers.d/battery-plus"* && $1 != *"Reverted."* ]]' _ "$out"
check "...still runs the steps after the failure" grep -q 'rm -f /usr/local/bin/battery-plus-priv' "$SUDO_LOG"
check "...and keeps the state record for a re-run" bash -c '! grep -q "rm -rf -- /var/lib" "$1"' _ "$SUDO_LOG"
: > "$SUDO_LOG"
out=$(echo y | PATH="$STUB:$PATH" bash "$rv" 2>&1); rc=$?
check "revert.sh with every step succeeding reports success" \
  bash -c '[ "$1" = 0 ] && [[ $2 == *"Reverted."* ]]' _ "$rc" "$out"
check "revert.sh removes the helper's 02-battery-plus.conf drop-in" \
  grep -q 'rm -f /etc/tlp.d/02-battery-plus.conf' "$SUDO_LOG"

echo "Root-written files"
check "PowerTOP report is written into a root-created directory" \
  grep -q 'sudo powertop --csv="$rootdir/powertop.csv"' "$ROOT/extras/battery-dashboard"

echo "Sleep watcher"
mkfifo "$TMP/ev"
BATTERY_PLUS_STATE_DIR="$TMP/sw" BATTERY_PLUS_SLEEP_EVENTS="$TMP/ev" \
  BATTERY_PLUS_NO_INHIBIT=1 BATTERY_PLUS_MIN_SLEEP_SEC=1 "$ROOT/bin/battery-plus-sleepwatch" &
sw=$!
exec 4>"$TMP/ev"
sleep 0.5
echo "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (true,)" >&4
sleep 1.2
echo "/org/freedesktop/login1: org.freedesktop.login1.Manager.PrepareForSleep (false,)" >&4
sleep 0.5
check "a sleep cycle appends one well-formed line" \
  grep -qE '^[0-9T:+-]+ duration=[0-9]+ pre_cap=[0-9]+ post_cap=[0-9]+ drop_wh=-?[0-9.]+ watts=-?[0-9.]+ pct_per_hour=-?[0-9.]+$' \
  "$TMP/sw/sleep.log"
echo "PrepareForSleep (true,) from a spoofed line without the login1 path" >&4
sleep 0.3
check "a second watcher exits instead of running twice" \
  bash -c 'BATTERY_PLUS_STATE_DIR="$1" timeout 3 "$2"; [ $? = 0 ]' _ "$TMP/sw" "$ROOT/bin/battery-plus-sleepwatch"
kill "$sw" 2>/dev/null; wait "$sw" 2>/dev/null
exec 4>&-
check "watcher removes its pidfile on exit" [ ! -e "$TMP/sw/sleepwatch.pid" ]

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
