# Documentation

This fork ports [kkovacs/vmtree](https://github.com/kkovacs/vmtree) to Fedora Server with Incus, reached over Tailscale, without per-VM HTTPS. The project overview and the upstream installation steps are in the [top-level README](../README.md).

| Document | What it covers |
|---|---|
| [usage.md](usage.md) | Day-to-day use: creating and entering VMs, naming, guest images, persistent storage, cleanup, listing VMs |
| [server-admin.md](server-admin.md) | Installing on a Fedora host, the client `.ssh/config`, adding a key or prefix, updating the server |
| [troubleshooting.md](troubleshooting.md) | Problems met so far, with cause and fix |
| [testing.md](testing.md) | How to run the integration tests, and what has and has not been tested |
| [PLAN.md](PLAN.md) | The porting plan: decisions, the server inventory, order of work |

Examples use `darthvm` as the client-side host suffix and `alan` and `asu` as key names. Substitute your own; the Tailscale name of the server is written as `<server>.<tailnet>.ts.net`.
