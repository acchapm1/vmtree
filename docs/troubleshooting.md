# Troubleshooting

Problems met while porting and using vmtree on Fedora, with cause and fix. Server commands assume Incus; substitute `lxc` on an LXD host.

## Connecting

### `ERROR: invalid VM name`

The name must match `^[A-Za-z0-9]+(-[A-Za-z0-9]+)*$` before the first dot. You also get this from `ssh vmtree@<server>` with no VM name, which is the expected refusal.

### `Connection closed by UNKNOWN port 65535`

The jump hop failed, so there was nothing to connect to. Usual causes:

- The prefix is not yours: the server prints "you can only start VMs called `<prefix>`-xxx and demo-xxx". The first part of the name must be your key's file name in `/vmtree/keys/` or `demo`.
- A typo in the host suffix, so no `Host` block in `.ssh/config` matched.
- The name has only one word and no such instance exists. One-word names are never created.

Run the `ProxyCommand` by hand to see the server's message:

```bash
ssh vmtree@<server>.<tailnet>.ts.net alan-webapp
```

### The wrong prefix is applied

A request for `asu-x` is treated as coming from `alan`, or the reverse. SSH reused an open connection to the server that was authenticated with the other key. Add `-o ControlPath=none` and `-o IdentitiesOnly=yes` to the `ProxyCommand`; see [server-admin.md](server-admin.md#more-than-one-prefix).

### It hangs at "Waiting for ready"

The server waits for the guest's port 22 and for `/run/nologin` to go away. Check, on the server:

```bash
sudo incus list                                             # does the instance have an address?
sudo incus operation list                                   # is an image still downloading?
sudo incus exec <instance> -- cloud-init status --long      # did first boot fail?
sudo incus exec <instance> -- tail -50 /var/log/cloud-init-output.log
```

Known causes:

- **First use of an image.** The download can take minutes.
- **A package the guest does not know.** One unknown name makes the guest's package manager fail the whole first-boot install, `openssh-server` included. The package lists are per distribution family in `vmtree-vm.sh` (`PKGS`); a new family needs its own list.
- **The name is being deleted.** After `sudo touch /killme`, wait a minute before reusing the name.

Delete a half-made instance with `sudo incus delete -f <instance>` before retrying, since an existing instance is never re-created.

### An image download is stuck

`sudo incus operation list` shows a download that makes no progress and cannot be cancelled. `sudo systemctl restart incus` clears it.

## Inside a VM

### `~/data` is missing

On images that ship with sshd you could log in before the end of first boot, when the link was made. The fix (creating it in `/etc/skel` before the `user` account exists) is in pull request 4 of the fork. In a VM made without it, wait for first boot to finish or run `ln -s /persist ~/data`.

### My VM is gone

The 04:30 cleanup deletes every VM without `/nokill`. `/vmtree/log/state-YYYYMMDD.txt` on the server lists what was deleted. Files in `/persist` are not affected.

### `ping` fails as `user`

Containers do not grant the capability non-root `ping` needs. Use `sudo ping`.

## On the server

### Guests get no address or cannot resolve names

The bridge must be in firewalld's trusted zone:

```bash
sudo firewall-cmd --zone=trusted --list-interfaces     # should list incusbr0
```

### The server cannot resolve `<instance>.incus`

`vmtree-vm.sh` reaches guests by that name.

```bash
systemctl status vmtree-dns-incusbr0.service
resolvectl status incusbr0
```

### SELinux

No denials have been seen with the default policy. Check with `sudo ausearch -m avc -ts recent`. `install.sh` runs `restorecon` on the `vmtree` user's `.ssh`; `authorized_keys` should be labelled `ssh_home_t`.

### `incus launch` over ssh hangs

When its stdin is not a terminal, `incus launch` reads instance configuration from it. Give it a configuration or `</dev/null`.

### Root's other cron jobs disappeared

`install.sh` replaces root's crontab. Put other root jobs in `/etc/cron.d/` instead.
