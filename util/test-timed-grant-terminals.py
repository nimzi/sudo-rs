#!/usr/bin/env python3
"""Test that a grant covers all terminals of a user. Run as root, in a DISPOSABLE VM only.

It opens real terminals, including one over SSH (this needs a local SSH server), and compares
which of them ask for a password. See test-timed-grant.sh for how to build the binary.

    sudo util/test-timed-grant-terminals.py target/grant-test/release/sudo
"""

import os, pty, re, secrets, select, shutil, subprocess, sys, time

if os.geteuid() != 0 or len(sys.argv) != 2 or not os.access(sys.argv[1], os.X_OK):
    sys.exit(f"usage (as root): {sys.argv[0]} path/to/sudo")
if subprocess.run(["systemd-detect-virt", "--quiet", "--vm"]).returncode != 0:
    sys.exit("refusing to run outside a VM")

S = "/usr/local/libexec/sudo-grant-test"
C = "/etc/sudo-rs-grant-test"
U = "grant-test"
pw = secrets.token_hex(12)
run = lambda *a, **k: subprocess.run(a, check=True, **k)
if (
    os.path.exists(C)
    or os.path.exists(S)
    or subprocess.run(["id", U], capture_output=True).returncode == 0
):
    sys.exit(f"leftovers from an earlier run: {C}, {S}, user {U}")
failed = 0
run("useradd", "-m", "-s", "/bin/bash", U)


class Term:
    def __init__(s, *cmd):
        s.pid, s.fd = pty.fork()
        if s.pid == 0:
            os.execvp(cmd[0], cmd)
        s.do("PS1=; stty -echo; true", 2)

    def do(s, cmd, t=5, then=None):
        os.write(s.fd, (cmd + '; echo "<e""nd>"\n').encode())
        out = ""
        end = time.time() + t
        while time.time() < end and "<end>" not in out:
            if select.select([s.fd], [], [], 0.2)[0]:
                out += os.read(s.fd, 4096).decode(errors="replace")
            if then and "assword" in out:
                os.write(s.fd, (then + "\n").encode())
                then = None
        return out

    def root(s):
        return bool(re.search(r"uid=0\(", s.do(f"{S} -n id")))


try:
    run("chpasswd", input=f"{U}:{pw}\n".encode())
    run("install", "-D", "-m", "4755", sys.argv[1], S)
    os.mkdir(C, 0o755)
    open(C + "/sudoers", "w").write(f"{U} ALL=(ALL) ALL\nDefaults:{U} grant_timeout=5\n")
    os.chmod(C + "/sudoers", 0o440)
    run(
        "runuser",
        "-u",
        U,
        "--",
        "sh",
        "-c",
        'mkdir -m700 ~/.ssh; ssh-keygen -qt ed25519 -N "" -f ~/.ssh/k; cp ~/.ssh/k.pub ~/.ssh/authorized_keys',
    )
    login = ("runuser", "-l", U)
    ssh = (
        "runuser",
        "-u",
        U,
        "--",
        "ssh",
        "-tt",
        "-i",
        f"/home/{U}/.ssh/k",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        f"{U}@127.0.0.1",
    )
    A, B, H = Term(*login), Term(*login), Term(*ssh)
    T = {"A": A, "B (already open)": B, "SSH (already open)": H}

    def check(when, want):
        global failed
        for name, term in T.items():
            ok = term.root() == want
            failed += not ok
            print(
                "ok   " if ok else "FAIL ",
                f"{when}: {name} {'needs no' if want else 'asks for a'} password",
            )

    check("before a grant", False)
    A.do(f"{S} --grant 60s", 8, then=pw)
    T["C (opened later)"] = Term(*login)
    check("after a grant in A", True)
    B.do(f"{S} -K")
    check("after sudo -K in B", False)
    A.do(f"{S} --grant 6s", 8, then=pw)
    check("after a 6 second grant in A", True)
    time.sleep(6.5)
    check("after it ended", False)
finally:
    uid = subprocess.run(["id", "-u", U], capture_output=True, text=True).stdout.strip()
    subprocess.run(["pkill", "-KILL", "-u", U])
    time.sleep(1)
    subprocess.run(["userdel", "-r", U], stderr=subprocess.DEVNULL)
    shutil.rmtree(C, True)
    for f in (S, f"/run/sudo-rs/ts/{uid}"):
        if os.path.exists(f):
            os.remove(f)
print("all checks passed" if not failed else f"{failed} checks failed")
sys.exit(failed > 0)
