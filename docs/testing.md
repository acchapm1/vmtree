# Testing

## Lint

```bash
shellcheck *.sh test/run-tests.sh
```

There is no CI. The remaining warnings (SC2034, SC2046, SC2062, SC2087, SC2337) are in upstream code or intentional.

## Integration tests

`test/run-tests.sh` creates a throwaway Incus VM on a server you can `ssh` to, copies the repository to `/vmtree` inside it, runs `install.sh`, and then exercises vmtree from your machine through `ssh -J`.

Requirements: `ssh $SERVER` with working `sudo incus` there, GNU `timeout`, Bash 4 or later on the client (macOS: Homebrew's), and a key pair at `test/id_ed25519` (gitignored).

```bash
SERVER=darth test/run-tests.sh                               # Fedora test VM, Incus, HTTPS off
SERVER=darth OS=26 TECH=lxd test/run-tests.sh                # Ubuntu 26.04 test VM, LXD, Caddy
SERVER=darth VM=1 MEM=8GiB test/run-tests.sh                 # QEMU guests (needs nested KVM)
SERVER=darth test/run-tests.sh test_create_vm test_vm_ping   # named tests only, reusing the test VM
```

| Variable | Default | Meaning |
|---|---|---|
| `SERVER` | required | Host that runs the test VM |
| `OS` | `fedora` | `fedora`, `24` or `26` |
| `TECH` | `incus` | `incus` or `lxd` (LXD on Ubuntu only) |
| `TESTVM` | `vmtreetest` | Name of the test VM |
| `MEM` | `4GiB` | Its memory |
| `VM` | unset | `1` makes the tests create QEMU guests |

Things to know:

- A full run **deletes and recreates** `$TESTVM`, and leaves it running afterwards. Remove it with `ssh $SERVER sudo incus delete -f vmtreetest`.
- Keep `$TESTVM` one word. If the server runs vmtree itself, its nightly cleanup deletes instances with a hyphen in the name.
- Named-test runs skip setup and depend on state left by earlier tests; `test_nokill` must run last.
- With `HTTPS=no` the `test_caddy_*` tests are skipped.
- The Fedora test image has SELinux disabled, so the suite does not cover SELinux.
- On a laptop, run it under `caffeinate -i` so sleep does not stall the SSH sessions.

## What has been tested

As of 2026-12-15.

| Check | Result |
|---|---|
| Fedora 45 test VM, Incus, `HTTPS=no` | All 16 tests passed, across several partial runs rather than one clean run |
| Ubuntu 26.04 test VM, LXD, ZFS, Caddy | Setup and all 19 tests passed, across partial runs |
| Real Fedora 45 Server, SELinux enforcing | Install succeeded with no SELinux denials. By hand: VM create and login, guest internet access, `/persist` kept after VM deletion, `ssh -L`, refusal of `ssh vmtree@server id`, `/killme`, the 04:30 cleanup |
| Guest images on that server (new container: key login, sudo, `/persist`, tools, internet) | `ubuntu2604`, `ubuntu2404`, `rocky8`, `rocky9`, `rocky10`, `alma9`, `alma10`, `fedora45` passed |
| Two prefixes with separate keys | Separate `/persist` directories; cross-prefix creation refused |
| `~/data` link, with the fix from pull request 4 | Present at first login on Ubuntu and Rocky 9 |

Not tested:

- Ubuntu 24.04 as host, Ubuntu with Incus, and `VM=1` runs.
- Guests `alma8`, CentOS, Oracle, Debian, openSUSE, and `-vm<N>` for anything but Ubuntu.
- The integration suite has not been rerun since the guest package lists and the `~/data` link changed; those changes were checked by hand on the real server only.
- `BTRFS_DISK` from the plan is not implemented.
