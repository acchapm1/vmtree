# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

VMTREE turns an Ubuntu host (22.04/24.04/26.04) into a server where `ssh <user>-<name>.example.com` creates and connects to an ephemeral LXD/Incus container (or QEMU VM). It is ~600 lines of Bash with no build step. The scripts only work when the repo lives at `/vmtree` on the host and run as root there; nothing can be run meaningfully from a dev checkout except linting.

## This checkout

This is a working copy of upstream `kkovacs/vmtree` (git remote `upstream`), ported to also run on Fedora Server with Incus, reached over Tailscale, with per-VM HTTPS optional (`HTTPS=no`) and tests moved off DigitalOcean into a nested VM. `docs/PLAN.md` holds the decisions, the server inventory, and the order of work; read it before changing anything. Other documentation (usage, server administration, troubleshooting, test status) is in `docs/`; keep it there, with `README.md` and this file the only Markdown at the root.

Fedora differences, all in `install.sh` behind `[[ "$ID" == "fedora" ]]`: packages come from `dnf` (Incus only, no LXD, no ZFS); root gets a subuid/subgid range; host DNS for `<vm>.incus` comes from the `templates/BRIDGE.service` unit (`resolvectl`) instead of systemd-networkd; the bridge goes into firewalld's `trusted` zone; and `HTTPS=no` is mandatory (Caddy is not ported).

## Commands

```bash
# Lint (no CI or lint config exists; shellcheck is the only static check)
shellcheck *.sh test/run-tests.sh

# Integration tests: (re)creates a throwaway Incus VM on $SERVER, rsyncs the repo to /vmtree in it, runs install.sh
# Requires: ssh access to $SERVER with working "sudo incus" there, GNU timeout, an SSH keypair at test/id_ed25519 (gitignored)
SERVER=darth test/run-tests.sh                                 # full run: setup + all tests (Fedora, Incus)
SERVER=darth OS=26 TECH=lxd test/run-tests.sh                  # Ubuntu matrix cell (OS: fedora|24|26, TECH: lxd|incus)
SERVER=darth VM=1 MEM=8GiB test/run-tests.sh                   # exercise QEMU VMs instead of containers (nested KVM)
SERVER=darth test/run-tests.sh test_create_vm test_vm_ping     # named tests only; skips setup, reuses the test VM
```

Test notes:
- A full run **deletes and recreates** the VM named `$TESTVM` (default `vmtreetest`) on `$SERVER`; it is never auto-deleted afterwards. The name must stay one word: `$SERVER` may run vmtree itself, whose `cron-stop.sh` deletes hyphenated instances nightly.
- The test VM is reached with `ssh -J $SERVER` at its Incus bridge address. `DOMAIN` is the placeholder `vmtree.test`; nothing resolves it.
- Named-test runs skip `setup`, so the test VM must already be installed. Many tests depend on state left by earlier ones (`my-test1` from `test_create_vm`, the `my-web1` HTTP server from `test_caddy_proxy`); `test_nokill` must run last because `cron-stop.sh` hits all `my-*` VMs.
- `setup` copies the test pubkey to `keys/my`, which is why test VMs are all named `my-*`.
- With `HTTPS=no` (always on Fedora) the `test_caddy_*` tests are skipped. With HTTPS on, they run `curl` inside the test VM, since only `$SERVER` can reach it.
- The Fedora test image has SELinux disabled, unlike a real Fedora Server; `setup` installs firewalld to at least cover that.
- `incus launch` reads instance config from stdin when it is not a terminal; over ssh, give it `</dev/null` or a config, or it hangs.

## Architecture

### Request flow (the core idea)

1. Wildcard DNS points `*.DOMAIN` at the host. The client's `.ssh/config` uses `ProxyCommand ssh vmtree@DOMAIN "%h"`.
2. `install.sh` writes one `authorized_keys` line per pubkey in `keys/<username>`: `restrict,command="/vmtree/vmtree-vm.sh <username>" <key>`. The filename in `keys/` is the identity; the forced command is the entire security boundary for the `vmtree` jump user.
3. `vmtree-vm.sh` gets the username as `$1` and the requested hostname from `$SSH_ORIGINAL_COMMAND` (deliberately from the environment, never the command line). It validates the name against `^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$`, creates the instance if missing (`init` + `/persist` disk device + cloud-init user-data), starts it, waits for port 22 and for `/run/nologin` to disappear, then `nc`s stdio to the instance's sshd.
4. Because stdout is the SSH transport to the VM, **everything `vmtree-vm.sh` prints must go to stderr** (`>&2`).

### VM name grammar

`<user>-<vmname>[-<image>[-vm<N>]]`, split on `-`:
- `user` must equal the caller's key name, or `demo` (shared: all keys are installed, disk is `disks/demo`). The ownership check only applies when creating; connecting to an existing VM relies on the VM's own `authorized_keys`.
- `image` is a key in the `images` associative array in `vmtree-vm.sh` (differs per tool; default `$DEFAULTIMAGE` or `ubuntu2604`).
- `vm<N>` switches to a QEMU VM with N GiB RAM (single digit only).
- A one-word name is never created, only connected to (made via `$TOOL rename`); such VMs are also exempt from the nightly `cron-stop.sh`, which only considers names containing `-`.

### LXD vs Incus abstraction

Every script does `source .env; source detect.sh`. `detect.sh` sets `TOOL` (`lxc`|`incus`), `TOOLADMIN`, `TOOLGROUP`, `LOCALDOMAIN` (`lxd`|`incus`), preferring Incus when both are present. Always use these variables instead of hardcoding a tool; where the CLIs diverge (snapshot syntax, image remotes, daemon restart), branch with `case "$TOOL"`. `LOCALDOMAIN` is the DNS suffix under which the host resolves instances (`<vm>.lxd`), set up via the systemd-resolved bridge config that `install.sh` templates.

### Marker files and cron

In-VM control is done by touching files in `/`, polled from root's crontab (installed by `install.sh`) using `$TOOL file pull`:
- `/killme` → `cron-killme.sh` deletes the VM (every minute)
- `/snapshotme` → `cron-snapshotme.sh` snapshots, then removes the marker (every minute)
- `/nopassword` → `cron-nopassword.sh` rebuilds `/etc/caddy/nopasswd-hosts` (a JSON array) and, if it changed, PATCHes it into the running Caddy config through the admin API on `127.0.0.1:2019`
- `/nokill` → `cron-stop.sh` (04:30) deletes every hyphenated VM lacking it; with it, personal VMs are stopped and `demo-*` VMs keep running

The every-minute scripts take a non-blocking `flock` on `/run/vmtree-*.lock`; keep that when adding new ones.

### Caddy coupling

`templates/Caddyfile` serves `*.DOMAIN`, proxying to `<first-label>.$LOCALDOMAIN:$FORWARD_PORT` with basicauth on everything except hosts in a `not host` matcher. That matcher is seeded with `placeholder-httpnoauth.DOMAIN`, and `cron-nopassword.sh` locates the route to patch by searching the live JSON config for that placeholder string, so the placeholder and the matcher's shape in the template must stay in sync with the `jq` path in the cron script. `cron-renew.sh` restarts Caddy (losing the patched state) and blanks `nopasswd-hosts` to force a re-apply. An optional gitignored `templates/Caddyfile.local` is appended to the generated Caddyfile.

### install.sh and templates

`install.sh` is idempotent and is re-run to apply changes (new keys, `.env` edits); `test_idempotent` asserts a re-run doesn't reboot existing VMs. `--skip-install` only runs checks and generates `.env`. It rebuilds the `vmtree` user's `authorized_keys` from scratch on each run and creates `/vmtree/disks/<user>` owned by uid 1001000 (the container's `user` after idmap shift; QEMU VMs set `uid: 1001000` in cloud-init to match).

`lib.sh` provides `_lineinfile`, `_blockinfile`, `_cp`, and `_template`. `_template` renders files in `templates/` by `eval`-ing them as a heredoc, so templates are live Bash: `${VAR}` and `$(command)` expand using whatever variables are in scope in the calling script (e.g. `templates/env` curls ip.me, `templates/Caddyfile` runs `caddy hash-password`). Literal `$` or backslashes in a template need escaping.

Config lives in `/vmtree/.env` (gitignored, generated from `templates/env`): `DOMAIN`, `AUTHUSER`/`AUTHPASS`, `ACME_DNS` (`selfsigned` skips acme.sh and uses Caddy's internal CA), and optional `ZFS_DISK`, `FORWARD_PORT` (default 8080), `SNAPSHOT_EXPIRY`, `DEFAULTIMAGE`.

## Conventions

- Tabs for indentation in shell scripts (`.editorconfig`). The cloud-init heredoc in `vmtree-vm.sh` is YAML and must stay space-indented at column 0.
- `XXX` comments mark workarounds for upstream bugs (with issue links); read them before "simplifying" the surrounding code.
- The author intentionally avoids configurability ("not making anything configurable unless absolutely needed"), e.g. the hardcoded `/vmtree` path. Don't add options speculatively.
