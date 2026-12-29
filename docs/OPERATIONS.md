# Operations

1. [Before you start](#1-before-you-start)
1. [First deploy](#2-first-deploy)
1. [Verify it](#3-verify-it)
1. [Day-to-day](#4-day-to-day)
1. [Secrets](#5-secrets)
1. [Backups and disaster recovery](#6-backups-and-disaster-recovery)
1. [Troubleshooting](#8-troubleshooting)
1. [Running in an Incus container](#9-running-in-an-incus-container)

______________________________________________________________________

## 1. Before you start

Create the following and put them in correct locations.

| Account | What you create | Goes to |
| ----------------- | ------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| **Tailscale** | A reusable auth key tagged `tag:homelab` (Settings → Keys) | sops `tailscale/auth-key` |
| **Cloudflare** | An API token for your zone with _Zone:Zone:Read_ and _Zone:DNS:Edit_ | sops `cloudflare/dns-api-token` |
| **Grafana Cloud** | An access-policy token with `metrics:write` and `logs:write`, plus the Prometheus and Loki URLs and user IDs | token → sops `grafana-cloud/api-token`; URLs and IDs → `hosts/homelab/default.nix` |

Tailscale needs `tag:homelab` to exist with an owner, and an ACL that lets you reach it. A minimal example
(adapt to your policy, do not paste blindly):

```json
{
  "tagOwners": { "tag:homelab": ["autogroup:admin"] },
  "acls": [
    {
      "action": "accept",
      "src": ["autogroup:member"],
      "dst": ["tag:homelab:*"]
    }
  ]
}
```

Port 53 (DNS) is covered by `tag:homelab:*`; if you write narrower rules, allow
`tag:homelab:80,443,53`.

On your **workstation**: Nix with flakes enabled. On the **target**: any machine that can run NixOS, with `/dev/net/tun`.

______________________________________________________________________

## 2. First deploy

Create age keypair to encrypt your secrets.

```sh
mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt
chmod 600 ~/.config/sops/age/keys.txt
```

Update .sops.yaml with your generated public key. Now create a copy of `secrets/homelab.example.yaml` as
`secrets/homelab.yaml` and put your credentials there. Finally run the following to encrypt it.

```sh
# 1. secrets
sops encrypt -i secrets.yaml
```

> **Back up the age key now** (`~/.config/sops/age/keys.txt`) in a password manager, and the generated restic
> password with it. Lose the age key and `secrets/homelab.yaml` is unrecoverable. Lose the restic password
> and the backups are unreadable. (`nix run .#init` prints this because it is the thing people skip.)

```sh
# 2. your host
$EDITOR hosts/homelab/default.nix        # domains, ACME email, Grafana URLs, SSH key, admin username
nixos-generate-config --show-hardware-config   # run on the target; save as hosts/homelab/hardware-configuration.nix
git add -A                               # flakes only see files git knows about

# 3. prove it before touching the machine
make check
```

`acme.useStaging = true` for the very first deploy keeps you clear of Let's Encrypt rate limits while you iron
out DNS or tokens. Flip it back to `false` and deploy again; `security.acme` issues the real certificate.

```sh
# 4a. the machine already runs NixOS
make test TARGET=you@host                # activates, does NOT become the boot default; a reboot undoes it
make switch TARGET=you@host              # once you are happy

# 4b. a bare machine (wipes the disk)
make install TARGET=root@<ip>            # nixos-anywhere

# 4c. an Incus / LXC container: use the `homelab-incus` host, see section 9
```

The age key must reach the host before the first activation can decrypt anything:
`install -D -m 600 ~/.config/sops/age/keys.txt /var/lib/sops-nix/key.txt` (with `nixos-anywhere` use
`--extra-files`). Without it the unit that needs a secret fails with a decryption error instead of starting,
which is the intended failure mode.

______________________________________________________________________

## 3. Verify it

On the host:

```sh
sudo homelab-doctor
```

It checks, in this order: every registered service's units; the tailnet IP; that `*.<admin domain>` resolves to
it (give the DNS updater a minute after first boot); that Caddy serves a valid certificate and answers **403**
to a non-tailnet source (that is _success_: the certificate verified and Caddy rejected the request, which
comes from `127.0.0.1`); every non-loopback listener, for you to read; the health and age of the SQLite snapshots
(a failed last run, or a snapshot older than 36 hours, is flagged); and the next run and last result of both backup timers.

From a **device on your tailnet**:

1. `https://docs.<admin domain>` (Paperless), `https://media.<admin domain>` (Jellyfin), `https://dns.<admin domain>` (AdGuard).

From a device **not** on the tailnet (a phone on mobile data, Tailscale off): all of the above must fail to connect.
That is the test that matters.

**Optional, DNS for the whole tailnet:** in the Tailscale admin console → DNS → add a nameserver with the host's tailnet
IP to use AdGuard everywhere. Open the AdGuard UI once to review filters.

______________________________________________________________________

## 4. Day-to-day

| I want to | Do |
| ------------------------------- | -------------------------------------------------------------------------------------------------- |
| Change a setting | edit `hosts/homelab/default.nix` → `make check` → `make diff` → `make switch` |
| See what a change will do first | `make diff` (package and unit changes, via `nvd`) |
| Update everything | `make update` → `make check` → `make diff` → `make switch` |
| Undo a bad deploy | `sudo nixos-rebuild switch --rollback`, or pick the previous generation in the boot menu |
| Status of a service | `systemctl status paperless-web` · all of them: `sudo homelab-doctor` |
| Logs | `journalctl -u paperless-web -f` · history: Grafana Cloud, `{unit="paperless-web.service"}` |
| Restart one service | `sudo systemctl restart paperless-web` |
| Force the DNS record to refresh | `sudo systemctl start homelab-admin-dns` |
| Look into the backup repo | `sudo restic-homelab snapshots` (a wrapper the module installs, with the repo and password preset) |
| Back up right now | `sudo systemctl start restic-backups-homelab` |
| Add a service | see "Adding a service" in the README |

Nothing updates itself. Updates happen when you run `make update`; `system.autoUpgrade` is two lines if you want it.

______________________________________________________________________

## 5. Secrets

- **Edit:** `sops secrets/homelab.yaml`, then `make switch`. Every secret and template declares `restartUnits`,
  so the service that uses a changed value is restarted by the deploy. You do not restart anything by hand.
- **Rotate a token** (Cloudflare, Tailscale, Grafana): create the new one in the provider's console, update the sops value, `make switch`.
- **Removing a secret you no longer use** (for example the old `forgejo/*` and `paperless/db-password` keys): `sops unset secrets/homelab.yaml '["forgejo"]'` and `sops unset secrets/homelab.yaml '["paperless"]["db-password"]'`. Leaving them is harmless; the build only fails on _missing_ secrets.
- **Add a second admin or a backup key:** add another `age:` recipient in `.sops.yaml`, then `sops updatekeys secrets/homelab.yaml`.
- **Paperless admin password** is re-applied whenever the sops value changes (DESIGN.md D9). Treat sops as the truth.
- **Never** put a secret in `hosts/` or `modules/`: anything in Nix is world-readable in `/nix/store`. The invariants test
  fails if a secret path is not under `/run/secrets`, which catches the common slip.

______________________________________________________________________

## 6. Backups and disaster recovery

**What is covered.** The nightly job backs up everything the registry lists: Paperless's data directory
(documents, index), Jellyfin's data, AdGuard, `/var/lib/acme`, and **snapshots of every SQLite database**
(DESIGN.md D13 explains why those are snapshots and not files). **Not** backed up on purpose: Tailscale state (a restored
machine is a _new_ node) and Alloy's WAL.

**restic is your only copy.** Everything is local now, so the repository is the whole safety net. Point
`homelab.backup.repository` somewhere that is not this machine (an external disk, a NAS mount, or a remote), and rehearse a
restore once.

**How the databases are backed up.** Before each run, `homelab-sqlite-backup` snapshots every registered database into
`/var/lib/homelab-backups/sqlite` while the apps keep running; restic stores those snapshots and _excludes the live files_. You
can run it by hand (`sudo systemctl start homelab-sqlite-backup`) and read its output with `journalctl -u homelab-sqlite-backup`.
If a snapshot fails, the files are still backed up, but the backup unit is marked **failed** so you notice
(`systemctl --failed`, `sudo homelab-doctor`).

**Check it works** (do this once, now, not during an emergency):

```sh
sudo restic-homelab snapshots
sudo restic-homelab ls latest | grep homelab-backups/sqlite        # the database snapshots are in the repository
sudo restic-homelab restore latest --target /tmp/restore-test --include /var/lib/paperless/media
```

1. Install NixOS on new hardware (`make install TARGET=root@<ip>`, or any NixOS install plus this repo).

1. Put your **age key** at `/var/lib/sops-nix/key.txt` (from your password manager) _before_ the first activation.

1. `make switch`. All services come up with **empty** state (new, empty databases).

1. Restore the state. This is two steps, and the second one is not optional:

   ```sh
   sudo systemctl stop paperless-web paperless-scheduler paperless-consumer paperless-task-queue jellyfin adguardhome
   sudo restic-homelab restore latest --target /     # files, plus the database snapshots into /var/lib/homelab-backups/sqlite
   sudo homelab-sqlite-restore                       # puts each snapshot back where its service keeps the database
   sudo systemctl start paperless-web paperless-scheduler paperless-consumer paperless-task-queue jellyfin adguardhome
   ```

   restic restores ownership and the paths are absolute, so documents and other files land where the services expect them.
   The **live databases are deliberately not in the repository**, so without `homelab-sqlite-restore` the services would start
   with the empty databases from step 3. The helper refuses to run while any of those services is up (overwriting a database
   underneath a running app corrupts it), takes ownership from the destination directory, and removes stale `-wal`/`-shm` files.

1. The new host has a new tailnet IP. `homelab-admin-dns` fixes the Cloudflare record on its own; check with
   `sudo homelab-doctor`. Remove the dead node from the Tailscale admin console.

1. Run `sudo systemctl start restic-backups-homelab` once and check `sudo homelab-doctor`, to prove the new machine's own
   backups work before you need them.

______________________________________________________________________

## 7. Troubleshooting

| Symptom | Likely cause | Look at |
| ------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| Build fails: "admin-plane port(s) … open on ALL interfaces" | something put 80/443/53 in `networking.firewall.allowedTCPPorts` | remove it; homelab opens them on `tailscale0` itself |
| Build fails: "duplicate port number" | two services share a port | `homelab.ports` |
| Activation fails decrypting secrets | age key not at `homelab.secrets.ageKeyFile`, or `secrets/homelab.yaml` is still the placeholder | `ls -l /var/lib/sops-nix/key.txt`; re-run `nix run .#init` |
| Tailscale never comes up | bad/expired auth key, or no `/dev/net/tun` | `journalctl -u tailscaled-autoconnect` |
| `*.<admin>` does not resolve | DNS updater failed (token scope, zone name) | `journalctl -u homelab-admin-dns`; doctor line "resolves to" |
| Doctor: "TLS failed" / browser certificate error | ACME not done yet or DNS-01 failing | `journalctl -u 'acme-*'`; token needs Zone:DNS:Edit on the zone; try `acme.useStaging` |
| Browser says connection refused from the tailnet | firewall rule missing or the service is down | `sudo ss -ltnp`; `systemctl status caddy`; the doctor lists non-loopback listeners |
| Paperless reports `database is locked` | SQLite allows one writer; a long import is holding it | `journalctl -u paperless-web`; wait, or retry after the import. Paperless waits 5 s by default |
| `restic-backups-homelab` is **failed** but the files were backed up | the SQLite snapshot step failed, so the backup holds the previous snapshots | `journalctl -u homelab-sqlite-backup`; `sudo homelab-doctor`; fix, then `sudo systemctl start restic-backups-homelab` |
| `homelab-sqlite-restore` says "refusing" | a service that owns a database is running | stop the units it names, then run it again (`--force` only if you are sure) |
| Port 53 already in use | `systemd-resolved` stub listener | disable the stub (the module warns at build time) |
| Paperless OCR language missing | you changed `ocrLanguage` but have not switched yet | `make switch`; the package rebuilds with that language |
| Alloy shows nothing in Grafana | wrong URL/user/token | `journalctl -u alloy`; the doctor shows the unit state |
| cAdvisor errors in Alloy logs | cgroup mode without Docker is untested (DESIGN.md D12) | delete the `prometheus.exporter.cadvisor` and `prometheus.scrape "services"` blocks |
| Backup failed | repo unreachable, or password mismatch | `journalctl -u restic-backups-homelab`; `sudo restic-homelab snapshots` |

Emergency access if the tailnet is unavailable: **SSH to the host** over the LAN (the one port the host file opens).
From there everything is `systemctl` and `journalctl`. There is no separate break-glass web UI any more.

______________________________________________________________________

## 8. Running in an Incus container

The flake has a second output, `homelab-incus`: the **same** host configuration with
`hosts/homelab/incus.nix` in place of `hardware-configuration.nix`. It works in an unprivileged
system container, but three things are required on the **Incus side**. The Nix config cannot supply them,
and without them the config evaluates fine and then fails at runtime.

| Requirement | Why | Failure without it |
| ----------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------- |
| `security.nesting=true` | The NixOS units use systemd sandboxing (private `/tmp`, `ProtectSystem`, `PrivateUsers`, `DynamicUser`), which needs namespaces inside the container | services die with `status=226/NAMESPACE` |
| `/dev/net/tun` passed in | Tailscale needs a real `tailscale0` interface. Userspace-networking mode would not work: it creates no interface, so the `tailscale0` firewall rules would match nothing | `tailscaled` fails; nothing is reachable |
| Host kernel has netfilter (`nf_tables` / iptables), and is 6.4 or newer | The container manages its own firewall but cannot load modules; sops-nix's tmpfs secrets are only safe against swap from 6.4 | firewall unit fails, or secrets could reach swap on an old kernel |

What `incus.nix` changes, and why (all evaluated, none run: see DESIGN.md D19):

- imports nixpkgs' `lxc-container.nix`: sets `boot.isContainer` and the hook that repoints `/sbin/init` at the
  new generation on every switch. **Without it the container reboots into its original image and your config is gone.**
- `sops.useTmpfs = true`: sops-nix's default ramfs cannot be mounted in an unprivileged container.
- `networking.firewall.checkReversePath = false`: avoids needing a kernel module only the host can load.
  The filter is redundant for this design (admin ports exist only on `tailscale0`, plus the source check in Caddy).

### Create and deploy

```sh
# 1. the container (check `incus image list images: nixos` for the newest NixOS image;
#    the first switch moves it to the release this flake pins)
incus launch images:nixos/<release> homelab -c security.nesting=true
incus config device add homelab tun unix-char path=/dev/net/tun
incus restart homelab

# 2. optional: give it real storage instead of its root filesystem
incus config device add homelab backup disk source=/mnt/backup path=/mnt/backup shift=true
incus config device add homelab media  disk source=/tank/media path=/srv/media readonly=true shift=true
#    then in hosts/homelab/default.nix:  homelab.backup.repository = "/mnt/backup/restic";

# 3. the age key, before the first activation
incus file push ~/.config/sops/age/keys.txt homelab/var/lib/sops-nix/key.txt --create-dirs --mode 0600

# 4. first switch, from inside (nothing is reachable over SSH yet)
incus file push -r ../homelab-nix homelab/root/
incus exec homelab -- env NIX_CONFIG='experimental-features = nix-command flakes' \
    nixos-rebuild switch --flake /root/homelab-nix#homelab-incus
```

After that the config contains your `admin` user and SSH key, so from your workstation:
`make switch HOST=homelab-incus TARGET=admin@<container-ip>`, and `make diff HOST=homelab-incus` as usual.
Verify with `incus exec homelab -- homelab-doctor`, then the checks in section 3 (the non-tailnet device must still fail to connect).

### What to expect

- **Network.** On Incus's default NAT bridge, the container's ports are not reachable from your LAN at all unless you add a
  proxy device or forward, which gives you a third layer in front of the container's own firewall. The container is its own
  Tailscale node, so the admin plane is reachable over the tailnet exactly as on bare metal.
- **Metrics.** Alloy sees the container's view: with lxcfs, CPU and memory reflect the container's limits, not the host's. The
  cgroup (per-service) metrics are scoped to the container. If cAdvisor misbehaves here, drop it as described in the troubleshooting table.
- **Backups.** An in-container repository dies with the container. Mount external storage as above.
- **GPU transcoding for Jellyfin.** Add an Incus `gpu` device, set `homelab.jellyfin.hardwareAcceleration = true`, and make sure the
  `render`/`video` group ids inside the container match the device's group (`gid=` on the device).
- **Do not combine** `homelab` and `homelab-incus` on one machine: pick the target that matches where it runs.
