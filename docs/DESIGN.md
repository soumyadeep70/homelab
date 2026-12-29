## Architecture

```
                         ┌────────────────────────── one NixOS host ───────────────────────────┐
 your devices            │                                                                     │
 (Tailscale app)         │   firewall: default DENY                                            │
   │  WireGuard          │     tailscale0 : TCP 80 443   TCP+UDP 53(dns)                       │
   └────────────────────▶│     everything else: only sshd :22 (your choice, in the host file)  │
                         │                                                                     │
                         │   :443 ┌────────┐  tailnet only (100.64.0.0/10, fd7a:115c:a1e0::/48)│
                         │  ────▶ │ caddy  │──▶ 127.0.0.1:28981 paperless   docs.<admin>       │
                         │        │        │──▶ 127.0.0.1:8096   jellyfin    media.<admin>     │
                         │        └────────┘──▶ 127.0.0.1:3002   adguard UI  dns.<admin>       │
                         │   wildcard cert via security.acme (Cloudflare DNS-01)               │
                         │                                                                     │
                         │   :53  adguardhome (DNS for the tailnet)                            │
                         │                                                                     │
                         │   alloy ──▶ Grafana Cloud       restic ──▶ repo (disk / NAS / S3)   │
                         │   homelab-admin-dns ──▶ Cloudflare: *.<admin> A <tailnet IP>        │
                         │                                                                     │
                         └──────────────────────────┬──────────────────────────────────────────┘
                                                    │ TLS, outbound only
                                                       Cloudflare Tunnel (optional)
```

Request path for `https://docs.lab.example.com` from a laptop on the tailnet:

1. DNS: `*.lab.example.com` → the host's `100.x` tailnet IP (a DNS-only record kept current by
   `homelab-admin-dns`). The record is public but points at a non-routable address.
1. The packet travels over WireGuard and arrives on `tailscale0`; the firewall accepts TCP/443 on that
   interface only.
1. Caddy terminates TLS with the wildcard certificate, checks the source address, matches the virtual host
   generated from the registry, and proxies to `127.0.0.1:28981`.
1. Paperless (bound to loopback) reads and writes its SQLite database on local disk.

Anything that is not on the tailnet either never reaches the host (no route to `100.x`) or is dropped by the
firewall. There are **two independent controls** (firewall, then the source check).

______________________________________________________________________

### 1. The service registry

`homelab.services.<name>` is a typed registry (`modules/options.nix`). An entry says:

- `units`: systemd units that make the service up (monitored by Alloy, checked by the doctor);
- `route`: `{ subdomain, port }` (Caddy gets a virtual host with the tailnet check);
- `backup.paths` / `backup.exclude` (restic reads the union);
- `database` / `storage` (the doctor and the optional dumper read these).

The app modules fill it in; Caddy, restic, Alloy and the doctor only _read_ it.

### 2. Network isolation: from namespaces to a firewall plus evaluation-time guards

Re-establish the _property_ ("only reachable from the tailnet") with three layers:

1. **Default-deny firewall, ports opened on `tailscale0` only** (`modules/network/firewall.nix`):
   TCP 80/443 and TCP+UDP 53 for AdGuard. The only thing open globally is whatever the
   host file opens (sshd, by default).
1. **Loopback binds.** Everything Caddy proxies to listens on `127.0.0.1` (Paperless, AdGuard
   UI, Alloy, Caddy's admin endpoint, cloudflared metrics). Only Caddy and AdGuard's DNS
   face the network, and those are the firewall holes.
1. **A source check** (`remote_ip` on 100.64.0.0/10 and fd7a:115c:a1e0::/48) on every virtual host, kept as defence in depth.

_And the part that replaces "by construction": evaluation-time enforcement._

- A module assertion fails the build if any admin port (80, 443, DNS) appears in the _global_
  `networking.firewall.allowedTCPPorts/allowedUDPPorts`, and another if the firewall is disabled.
- `tests/invariants.nix` (run by `nix flake check`) asserts that every virtual host checks the source and uses the wildcard certificate,
  every upstream is loopback, Caddy's admin endpoint is loopback, no secret path is in the store, and
  Tailscale state is excluded from backups.
- A duplicate-port assertion (`homelab.ports`) replaces the isolation Docker gave for free: two services can
  no longer collide silently, because they now share one port space.

I tested these by breaking each one on purpose (open 443 globally; disable the firewall; duplicate a port).
Each produced a readable error. See section 7.

### 3. Caddy as the entry point, `security.acme` for the certificate

`services.caddy`, with one virtual host per registry route plus a `*.<admin>` catch-all (404).
The wildcard certificate comes from `security.acme` (lego, Cloudflare DNS-01) and is attached with `useACMEHost`.

- Every virtual host answers 403 to sources outside `homelab.tailnetCidrs`.
- The admin API and Prometheus metrics are on `127.0.0.1:2019`, where Alloy scrapes them.
- HTTP/3 is off, because the firewall opens only TCP/443.
- `homelab.acme.useStaging` selects the Let's Encrypt staging CA for first deploys.

### 4. Paperless-ngx

`services.paperless` with its embedded **SQLite** database, documents on local disk.

- **SQLite, selected by leaving things out.** Paperless picks PostgreSQL only if `PAPERLESS_DBHOST` is set;
  otherwise it uses `<dataDir>/db.sqlite3` (read from its `parse_db_settings`). So the module sets no database options at all,
  and an invariant fails the build if `PAPERLESS_DBHOST` or a non-SQLite engine ever appears. Paperless opens the file in
  **WAL mode** (`PRAGMA journal_mode=WAL`, busy timeout 5 s), which is exactly why it is never backed up as a plain file.
  The trade-off: SQLite allows one writer at a time. For a single-household Paperless that is fine; heavy bulk imports are
  the case to watch.
- **Secret key** is generated by the module into `dataDir` on first start (and so is in the backup). I did not
  override it with sops: losing it logs people out, it does not lose data, so the extra moving part
  is not worth it.
- **OCR languages are automatic.** The module builds Tesseract with exactly the languages named in
  `PAPERLESS_OCR_LANGUAGE` (split on `+`). In Docker you also had to install the packs. Natively, changing
  `ocrLanguage` triggers a rebuild of the Paperless package, so the first switch after changing it is slower.
- **Behavioural difference: admin password.** The nixpkgs module compares `user:password` with a state file
  and **re-applies the password whenever the sops value changes**. That is more declarative (rotation by editing
  sops) and it means a password changed in the UI will be overwritten the next time the sops value changes.
  Treat the sops value as the source of truth.
- **Consume directory.** `/var/lib/paperless/consume` is owned by the `paperless` user. To drop scans from your
  own account, set `services.paperless.consumptionDirIsPublic = true` (world-writable) or add your user to the
  `paperless` group. I did not pick for you.

### 5. AdGuard Home

`services.adguardhome` with declarative `settings` and `mutableSettings = true`.

- **Mutable on purpose.** Nix-supplied values win on every restart; everything else you configure in the UI
  (filters, rewrites, clients) persists in `/var/lib/private/AdGuardHome`, which restic backs up.
- **systemd-resolved** binds `127.0.0.53:53`, which blocks AdGuard from binding `:53`. NixOS has resolved off
  by default; the module emits a _warning_ (not an error: you may have disabled the stub) if you turned it on.

### 6. Jellyfin

- **Jellyfin** is kept private (Cloudflare's terms restrict streaming video through its proxy; unchanged).
  `JELLYFIN_PublishedServerUrl` is set as before. GPU transcoding is one option that adds the `video` and
  `render` groups; drivers are host-specific and stay in the host file. **Jellyfin listens on all interfaces**
  and cannot be told otherwise from Nix: its bind settings live in its own `network.xml`. It is therefore
  protected by the firewall alone, with Caddy proxying to `127.0.0.1:8096` as the only intended path.

### 7. Observability

The nixpkgs Alloy unit, a real `config/alloy/config.alloy` file (not an inline string, so you can
`alloy fmt` and review it), two build-time substitutions, and the same Grafana Cloud destinations.

- **Cardinality.** The `systemd` collector's `unit_include` is generated from the registry, so only the units
  you actually run are exported (plus Alloy, restic and `homelab-*`).
- **Credentials split.** Endpoints and user IDs go in the unit's environment from plain options; only the
  API token comes from sops. The config file is identical in shape to the original (`sys.env(...)`).
- **Telemetry off** (`--disable-reporting`), mirroring `ARCANE_ANALYTICS_ENABLED=false`.
- **The Alloy config is validated** with the real Alloy 1.16.0 `validate` command, both in my checks and in
  the CI workflow, so a typo in a component argument fails on a PR rather than on the host.
- **Not verified on a running host:** that cAdvisor's cgroup mode behaves without Docker present. The
  config is valid and the component supports `docker_only = false`, but I could not boot a host in my
  environment (section 7). If it complains, remove that one `prometheus.exporter.cadvisor` block and its
  scrape; everything else is independent.

### 8. Backups

Two `services.restic.backups` units that reproduce the three crons:

- `homelab`: nightly at 03:00, `--tag homelab`, `Persistent = true` so a missed night (machine off) runs at next boot.
- `homelab-maintenance`: Sundays 04:00, **no paths**. The nixpkgs restic module skips the `backup` step when
  there are no paths and still runs `forget --prune` and `check`, which gives the original's weekly prune and
  check in a separate unit, with retention 7 daily / 4 weekly / 6 monthly.

_Paths come from the registry, not a hand-kept list._ Each app contributes the directories that hold its state;
`tests/invariants.nix` verifies that the nightly job covers every registered path. Exclusions mirror the
original: Tailscale state (a restored machine must be a _new_ node, so cloning an identity is impossible) and
Alloy's WAL are simply never registered.

_`DynamicUser` services live under `/var/lib/private/`._ AdGuard uses `DynamicUser`, so
`/var/lib/AdGuardHome` is a symlink to `/var/lib/private/AdGuardHome`. restic stores a symlink as a symlink;
backing up the symlink would silently back up nothing. The registry lists the real paths, and this is
the sort of thing that goes wrong quietly, hence the comment next to each.

_SQLite databases are snapshotted, never copied._ Every database in this deployment is an embedded SQLite file
(Paperless `db.sqlite3`, Jellyfin's `data/*.db`), and a plain file copy of a live SQLite database
is the classic way to get a backup that looks fine and is not. Paperless opens its database in **WAL mode**
(verified in their source: `PRAGMA journal_mode=WAL` and `journal_mode = WAL`), where recent commits live in `<db>-wal` until a
checkpoint. Two experiments, run against the same SQLite engine the apps use:

| Experiment | Raw file copy | Snapshot (`VACUUM INTO`) |
| --------------------------------------------------------- | ------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------ |
| 1500 committed rows, 500 of them still only in the `-wal` | **1000 rows, `integrity_check` = ok**: 500 commits lost, nothing flags it | 1500 rows |
| 12 copies taken under ~3,000 transactions/s | **7 of 12 unreadable or corrupt** | 0 failures in 8 runs; every snapshot atomic (each transaction writes one row to two tables, and the two counts always matched) |

The first row is the important one: an integrity check on the _copy_ cannot tell you it is incomplete.

_How it works_ (`modules/backup.nix`, all driven by the registry's `backup.sqlite`):

1. Before each restic run, `homelab-sqlite-backup` takes a snapshot of every registered database into
   `/var/lib/homelab-backups/sqlite`, mirroring each database's absolute path, while the application keeps running.
1. restic **excludes** the live file and its `-wal`/`-shm`/`-journal` companions (the exclude list is generated from the same
   registry entries) and backs up the snapshots instead. A test with the real restic confirmed both halves: the live files are
   absent from the repository, the staging copies are present, and the anchored patterns do not swallow the staging mirror.
1. A snapshot that fails never cancels the file backup (your documents still get backed up), but it is never silent either:
   the snapshot unit fails, and restic's cleanup step then fails the backup unit as well (`is-failed` check), which is what
   `systemctl --failed`, `homelab-doctor` and Alloy's unit-state metric all see.

_Why `VACUUM INTO` and not `.backup`._ `.backup` is the obvious tool and I wrote the first version with it. Under sustained writes
it **starved**: the shell copies in 100-page steps and restarts whenever another process writes in between, so it took 19 seconds
and only finished when the writer stopped. `VACUUM INTO` runs in one read transaction: 0.4 to 1.3 seconds under the identical load,
and the snapshot comes from the middle of the write stream, which is exactly what you want. Its output is also a plain single-file
database, so nothing but the snapshot ever sits in the staging directory (the `.backup` output inherited WAL mode, and even a
read-only check on it created `-wal` and `-shm` files that restic would have stored as junk).

_Details that exist because a test showed they were needed:_

- **Everything excluded is represented in staging.** The exclude pattern for Jellyfin is a glob (`data/*.db`), which cannot tell a
  SQLite file from anything else named `.db`. A non-SQLite match is therefore _copied as a plain file_ rather than skipped; skipping
  it would have excluded it from the file backup and from the snapshots: backed up nowhere. (A first version had exactly that hole.)
- **A missing database is not a failure.** On a fresh install a service may not have created its database yet; the run notes it and
  succeeds.
- **A failed run changes nothing.** Each snapshot is written to a temporary name and renamed into place only after
  `PRAGMA quick_check` passes, so the previous good snapshot survives a bad night byte for byte (tested by corrupting a live database).
- **The source is opened read-only and is never modified.** The unit runs as root so it can read every service's files; SQLite
  creates `-wal`/`-shm` with the _owner of the database file_, so the owning service is not locked out. Snapshots are `0600`.
- **Not every `.db` file is SQLite.** AdGuard's `stats.db` and `sessions.db` are bbolt files, so they are not in `backup.sqlite` and
  are copied live like any file. They are statistics, not data you cannot lose. If you want them consistent too:
  `homelab.backup.quiesceServices = [ "adguardhome" ]`. That option is no longer needed for SQLite.
- **Cost.** Snapshots are full, compacted copies, so staging needs free space roughly equal to your databases. restic deduplicates
  between nights, so the repository does not grow by that much.

_Restore_ is a second helper generated from the same registry, `homelab-sqlite-restore`: after
`restic-homelab restore latest --target /` it copies each snapshot back to the path its service expects, takes ownership from the
destination directory, removes any stale `-wal`/`-shm` (a leftover WAL next to a restored database would be replayed into it) and
**refuses to run while any of those services is active**, because overwriting a database under a running application corrupts it.
I rehearsed the whole disaster path with the real restic (wipe, restore, helper): all databases came back consistent, owned by their
service users, and a service user could open one, switch it back to WAL and write.

_Default repository is local._ It protects against mistakes, not against losing the machine, like the original.
The option's description says so; point it at an external disk or remote.

### 9. DNS record for `*.<admin>`

`homelab-admin-dns` (oneshot, ordered after `tailscaled-autoconnect`) ports `cf-admin-dns.sh`: read the
tailnet IPv4, upsert the wildcard A record (DNS only, TTL 120, never proxied). It runs at boot, at every
activation where the unit changed, and on a daily timer with jitter. Failures retry after 30 s.

A rebuilt NixOS host fixes its own record. That removes a step from the disaster-recovery
runbook rather than reproducing it. Runs as a `DynamicUser` with the standard sandbox; the Cloudflare
token is delivered as a credential and passed to `curl` through a config on stdin, so it never appears
in a process listing.

### 10. The public plane (Cloudflare Tunnel)

`homelab.public.enable` runs `cloudflared tunnel run` as a hardened `DynamicUser` unit with the token from
sops. Routes are still managed in Cloudflare's dashboard, exactly as before. Off by default.

_What I recommend instead, in order:_

1. **Publish things from `nixos-containers` or a microVM with their own network namespace**, not from the host, if they are
   exposed to the internet. That restores real L3 separation for the apps that need it, still as systemd units.
1. **Switch to a locally-managed tunnel** (credentials file + `services.cloudflared.tunnels.<id>.ingress` in Nix). Routes
   then live in git, are reviewed like code, and you can add an assertion that no ingress target is in the admin
   port set.
1. An nftables rule that restricts the `cloudflared` user to an allow-list of loopback ports. It works, but it is
   security code I could not test here (no netfilter in my sandbox), so I did not ship it untested.

Nothing in the flake needs the public plane. It exists for parity.

### 11. Updates, rollback and CI

- **Updates.** `nix flake update` (a PR, a cron, or `make update`) replaces Renovate; `make diff` shows exactly which
  packages and units would change _before_ you deploy (`nvd`). Digest pinning is inherent: `flake.lock` pins nixpkgs by
  hash, and every package in it is built from fixed inputs.
- **Rollback.** Every `switch` creates a boot-menu generation. A broken deploy is undone with
  `nixos-rebuild switch --rollback` or by choosing the previous entry at boot.
- **Automatic upgrades are not enabled.** `system.autoUpgrade` is two lines if you want it.
- **CI** (`.github/workflows/check.yml`): `nix flake check` (evaluates both architectures, runs the invariants, builds
  and therefore shellchecks the scripts), builds the host closure, validates the rendered Alloy pipeline, and runs
  statix/deadnix as advisory. A weekly schedule catches upstream breakage when nothing changed in your repo.

### 12. Target: Incus/LXC system containers

One shared host configuration, two thin target files. `flake.nix` composes `hosts/homelab` with either
`hardware-configuration.nix` (`homelab`) or `incus.nix` (`homelab-incus`), and `tests/invariants.nix` runs against **both**, so
the security properties hold for the container variant as well. The container file contains only what a container actually
changes: the nixpkgs LXC module, tmpfs secrets, and the reverse-path filter (reasons in OPERATIONS.md §9).

_Why a second output rather than "just add this to the host"._ The same file cannot be both: a machine needs a bootloader and
`fileSystems`, a container must have neither (`boot.isContainer`), and the LXC module is what keeps the config across restarts
by repointing `/sbin/init`. Selecting the target in the flake keeps the shared part free of conditionals.

_What does not carry over unchanged._

- Everything the NixOS config _cannot_ grant itself: nesting, the TUN device and the host's netfilter live in Incus, so they are
  documented as prerequisites rather than hidden. Userspace Tailscale is not an option: it creates no `tailscale0`, so the whole firewall
  model would match nothing.
- **Isolation is now layered differently.** The firewall still decides tailnet-only access, now inside the container's own
  namespace; Incus's bridge adds a layer in front (NAT by default). On the other hand, the container shares the host kernel, so
  it is a weaker boundary than a VM, and the unprivileged user-namespace mapping is what stands between a root-in-container
  compromise and the host. For anything you publish to the internet, prefer a VM or a separate container.
- Host-level metrics describe the container's view (lxcfs), and the in-container restic repository is only as durable as the
  container (mount storage).

_Verification._ Evaluated and invariant-checked; the values I inspected: `boot.isContainer = true`, no bootloader, no
`fileSystems`, `sops.useTmpfs = true`, admin ports on `tailscale0` only, SSH the only globally open port, no warnings. **Not run**:
I had no Incus host, so nesting, TUN, netfilter and lxcfs behaviour are from the documentation and module source, not from
a running container. Treat the first start as the test (`incus exec homelab -- homelab-doctor`).

## Next Steps...

1. **A `nixosTest` VM test** with the external dependencies mocked (a fake Cloudflare API, Tailscale as a plain
   interface). It would turn the "not verified" list above into assertions (the snapshot unit under real systemd
   first of all), and is the best next investment.
1. **Locally-managed Cloudflare tunnel** with ingress in Nix and an assertion that no ingress target is an admin
   port, then drop token mode.
1. **Containers for anything you publish**, via `nixos-containers` with a private network.
1. **Monitoring alerts as code** (Grafana Cloud rules or Alloy `prometheus.relabel` filters) so alerting lives in git
   as the rest does.
