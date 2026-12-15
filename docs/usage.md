# Using vmtree

This assumes the server is installed and your `.ssh/config` has the blocks from [server-admin.md](server-admin.md).

## Create or enter a VM

```bash
ssh alan-webapp.darthvm
```

If `alan-webapp` does not exist, it is created and you land in it as `user`, with passwordless `sudo`. If it exists, you are connected to it (it is started first if it was stopped). The first use of a guest image downloads it, which can take a few minutes; later VMs from that image start in seconds.

## VM names

```
<prefix>-<name>[-<image>[-vm<N>]].darthvm
```

| Part | Meaning |
|---|---|
| `prefix` | The name of your key file in `/vmtree/keys/` on the server, or `demo`. You can only create VMs under your own prefix and under `demo`. |
| `name` | Letters and digits only. It cannot contain a hyphen, because the hyphen separates the parts. |
| `image` | Optional guest OS, from the table below. Only needed when creating; afterwards `ssh alan-webapp.darthvm` is enough. |
| `vm<N>` | Optional. Makes a QEMU virtual machine with N GiB of RAM (one digit) instead of a container. |

Everything after the first dot is ignored by the server, so the suffix (`darthvm` here) is whatever your `.ssh/config` matches on.

Examples:

```bash
ssh alan-webapp.darthvm               # Ubuntu 26.04 container
ssh asu-slurmtest-rocky8.darthvm      # Rocky 8 container under the asu prefix
ssh alan-k8s-ubuntu2404-vm8.darthvm   # QEMU VM, 8 GiB RAM
ssh demo-pairing.darthvm              # shared: every key on the server can log in
```

## Guest images

| Key | Guest OS | Status on a Fedora 45 host with Incus (containers) |
|---|---|---|
| `ubuntu2604` (default), `ubuntu2404` | Ubuntu 26.04, 24.04 | tested |
| `rocky8`, `rocky9`, `rocky10` | Rocky Linux 8, 9, 10 | tested |
| `alma9`, `alma10` | AlmaLinux 9, 10 | tested |
| `fedora45` | Fedora 45 (generic cloud image, not the Server edition) | tested |
| `ubuntu2204`, `debian11`, `debian12`, `debian13` | older Ubuntu, Debian | not tested |
| `alma8`, `centos9`, `centos10`, `oracle8`, `oracle9`, `oracle10` | other RHEL-family | not tested |
| `suse`, `suse16` | openSUSE Tumbleweed, Leap 16.1 | not tested |

"Tested" means a new container accepted the SSH key and had passwordless sudo, a writable `/persist`, and internet access. The `-vm<N>` form has only been tested with Ubuntu guests.

## Prefixes

Each key file on the server is a separate identity. With two keys, `alan` and `asu`:

- `alan-*` and `asu-*` VMs are created with different SSH keys.
- Each prefix has its own persistent directory.
- The `asu` key is refused if it asks to create an `alan-*` VM, and the other way round.

`demo-*` VMs are shared between all keys and have their own persistent directory.

## Persistent storage

VMs are disposable; `/persist` is not. It is one directory per prefix, mounted into every VM of that prefix, including several at once. `~/data` is a symlink to it.

| Where | Path |
|---|---|
| Inside a VM | `/persist`, or `~/data` |
| On the server | `/vmtree/disks/<prefix>` (files are owned by uid 1001000, the container's `user`) |

To copy files from your own machine, go through any VM of that prefix:

```bash
scp report.pdf alan-webapp.darthvm:data/
rsync -av ./project/ alan-webapp.darthvm:data/project/
```

If `/persist/autoexec.sh` exists and is executable, it runs as `user` at the end of a new VM's first boot. Use it to install your dotfiles or tools; test `$HOSTNAME` in it to treat VMs differently.

## Cleanup and control files

Control is done by creating files in `/` inside the VM:

| Command in the VM | Effect |
|---|---|
| `sudo touch /killme` | The VM is deleted within a minute. |
| `sudo touch /nokill` | The VM survives the nightly cleanup. Personal VMs are still stopped each night and start again on the next `ssh`; `demo-*` VMs keep running. |
| `sudo touch /snapshotme` | A snapshot is taken within a minute. Restoring one needs access to the server. |

**Every night at 04:30, every VM without `/nokill` is deleted.** Keep your work in `/persist`.

## Listing VMs

Each connection prints your prefix's VMs before logging you in. For all of them, on the server:

```bash
ssh darth sudo incus list -c nst4,image.release,ml
```

An alias makes this convenient, for example `alias vmls='ssh darth sudo incus list -c nst4,image.release,ml'`. The nightly cleanup also writes a snapshot of the list to `/vmtree/log/state-YYYYMMDD.txt`.

## Reaching a web app in a VM

There is no HTTPS proxy in this setup (`HTTPS=no`). Forward a port instead:

```bash
ssh -L 8080:localhost:8080 alan-webapp.darthvm
```

Then open `http://localhost:8080` on your own machine.

## Limits

- Non-root `ping` fails in containers (root `ping` works).
- Containers cannot do everything a real VM can (mounting filesystems, some kernel settings). Use the `-vm<N>` form when you hit that.
