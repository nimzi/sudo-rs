# Timed grants: `sudo --grant`

> This feature exists only in this fork. It is not part of sudo-rs, has not been reviewed by the
> sudo-rs team, and has not been audited. See [Status](#status).

```console
$ sudo --grant 15m
[sudo: authenticate] Password:
No password is needed in any of your sessions for 900 seconds. Use 'sudo -K' to end this sooner.
```

For the next 15 minutes, `sudo` doesn't ask this user for a password in any terminal, script or
background process. After that it does again.

## Why

Some work needs many `sudo` commands from processes that have no terminal to type a password in:
build scripts, automation, coding agents. The usual fix is this line in `/etc/sudoers`:

```
alice ALL=(ALL) NOPASSWD: ALL
```

It is convenient, and tends to stay there forever. From then on, any program running as `alice`
can become root at any time. We wanted the convenience for a few minutes, with an end that can't
be forgotten.

sudo-rs remembers a password per terminal (or per parent process), so typing it in one terminal
doesn't help a process elsewhere.

## Why not `NOTAFTER`

Original sudo can put an end time in a rule:

```
alice ALL=(ALL) NOTAFTER=20261227080000Z NOPASSWD: ALL
```

sudo-rs rejects this. Our first plan was to add it, but the approach has weaknesses:

- **It trusts the calendar clock.** That clock can be set, by an administrator or by whatever
  the machine gets its time from. Set it back, and an expired rule is valid again. A sudo-rs
  maintainer raised this concern about `NOTBEFORE`/`NOTAFTER` in
  [issue #1582](https://github.com/trifectatechfoundation/sudo-rs/issues/1582).
- **It involves time zones.** In original sudo, a user could stretch a rule by almost 25 hours
  through the `TZ` variable, if its end time was written without a `Z`
  ([CVE-2026-96512](https://ubuntu.com/security/CVE-2026-96512)).
- **It means editing `/etc/sudoers`** for every temporary grant. A mistake there can lock you out,
  and old rules pile up.

What we needed was not "until 3 o'clock" but "for 15 minutes". That needs a stopwatch, not a
calendar.

## How it works

sudo-rs already has a stopwatch. It remembers passwords using `CLOCK_BOOTTIME`, the time since the
system started. That clock can't be set, and it keeps counting while the computer sleeps.

`sudo --grant` asks for the password, then adds one record to the user's existing file in
`/run/sudo-rs/ts`, which only root can write:

| Field | Value |
|---|---|
| Scope | `Grant`, with the ID of the current boot |
| User | whose password was entered |
| Time | when the grant **ends**, on the `CLOCK_BOOTTIME` clock |
| Enabled | yes or no |

When a password would be needed, sudo first looks for a grant that has not ended. Policy is checked
before that, as always: a grant replaces typing the password, and never allows a command that
`sudoers` doesn't.

## Design decisions

| Decision | Reason |
|---|---|
| **Off by default.** `grant_timeout` in `sudoers` enables it and sets the longest duration | Someone who doesn't use this isn't affected by it |
| **Creating a grant always asks for the password**, even during a grant or with a `NOPASSWD` rule | Otherwise any process could renew it forever |
| **The end is fixed.** Using sudo doesn't extend it | The normal password memory restarts its countdown on each use, so a background process could keep it alive |
| **Tied to the current boot** | The clock restarts at boot. `/run` is normally cleared too, but the design doesn't rely on that |
| **The limit is checked on every use**, not only on creation | Lowering `grant_timeout`, or removing it, affects existing grants at once |
| **Never more than 24 hours**, whatever `grant_timeout` says | A typing mistake shouldn't create a near-permanent grant |
| **Too long is an error**, not silently shortened | You should know what you got |
| **The unit is required** (`90s`, `15m`, `1h`) | `15` is seconds to some people and minutes to others |
| **`sudo -k` and `sudo -K` both end it** | Someone who asks to be prompted again should be |
| **Any error means "no grant"** | The worst outcome is a password prompt |
| **Linux only** | It needs the boot ID. On other systems, `--grant` fails |

## Setting it up

With `visudo`:

```
Defaults:alice  grant_timeout=60
```

The value is in minutes. `alice` still needs a normal rule that allows her to use sudo, **without
`NOPASSWD`**; with it, sudo never asks and a grant adds nothing.

To always ask for certain commands:

```
Defaults!/usr/bin/passwd  grant_timeout=0
```

Other versions of sudo don't know this setting. If one is installed next to this fork, put the
setting in `/etc/sudoers-rs`; sudo-rs uses that file instead of `/etc/sudoers` if it exists. A
packaged sudo-rs also reads it, however.

| Command | Effect |
|---|---|
| `sudo --grant 15m` | Start, or replace the current grant |
| `sudo -K` or `sudo -k` | End it |
| `sudo -k command` | Ask for the password this time, and keep the grant |

Creating a grant is logged as `alice : GRANT=900s`. Commands are logged as usual.

## What it does not protect against

- **During a grant, every process running as that user can become root**, including malware. It can
  also install something that lasts longer than the grant. The time limit makes the window smaller;
  it doesn't make it safe. Keep grants short and end them when you're done.
- **Root can do anything**, including editing the record.
- **Commands that are already running continue.** A shell started with `sudo -s` stays root.
- **The end of a grant doesn't end the normal password memory.** If you typed your password in a
  terminal in the last `timestamp_timeout` minutes, that terminal still won't ask.

## Alternatives considered

| Idea | Why not |
|---|---|
| `NOTBEFORE`/`NOTAFTER` | See above |
| A script that adds a `NOPASSWD` rule, and a timer that removes it | If the timer fails, access stays open |
| `timestamp_type=global`, as in original sudo | Every `sudo` would open all sessions, with a countdown that restarts on each use |
| No clock: a grant that lasts while a terminal is open | Easily left open |
| No clock: a grant for a number of commands | Another process can use them up, and scripts vary in how many they need |

## Where the code is

| File | Change |
|---|---|
| `src/system/timestamp.rs` | The `Grant` record; creating and checking it |
| `src/sudo/pipeline.rs` | `run_grant`, and the check before asking for a password |
| `src/sudo/cli/` | The `--grant` option |
| `src/defaults/mod.rs`, `src/sudoers/policy.rs` | The `grant_timeout` setting |
| `src/sudo/mod.rs` | `sudo -k` ends a grant |

A version of sudo-rs without this feature that finds a grant record in the file treats it as
invalid and discards it, so it asks for a password.

## Testing

Tested on 2026-12-27 in an Ubuntu 26.04 virtual machine.

- **Unit tests:** `cargo test`
- **End to end:** `util/test-timed-grant.sh` installs a setuid build under another name, with its
  own configuration and temporary users. It covers policy, use from other sessions, expiry during
  constant use, ending early, and **setting the system clock back and forward by a day**. It changes
  the clock, so it refuses to run outside a virtual machine.

  ```sh
  SUDO_RS_SUDOERS_PATH=/etc/sudo-rs-grant-test cargo build --release --target-dir target/grant-test
  sudo util/test-timed-grant.sh target/grant-test/release/sudo
  ```

- **Reboot, by hand:** we started a 10-hour grant and saved a copy of the record file. Putting the
  copy back after `sudo -K` made the grant work again, so the copy was good. Putting it back after a
  reboot did not, although its end time was still hours away on the new clock.

Not tested: sleep and resume, FreeBSD, and the project's own Docker-based compliance tests.

## Status

- Experimental. Try it in a virtual machine first.
- The code and this document were written largely with an AI assistant. The sudo-rs project
  [doesn't accept such contributions](../CONTRIBUTING.md#use-of-generative-artificial-intelligence),
  so **please don't submit this code there**. The idea could be proposed in its issue tracker.
- Based on sudo-rs 0.2.16 (commit `86f38748`).
