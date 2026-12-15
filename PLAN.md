# PLAN: vmtree on Fedora Server, reached over Tailscale, no DigitalOcean

## Decisions made

- **Backend**: stay with LXD/Incus. On Fedora that means Incus (packaged in Fedora's repos; LXD would need snapd).
- **Hosts**: support both Ubuntu and Fedora, branching on `$ID` from `/etc/os-release` in `install.sh`, so upstream fixes still merge.
- **No per-VM HTTPS**: Caddy, wildcard DNS and certificates are not needed. SSH (and SSH port forwarding) is the only way in.
- **Tests**: run against a throwaway nested VM on the Fedora server, not the server itself and not DigitalOcean.

## Verdict

Small to moderate. `vmtree-vm.sh` and the marker-file cron scripts are distro-neutral and already work with Incus. Dropping HTTPS removes the hardest Tailscale problem (no wildcard DNS or certs). What remains:

| Area | Size | Why |
|---|---|---|
| `install.sh` Fedora branch | medium (~80 lines) | apt/snap/adduser calls, plus NetworkManager instead of systemd-networkd, firewalld, no ZFS |
| Making Caddy/HTTPS optional | small | one switch; skip a block in `install.sh`, two crontab lines, two message lines |
| Tailscale | tiny | SSH through `ProxyCommand` needs no DNS; one default in `templates/env` |
| Test harness | medium | replace the `doctl` droplet lifecycle with a nested VM; drop the Caddy tests |

Items marked **(verify)** are things I believe are true but have not checked on the server.

## Part 1: Fedora host support (`install.sh`)

1. **OS check**: accept `ID=fedora` alongside the Ubuntu versions (minimum version where `incus` is in the main repos, 41+ **(verify)**).
2. **Packages**: `dnf install -y incus cronie nmap-ncat jq curl git rsync ...`. `nmap-ncat` provides the `nc` that `vmtree-vm.sh` uses for the final hop. No snap, no `zfsutils-linux`, no Caddy repo.
3. **QEMU for `-vmN` names**: `qemu-kvm` + `edk2-ovmf` (on aarch64: `edk2-aarch64`) **(verify the exact set Incus wants on Fedora)**.
4. **Incus prerequisites Fedora does not set up**: `systemctl enable --now incus.socket`, and `root:1000000:1000000000` in `/etc/subuid` and `/etc/subgid`. The second also matters for `/persist`: the disks are chowned to uid `1001000`, which assumes the idmap base is 1000000.
5. **vmtree user**: `useradd -m -G incus-admin vmtree` instead of Debian's `adduser --disabled-password --gecos`.
6. **Host DNS for `<vm>.incus`** (the main structural difference): Fedora Server uses NetworkManager, so `templates/BRIDGE.network` + `networkctl reload` does nothing. On Fedora, install a small systemd unit bound to the bridge device that runs `resolvectl dns incusbr0 $DNSIP` and `resolvectl domain incusbr0 '~incus'` (the approach in the Incus docs). Without it, `vmtree-vm.sh` cannot reach `/dev/tcp/$VM.incus/22`.
7. **firewalld**: `firewall-cmd --permanent --zone=trusted --change-interface=incusbr0`, otherwise guests get no DHCP or DNS.
8. **Storage**: no ZFS on Fedora without an out-of-tree kernel module. Default to `incus admin init --auto` (dir backend); use btrfs when a disk is given (`--storage-backend btrfs --storage-create-device`), which keeps snapshots cheap so `SNAPSHOT_EXPIRY` and `/snapshotme` stay useful. `/vmtree/disks` is a plain directory on Fedora. Keep `ZFS_DISK` for Ubuntu and add one variable (e.g. `BTRFS_DISK`) for Fedora.
9. **SELinux (enforcing)**: sshd running the forced command `/vmtree/vmtree-vm.sh` and root cron jobs should work with default labels **(verify)**; if not, `semanage fcontext` + `restorecon` on `/vmtree`. With Caddy gone this is a much smaller risk than before.

Unchanged: guest images (from the `images:` remote), the cloud-init block, `detect.sh`, `lib.sh`, `cron-killme.sh`, `cron-snapshotme.sh`, `cron-stop.sh`.

## Part 2: Making HTTPS optional

Add one `.env` switch (e.g. `HTTPS=no`); default stays on so Ubuntu/upstream behaviour is unchanged. When off:

- `install.sh` skips the Caddy repo/package, the acme.sh block, the Caddyfile template and `systemctl reload-or-restart caddy`, and leaves `cron-nopassword.sh` and `cron-renew.sh` out of the crontab.
- `vmtree-vm.sh` skips the "This VM's port ... is on https://" line; the guest `/etc/motd` drops the `/nopassword` hint.
- `AUTHUSER`, `AUTHPASS`, `ACME_DNS`, `FORWARD_PORT` are ignored.

To reach a web app in a VM: `ssh -L 8080:localhost:8080 my-foo.<domain>` (already covered by `test_vm_forwarding`).

## Part 3: Tailscale

SSH needs no DNS: with `ProxyCommand` the client never resolves the VM hostname, it only passes it as `%h`, and `vmtree-vm.sh` strips everything after the first dot. So set `DOMAIN` to the server's own MagicDNS name and the snippet `install.sh` already prints works as is:

```
Host *.fedora.example-tailnet.ts.net
        User user
        ProxyCommand ssh vmtree@fedora.example-tailnet.ts.net "%h"
        UserKnownHostsFile /dev/null
        StrictHostKeyChecking no
        ForwardAgent yes
```

Then `ssh my-foo.fedora.example-tailnet.ts.net`.

- **`templates/env`**: when `tailscale` is present, default `DOMAIN` to the node's MagicDNS name (`tailscale status --json | jq -r .Self.DNSName`, minus the trailing dot) instead of `ip.me` + `nip.io`.
- **Tailnet-only exposure**: optionally restrict sshd to `tailscale0` in firewalld. Nothing else listens.
- **Tailscale SSH must not front the jump user.** If the server runs `tailscale up --ssh`, tailscaled answers port 22 on the tailnet IP itself and never reads `authorized_keys`, so the `restrict,command=...` forced command (vmtree's whole security boundary) is bypassed and `vmtree@host` becomes a normal login. Either don't enable Tailscale SSH on this host, or exclude the `vmtree` user in the tailnet SSH ACL. `test_force_command` and `test_invalid_vm_names` catch this.
- `keys/<username>` stays as the identity mechanism.

## Part 4: Tests in a nested VM

Replace the droplet with an Incus VM on the Fedora server (this means Incus is installed on the real server too, but only to host the test VM):

1. **Lifecycle**: `incus delete -f vmtree-test; incus launch images:fedora/<N>/cloud vmtree-test --vm -c limits.memory=4GiB` gives the same clean slate as a droplet rebuild. Swapping the image for `images:ubuntu/noble/cloud` covers the Ubuntu side, replacing the `OS=` matrix.
2. **Reaching it**: `ProxyJump` through the server over Tailscale (no extra tailnet node or auth key). `get_ip`/`get_id`/`doctl` are replaced by `SERVER=<tailscale name>` and the VM's bridge address.
3. **Inside the test VM**: vmtree's containers need no nested virtualization. Only `test_vm_machine` and `VM=1` runs do (check `/sys/module/kvm_*/parameters/nested` on the server).
4. **Test changes**:
   - drop `test_caddy_*` and the "wait for Caddy" step when `HTTPS=no`;
   - `test_no_host_forwarding` uses Caddy's admin port as its target, so point it at another localhost-only listener;
   - `test_cron` checks only the installed jobs;
   - `test_storage_pool`/`test_snapshotme` must pass on dir or btrfs;
   - `VM_SUFFIX` must use a valid image key rather than `ubuntu${OS}04` derived from the host OS.
5. **`.env` for tests**: `DOMAIN` can be any placeholder (e.g. `vmtree.test`), since nothing resolves it.

## Order of work

1. **Done.** Inventory the server: Fedora version, arch, `getenforce`, firewalld state, root filesystem, whether Docker is installed (its firewall rules conflict with the Incus bridge), whether Tailscale SSH is on, nested KVM.
2. **Done.** Install Incus on the server by hand, launch the test VM, confirm ProxyJump access.
3. **Done.** Port `install.sh` (Parts 1 and 2) and iterate inside the test VM.
4. **Done (2026-12-15).** Port the test harness (Part 4) and get it green on Fedora, then on an Ubuntu test VM to confirm nothing regressed.
5. **Done (2026-12-14).** Install on the real server with `DOMAIN` set to its MagicDNS name; settle the Tailscale SSH question.
6. **Done.** Update README and CLAUDE.md.

## Server inventory (2026-12-14)

The server is `darth` (ssh alias `darth`), reachable from the Mac over Tailscale.

| Item | Found | Consequence |
|---|---|---|
| OS | Fedora 45 Server, x86_64, kernel 7.3 | `incus` 6.23 is in the main `fedora` repo |
| SELinux | Enforcing | not yet exercised by tests: the Incus test image has SELinux disabled |
| firewalld | active, zone `FedoraServer` on `enp3s0` | `incusbr0` must go in the `trusted` zone (done on the server; `install.sh` does it too) |
| Docker | not installed | no conflict with the Incus bridge |
| Tailscale SSH | off (`RunSSH: false`) | the forced command stays the security boundary; keep it off |
| Nested KVM | `Y`, `/dev/kvm` present | `-vmN` names and `VM=1` test runs work in the nested test VM |
| Storage | one xfs root LV, 663G free, no free VG space, no spare disk | `dir` backend; no btrfs/ZFS pool |
| `/etc/subuid`, `/etc/subgid` | no `root` entry | added `root:1000000:1000000000` |
| Network | NetworkManager + systemd-resolved | host DNS for `*.incus` via the `resolvectl` unit, not systemd-networkd |
| Already present | `qemu-kvm`, `edk2-ovmf`, `nmap-ncat`, `jq`, `cronie`, `rsync` | |

Done on the server by hand so far: `dnf install incus`, the subuid/subgid lines, `systemctl enable --now incus.socket`, `incus admin init --auto`, `incusbr0` into firewalld's `trusted` zone, and the `vmtree-test` VM. vmtree was then installed with `install.sh` (one key in `keys/`, `DOMAIN` set to its MagicDNS name, `HTTPS=no`); no SELinux denials.

Notes for step 5:

- `dnf` on the server asks to import a signing key for the third-party `rex` repo. `install.sh` runs `dnf install -y`, which would accept it; import or decline that key first.
- `BTRFS_DISK` (Part 1, item 8) is not implemented: the server has no spare disk, so nothing would use it.
