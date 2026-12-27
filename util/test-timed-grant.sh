#!/bin/bash
# End-to-end test for `sudo --grant`. Run as root, in a DISPOSABLE VM only: it installs a setuid
# binary, creates a user, and changes the system clock. It cleans all of that up afterwards.
#
#   SUDO_RS_SUDOERS_PATH=/etc/sudo-rs-grant-test cargo build --release --target-dir target/grant-test
#   sudo util/test-timed-grant.sh target/grant-test/release/sudo
set -uo pipefail

[[ $EUID == 0 && -x ${1:-} ]] || { echo "usage (as root): $0 path/to/sudo"; exit 2; }
systemd-detect-virt --quiet --vm || { echo "refusing to run outside a VM"; exit 2; }

conf=/etc/sudo-rs-grant-test
sudo=/usr/local/libexec/sudo-grant-test
user=grant-test
other=grant-test2
pass=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')
if [[ -e $conf || -e $sudo ]] || id $user &>/dev/null || id $other &>/dev/null; then
    echo "leftovers from an earlier run: $conf, $sudo, users $user and $other"; exit 2
fi
ntp=$(timedatectl show -p NTP --value)
failed=0 count=0

uptime_s() { cut -d. -f1 /proc/uptime; }
clock_offset=0
move_clock() { date -s "@$(($(date +%s) + $1))" >/dev/null; clock_offset=$((clock_offset + $1)); }

cleanup() {
    ((clock_offset)) && move_clock $((-clock_offset))
    [[ $ntp == yes ]] && timedatectl set-ntp true
    rm -f "/run/sudo-rs/ts/$(id -u $user)" "/run/sudo-rs/ts/$(id -u $other)"
    userdel -r $user 2>/dev/null; userdel -r $other 2>/dev/null
    rm -rf $conf $sudo
}
trap cleanup EXIT

useradd -m $user && useradd -m $other
printf '%s:%s\n' $user "$pass" $other "$pass" | chpasswd
install -D -m 4755 "$1" $sudo
mkdir -m 755 $conf

policy() { printf '%s\n' "$user ALL=(ALL) ${tag:-}ALL" "$other ALL=(ALL) ALL" "$@" > $conf/sudoers; chmod 440 $conf/sudoers; }
as() { local who=$1; shift; runuser -u "$who" -- setsid -w "$@"; }   # a new session every time
root_ok() { [[ $(as "${1:-$user}" $sudo -n id -u 2>/dev/null) == 0 ]]; }
grant() { printf '%s\n' "${2-$pass}" | as $user $sudo -S --grant "$1" 2>&1; }
# start a grant, and make sure that it really works before testing how it ends
start_grant() { grant "$1" >/dev/null && root_ok || { echo "FAIL  could not start a grant"; failed=$((failed + 1)); }; }
reset() { as $user $sudo -K; }
check() {
    local want=$1 what=$2; shift 2; count=$((count + 1))
    if "$@" >/dev/null; then local got=yes; else local got=no; fi
    if [[ $got == "$want" ]]; then echo "ok    $what"; else echo "FAIL  $what"; failed=$((failed + 1)); fi
}

echo "# Policy"
policy
check no  "without a grant, a password is needed"            root_ok
check no  "grants are off by default"                        grant 5s
policy "Defaults:$user grant_timeout=1"
check no  "a grant longer than grant_timeout is refused"     grant 61s
check no  "a wrong password is refused"                      grant 30s wrong
check no  "and none of the above left a grant behind"        root_ok

echo "# Use"
check yes "a grant with the right password works"            grant 30s
check yes "it works in another session"                      root_ok
check yes "it works in a real terminal"                      as $user script -qec "$sudo -n true" /dev/null
check no  "it does not work for another user"                root_ok $other
check no  "'sudo -k command' ignores it"                     as $user $sudo -k -n true
check no  "it cannot be used to create another grant"        grant 30s wrong
check yes "a failed attempt leaves the grant alone"          root_ok

echo "# Ending it early"
start_grant 30s; as $user $sudo -k;     check no "after sudo -k"            root_ok
start_grant 30s; reset;            check no "after sudo -K"            root_ok
start_grant 30s; policy;           check no "after grant_timeout is removed from sudoers" root_ok
policy "Defaults:$user grant_timeout=0.1"; check no "after grant_timeout is lowered below what is left" root_ok
policy "Defaults:$user grant_timeout=1" "Defaults!/usr/bin/id grant_timeout=0"
check no  "for a command that is excluded in sudoers"        root_ok
check yes "but other commands still work"                    as $user $sudo -n true

echo "# A NOPASSWD rule is not enough to create a grant"
reset; tag="NOPASSWD: " policy "Defaults:$user grant_timeout=1"
check yes "(the NOPASSWD rule itself works)"                root_ok
check no  "wrong password"                                   grant 30s wrong
policy "Defaults:$user grant_timeout=1"

echo "# Expiry"
reset; start_grant 4s; start=$(uptime_s)
while (($(uptime_s) < start + 3)); do root_ok; sleep 0.3; done
sleep 2.2
check no  "it ends on time, even when used constantly"       root_ok

echo "# Clock changes"
[[ $ntp == yes ]] && timedatectl set-ntp false
start_grant 5s; move_clock -86400
check yes "still valid just after moving the clock back a day" root_ok
sleep 5.5
check no  "moving the clock back does not extend it"         root_ok
move_clock 86400; start_grant 30s; move_clock 86400
check yes "moving the clock forward does not end it"         root_ok

echo; echo "$((count - failed)) of $count checks passed"
exit $((failed > 0))
