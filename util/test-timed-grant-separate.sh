#!/bin/bash
# Test that a build with its own SUDO_RS_TIMESTAMP_PATH doesn't interfere with the sudo-rs that is
# installed on the system. Run as root, in a DISPOSABLE VM where /usr/bin/sudo is sudo-rs.
#
#   export SUDO_RS_SUDOERS_PATH=/etc/sudo-rs-grant-test
#   cargo build --release --target-dir target/grant-test
#   SUDO_RS_TIMESTAMP_PATH=/run/sudo-rs-grant-test/ts cargo build --release --target-dir target/grant-separate
#   sudo util/test-timed-grant-separate.sh target/grant-test/release/sudo target/grant-separate/release/sudo
set -uo pipefail

[[ $EUID == 0 && -x ${1:-} && -x ${2:-} ]] || { echo "usage (as root): $0 shared-build separate-build"; exit 2; }
systemd-detect-virt --quiet --vm || { echo "refusing to run outside a VM"; exit 2; }
/usr/bin/sudo --version | grep -q '^sudo-rs' || { echo "/usr/bin/sudo is not sudo-rs"; exit 2; }

user=grant-test
conf=/etc/sudo-rs-grant-test
own=/run/sudo-rs-grant-test
dropin=/etc/sudoers.d/grant-test
shared=/usr/local/libexec/sudo-grant-shared
separate=/usr/local/libexec/sudo-grant-separate
copy=/root/grant-test-copy
for f in $conf $own $dropin $shared $separate $copy; do
    [[ -e $f ]] && { echo "leftover from an earlier run: $f"; exit 2; }
done
id $user &>/dev/null && { echo "leftover user: $user"; exit 2; }
failed=0 count=0
pass=$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')

cleanup() {
    rm -f "/run/sudo-rs/ts/$uid" $dropin $shared $separate
    userdel -r $user 2>/dev/null
    rm -rf $conf $own $copy
}
useradd -m $user; uid=$(id -u $user)
trap cleanup EXIT
echo "$user:$pass" | chpasswd
install -D -m 4755 "$1" $shared
install -D -m 4755 "$2" $separate
mkdir -m 755 $conf
printf '%s\n' "$user ALL=(ALL) ALL" "Defaults:$user grant_timeout=5" > $conf/sudoers
echo "$user ALL=(ALL) ALL" > $dropin
chmod 440 $conf/sudoers $dropin
visudo -cf $dropin >/dev/null || exit 2

as() { runuser -u $user -- setsid -w "$@"; }
grant() { echo "$pass" | as "$1" -S --grant 2m &>/dev/null; }
stock() { echo "$pass" | as /usr/bin/sudo -S true &>/dev/null; }
open_for() { as "$@" -n true 2>/dev/null; }
check() {
    local want=$1 what=$2 got=no; shift 2; count=$((count + 1))
    "$@" && got=yes
    if [[ $got == "$want" ]]; then echo "ok    $what"; else echo "FAIL  $what"; failed=$((failed + 1)); fi
}

echo "# Records in the same folder (default build)"
check yes "a grant starts"                                        grant $shared
check yes "it works"                                              open_for $shared
check yes "the system's sudo accepts the password"                stock
check no  "after that, the grant is gone"                         open_for $shared
as $shared -K

echo "# Records in a separate folder"
check yes "a grant starts"                                        grant $separate
check yes "its record is in the separate folder"                  test -s "$own/ts/$uid"
check yes "it works"                                              open_for $separate
check no  "it does not open the system's sudo"                    open_for /usr/bin/sudo
check yes "the system's sudo accepts the password"                stock
check yes "after that, the grant still works"                     open_for $separate
as /usr/bin/sudo -K
check yes "it still works after 'sudo -K' of the system's sudo"   open_for $separate
# shellcheck disable=SC2016
both='echo "$1" | "$2" -S true 2>/dev/null || exit 0 # makes the check fail
"$3" -n true 2>/dev/null'
as $separate -K
check no  "a password for the separate build doesn't count for the system's sudo, in one session" \
    as bash -c "$both" _ "$pass" $separate /usr/bin/sudo
as $separate -K; as /usr/bin/sudo -K
check no  "nor the other way around"                              as bash -c "$both" _ "$pass" /usr/bin/sudo $separate
as /usr/bin/sudo -K

echo "# The variable has no effect on a running program"
check yes "a grant starts"                                        grant $separate
mkdir -p $copy/ts; cp -p "$own/ts/$uid" "$copy/ts/"
check yes "it is found, although the variable names an empty folder" \
    as env SUDO_RS_TIMESTAMP_PATH=/nonexistent $separate -n true
as $separate -K
check no  "a valid copy in another folder is not used, although the variable names that folder" \
    as env SUDO_RS_TIMESTAMP_PATH=$copy/ts $separate -n true 2>/dev/null
cp -p "$copy/ts/$uid" "$own/ts/"
check yes "(that copy was valid: it works in the right folder)"   open_for $separate

echo; echo "$((count - failed)) of $count checks passed"
exit $((failed > 0))
