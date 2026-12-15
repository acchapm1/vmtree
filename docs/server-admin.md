# Server administration

Covers a Fedora Server host with Incus, reached over Tailscale, with `HTTPS=no`. For Ubuntu hosts with Caddy and certificates, see the [top-level README](../README.md).

## What the host needs

- Fedora Server (tested on 45, x86_64) with `sudo` access.
- Tailscale, with **Tailscale SSH off**. If the server runs `tailscale up --ssh`, tailscaled answers SSH itself and never reads `authorized_keys`, so the forced command that confines the `vmtree` user is bypassed.
- No Docker on the host: its firewall rules conflict with the Incus bridge.
- Nested KVM only if you want `-vm<N>` QEMU guests.

## Install

The repository must live at `/vmtree`.

```bash
sudo git clone https://github.com/acchapm1/vmtree.git /vmtree
sudo cp ~/mykey.pub /vmtree/keys/alan      # the file name becomes the VM prefix
sudo /vmtree/install.sh
```

Check first whether `dnf` on the host is waiting to import a signing key for a third-party repository: `install.sh` runs `dnf install -y`, which would accept it.

`install.sh` on Fedora:

- installs Incus and the QEMU packages from Fedora's repositories, and enables `incus.socket`, `crond` and `systemd-resolved`;
- adds `root:1000000:1000000000` to `/etc/subuid` and `/etc/subgid`;
- runs `incus admin init --auto` (the `dir` storage backend) if Incus is not initialised;
- creates the `vmtree` user and writes its `authorized_keys`, one forced-command line per key;
- installs `vmtree-dns-incusbr0.service`, which points `systemd-resolved` at the Incus bridge for `*.incus` names;
- puts `incusbr0` in firewalld's `trusted` zone;
- writes `/etc/sysctl.d/99-vmtree.conf`;
- creates `/vmtree/disks/<prefix>` for each key;
- **replaces root's crontab** with the vmtree jobs. Save any existing root cron jobs first.

It generates `/vmtree/.env` on the first run. On Fedora the relevant settings are:

| Setting | Value |
|---|---|
| `DOMAIN` | Defaults to the server's Tailscale MagicDNS name. |
| `HTTPS` | Must be `no` on Fedora (the default there). Caddy is not ported. |
| `DEFAULTIMAGE` | Optional. Guest image when the name does not give one (default `ubuntu2604`). |

`install.sh` is idempotent. Run it again after changing keys or `.env`; it does not restart existing VMs.

## Client `.ssh/config`

On each machine you connect from:

```
Host *.darthvm
        User user
        ProxyCommand ssh -i ~/.ssh/<key> -o IdentitiesOnly=yes -o ControlPath=none vmtree@<server>.<tailnet>.ts.net "%h"
        UserKnownHostsFile /dev/null
        StrictHostKeyChecking no
        ForwardAgent yes
        IdentityFile ~/.ssh/<key>
        IdentitiesOnly yes
```

`darthvm` is not a DNS name. SSH never resolves it: it only matches the `Host` pattern and passes the name to the `ProxyCommand`, and the server discards everything after the first dot.

Host key checking is off for the VMs because each new VM has a new host key. The jump hop to the server itself is still checked against your `known_hosts`.

### More than one prefix

Add one block per key, with the more specific pattern first, since SSH uses the first match:

```
Host asu-*.darthvm
        ...
        ProxyCommand ssh -i ~/.ssh/id_asu -o IdentitiesOnly=yes -o ControlPath=none vmtree@<server>.<tailnet>.ts.net "%h"
        IdentityFile ~/.ssh/id_asu
        IdentitiesOnly yes

Host *.darthvm
        ...
```

Two options matter here:

- `IdentitiesOnly=yes` makes SSH offer only the named key. Without it, an agent may offer another key first, and the server identifies you by whichever key it accepts.
- `ControlPath=none` on the jump hop stops SSH from reusing an open connection to the server. With connection sharing (`ControlMaster auto`) enabled, a request for one prefix otherwise rides on a connection authenticated with the other key, and is treated as that prefix.

## Add a key or a prefix

```bash
# on the server
sudo cp newkey.pub /vmtree/keys/<prefix>
sudo /vmtree/install.sh
```

The file name is the prefix and must be letters and digits only. A file may hold several public keys, one per line; all of them then act as that prefix. To remove access, delete the file and run `install.sh` again. Existing VMs keep the keys they were created with.

## Update the server

Pull or copy the new scripts into `/vmtree`. Changes to `vmtree-vm.sh` and the `cron-*.sh` scripts take effect immediately. Run `sudo /vmtree/install.sh` after changes to `install.sh`, `templates/` or `.env`.

## Where things are on the server

| Path | Content |
|---|---|
| `/vmtree/keys/<prefix>` | Public keys; the file name is the identity |
| `/vmtree/disks/<prefix>` | That prefix's `/persist` |
| `/vmtree/.env` | Configuration |
| `/vmtree/log/state-YYYYMMDD.txt` | Instance list, memory and disk use, and what the nightly cleanup deleted |
| `/home/vmtree/.ssh/authorized_keys` | Rebuilt by `install.sh`; do not edit by hand |
| root's crontab | The cleanup, `/killme` and `/snapshotme` jobs |

## Useful commands

```bash
sudo incus list -c nst4,image.release,ml       # all instances
sudo incus delete -f <instance>                # delete one now
sudo incus rename demo-git git                 # one-word names are never cleaned up at night
sudo incus operation list                      # running operations, such as image downloads
sudo incus image list                          # cached guest images
sudo ausearch -m avc -ts recent                # SELinux denials
systemctl status vmtree-dns-incusbr0.service   # host DNS for *.incus
```

## Security notes

- The forced command in `authorized_keys` is the whole boundary for the `vmtree` user. `ssh vmtree@<server> id` must be refused.
- Ownership is checked only when a VM is created. Connecting to an existing VM relies on that VM's own `authorized_keys`.
- VMs on the same server can reach each other over the bridge.
- sshd on the server still listens on all interfaces. Restricting it to the tailnet in firewalld is optional and not done by `install.sh`.
