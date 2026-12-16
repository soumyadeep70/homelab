# Design: decisions and reasoning

This flake re-implements a docker-compose homelab as native NixOS services. This document explains
what the original does, what I kept, what I had to change, and *why*, so that you can disagree with a
decision knowingly and change it in the right place.

Contents

1. [Summary](#1-summary)
1. [What the compose repo is (my reading)](#2-what-the-compose-repo-is-my-reading)
1. [Principles I translated by](#3-principles-i-translated-by)
1. [Architecture](#4-architecture)
1. [Decision records](#5-decision-records)
1. [The ledger: what got better, what got worse](#6-the-ledger-what-got-better-what-got-worse)
1. [Verification status (read this)](#7-verification-status-read-this)
1. [Where I would go next](#8-where-i-would-go-next)

______________________________________________________________________

## 1. Summary

**Goal:** same services, same behaviour, same security posture, but as native systemd units configured by
NixOS options instead of containers configured by compose files, labels and a `.env`.

**Result:** one flake containing a reusable module set (`homelab.*`), an example host, an operator
tool (`init`), an on-host `homelab-doctor`, and a test file of security invariants
that fails the build if someone weakens them.

**The three biggest decisions**, because everything else follows from them:

1. **Network isolation moves from namespaces to a firewall plus build-time guards** (D4). Compose made the
   admin plane tailnet-only *by construction* (no Tailscale, no network). A single host network namespace
   cannot do that, so the property is re-established by a default-deny firewall that opens admin ports on
   `tailscale0` only, and it is *enforced at evaluation time*: opening an admin port globally fails the build.
1. **A service registry replaces labels and hand-written lists** (D3). Each app declares its units, route,
   state paths and database once; Traefik, restic, Alloy and the doctor are generated from that.
1. **Use the upstream NixOS modules, don't hand-roll units** (D1, D9). Paperless, Traefik,
   Alloy, restic and friends come with maintained hardening and migration logic. Where I deviate (database
   settings, secrets) I do it through their documented extension points.

______________________________________________________________________

## 2. What the compose repo is (my reading)

I read every file (compose stacks, Traefik and Alloy config, all the scripts, CI, Ansible, both docs).
This is the model I translated, stated so you can check I understood it. It describes the *original
compose repo*, which also ran Forgejo; Forgejo is **not** part of this flake, so those parts are history.

**Two planes, one rule.** *Admin plane* (`core`, `apps`): everything with a login or private data. Reachable
only through Tailscale. *Public plane* (`public`): optional, only `cloudflared`, reachable only through a
Cloudflare Tunnel. "No inbound ports, ever."

**Tailscale is mandatory by construction.** Traefik and AdGuard run with `network_mode: service:tailscale`,
i.e. inside the Tailscale container's network namespace. If Tailscale is down they have *no network*. DNS
for `*.ADMIN_DOMAIN` points at a `100.x` address that is only routable inside the tailnet. Traefik adds an
`ipAllowList` (`ts-only`) as defence in depth.

**TLS** is one Let's Encrypt wildcard certificate obtained by Traefik via Cloudflare DNS-01, so no admin
hostname is ever publicly resolvable to something reachable.

**State placement.** Everything that can live off-box does: Postgres for Forgejo and Paperless on Neon (one
project per service so credentials, quotas and restores are isolated), Forgejo's attachments/LFS/packages
in a Neon bucket. What cannot (git repositories, Paperless documents, SQLite apps) lives under `DATA_DIR`
and is backed up by restic. Arcane's state is deliberately local so the break-glass UI never depends on the
internet. Redis is an ephemeral broker.

**Secrets.** One `.env`, encrypted with SOPS+age as `.env.enc`, committed. Disaster recovery is "restore the
age key, decrypt, `make restore`, `make up`". Tailscale state is *deliberately not backed up*, so a restored
machine becomes a new node rather than a clone sharing an identity.

**Operations.** `make` is the only interface; `doctor.sh` and `cloud-check.sh` are the verification
scripts; Renovate opens PRs that pin image digests; CI validates compose files and asserts the plane
isolation properties (exactly one published port, bound to loopback; the public stack has no ports and never
touches the `admin` network).

**Observability.** One Alloy container with the Docker socket and host mounts ships host metrics, cAdvisor
container metrics, Traefik metrics and all Docker logs to Grafana Cloud.

Things in the original that are *properties* (must survive) versus *mechanisms* (free to change):

| Property to preserve | Compose mechanism | Free to replace |
|---|---|---|
| Admin plane unreachable except via tailnet | shared netns, internal docker networks | yes |
| Nothing listens on the host's public interfaces | no `ports:` | yes |
| Public plane cannot reach admin plane | separate docker network | yes (but see D15) |
| One wildcard cert, DNS-01, no public admin names | Traefik + Cloudflare | keep Traefik, see D5 |
| Secrets encrypted at rest in git, restorable from one key | SOPS+age | keep (sops-nix), see D7 |
| State is either off-box (Neon) or under one backed-up tree | `DATA_DIR` | everything is now under `/var/lib/*`, in SQLite or plain files, see D9 and D13 |
| Tailscale identity never cloned | state excluded from restic | keep |
| One command to see what is wrong | `doctor.sh` | `homelab-doctor` |

______________________________________________________________________

## 3. Principles I translated by

1. **Preserve properties, not mechanisms.** A literal port ("run containers under systemd with Podman")
   would satisfy "native systemd" on paper and miss the point. The compose repo's value is its *guarantees*;
   NixOS offers stronger tools for most of them (evaluation-time assertions, atomic rollback, per-service
   users), so I used those.
1. **Upstream modules first.** `services.paperless`, `services.traefik`,
   `services.alloy`, `services.restic`, `services.adguardhome`, `services.jellyfin`, `services.uptime-kuma`
   and `services.tailscale` all exist, are tested by the NixOS project, and ship sandboxing. I wrote hand-made
   units only where nothing upstream fits: the Cloudflare DNS updater, the Cloudflare Tunnel (token mode)
   and the optional database dumper.
1. **Make the invariants executable.** The compose CI asserted "exactly one published port". Here,
   `tests/invariants.nix` and the module `assertions` assert the analogous things, and they run on every
   `nix flake check`. I verified they fire by deliberately breaking each one (section 7).
1. **Keep state in one place.** Everything lives under `/var/lib`, databases are embedded SQLite, and restic backs up
   the whole tree. There is no external database to keep consistent with it, so a restore is one operation (D13).
1. **Be loud about differences.** Section 6 lists regressions as prominently as improvements.
1. **Defaults that are safe, knobs that are honest.** Optional behaviour (public plane, DB dumps,
   quiescing services during backup, hardware transcoding) is off by default and documented where it is
   declared.

______________________________________________________________________

## 4. Architecture

```
                         ┌────────────────────────── one NixOS host ───────────────────────────┐
 your devices            │                                                                     │
 (Tailscale app)         │   firewall: default DENY                                            │
   │  WireGuard          │     tailscale0 : TCP 80 443   TCP+UDP 53(dns)                       │
   └────────────────────▶│     everything else: only sshd :22 (your choice, in the host file)  │
                         │                                                                     │
                         │   :443 ┌────────┐  ts-only (100.64.0.0/10, fd7a:115c:a1e0::/48)     │
                         │  ────▶ │traefik │──▶ 127.0.0.1:28981 paperless   docs.<admin>       │
                         │        │        │──▶ 127.0.0.1:8096   jellyfin    media.<admin>     │
                         │        └────────┘──▶ 127.0.0.1:3001   uptime-kuma status.<admin>    │
                         │   wildcard cert via     ──▶ 127.0.0.1:3002   adguard UI dns.<admin>  │
                         │   Cloudflare DNS-01                                                 │
                         │                                                                     │
                         │   :53  adguardhome (DNS for the tailnet)                            │
                         │                                                                     │
                         │   alloy ──▶ Grafana Cloud       restic ──▶ repo (disk / NAS / S3)   │
                         │   homelab-admin-dns ──▶ Cloudflare: *.<admin> A <tailnet IP>        │
                         │                                                                     │
                         └──────────────────────────┬───────────────────────────────────────────┘
                                                    │ TLS, outbound only
                                                       Cloudflare Tunnel (optional)
```

Request path for `https://docs.lab.example.com` from a laptop on the tailnet:

1. DNS: `*.lab.example.com` → the host's `100.x` tailnet IP (a DNS-only record kept current by
   `homelab-admin-dns`). The record is public but points at a non-routable address.
1. The packet travels over WireGuard and arrives on `tailscale0`; the firewall accepts TCP/443 on that
   interface only.
1. Traefik terminates TLS with the wildcard certificate, checks the source against `ts-only`, matches the
   `Host()` rule generated from the registry, and proxies to `127.0.0.1:28981`.
1. Paperless (bound to loopback) reads and writes its SQLite database on local disk.

Anything that is not on the tailnet either never reaches the host (no route to `100.x`) or is dropped by the
firewall. There are **two independent controls** (firewall, then `ts-only`), the same count as in compose
(namespace, then `ts-only`).

______________________________________________________________________

## 5. Decision records

Each record: **context**, **decision**, **why**, **cost**, **alternatives I rejected**.

Decision numbers are stable identifiers that other records refer to. D6 and D8 described Forgejo (git over SSH, its
database and object storage, its secrets) and were removed together with the service, so those numbers are unused.

### D1. Base: `nixos-26.05` (stable), via a flake

*Context.* Several upstream pins in the compose repo are deliberate (it also pinned Forgejo to its LTS line;
Forgejo is not part of this flake).

*Decision.* Track `github:NixOS/nixpkgs/nixos-26.05`; `flake.lock` pins the exact revision.

| Component | Compose | Here (locked nixpkgs, 2026-12-05) |
|---|---|---|
| Paperless-ngx | `:latest` | 2.20.15 |
| Traefik | `v3` | 3.7.16 |
| Uptime Kuma | `:1` | **2.5.13 (major version jump, see D11)** |
| Jellyfin | `:latest` | 10.11.11 |
| AdGuard Home | `:latest` | 0.107.79 |
| Tailscale | `:stable` | 1.104.5 |
| Alloy | `:latest` | 1.16.0 |
| restic | `:latest` | 0.18.1 |
| Redis | `8-alpine` | 8.8.4 |

*Why a stable channel.* A homelab should change when *you* decide. `nixos-26.05` receives security backports
for its lifetime; `flake.lock` is the single place where "what version of everything am I running" is
answered, replacing Renovate's digest-pin PRs.

*Cost.* Stable lags upstream. If a component is behind what your data needs (see the downgrade warning in
OPERATIONS.md), you take that one package from `nixos-unstable` as a second input rather than moving the host.

*Rejected.* `nixos-unstable` (moving target for something that holds your documents); pinning commits by
hand without a channel (loses security backports).

### D2. Shape of the repo: a reusable module set plus a thin host

*Decision.* `modules/` is a NixOS module set under one namespace, `homelab.*`, exposed as
`nixosModules.default`. `hosts/homelab/` is the only place with *your* values. `flake.nix` stays small.

*Why.* The compose repo's strongest idea was "host-specific things in exactly one place" (`bootstrap.sh`).
A host directory plus a module set is the NixOS form of that: a second machine is a second directory
importing the same module, not a fork. Per-machine variation that the compose repo handled with an untracked
`compose.override.yml` (GPU devices) becomes an ordinary option (`homelab.jellyfin.hardwareAcceleration`).

*Why not flake-parts / a framework.* There is one host and about twenty files. A framework would be
more indirection than content; plain `nixosSystem` is readable by anyone who has seen a flake.

*Convention.* Every `enable` defaults to **false**; the example host turns things on. NixOS users expect this,
and it avoids "enabled by default, therefore requires credentials you have not given it".

### D3. The service registry

*Context.* In compose, adding a service meant editing its compose file and *copying labels* so Traefik would
route to it, then trusting that logs, backups and monitoring "appear automatically" because of conventions
(data under `${DATA_DIR}`, Docker labels).

*Decision.* `homelab.services.<name>` is a typed registry (`modules/options.nix`). An entry says:

- `units`: systemd units that make the service up (monitored by Alloy, checked by the doctor);
- `route`: `{ subdomain, port }` (Traefik generates router, service and the `ts-only` middleware binding);
- `backup.paths` / `backup.exclude` (restic reads the union);
- `database` / `storage` (the doctor and the optional dumper read these).

The app modules fill it in; Traefik, restic, Alloy and the doctor only *read* it.

*Why.* It reproduces the compose repo's convention-driven ergonomics ("it appears in Arcane, Grafana Cloud
logs and the backups automatically") but with types and evaluation errors instead of naming conventions.
It also makes the security test above trivial: "every router has `ts-only`" is one `lib.all` because routers are
*generated*, so there is no code path that creates one without it.

*Cost.* One more concept to learn. Mitigation: it is about 80 lines and the README shows the whole contract.

*Rejected.* Letting each app module configure Traefik/restic/Alloy directly. That is what you get by default in
NixOS and it works, but then "which paths are backed up?" has no single answer, and forgetting one is silent.

### D4. Network isolation: from namespaces to a firewall plus evaluation-time guards (the big one)

*Context.* Compose made the admin plane tailnet-only by putting Traefik and AdGuard in the Tailscale
container's network namespace (`network_mode: service:tailscale`). "Mandatory by construction": no Tailscale,
no network. The public plane lived on a separate docker network with no route to the admin one.

*What native NixOS can and cannot do.* All native services share the host's network namespace. A
namespace-per-service design *is* possible with systemd (`PrivateNetwork=`, `NetworkNamespacePath=`) or with
`nixos-containers`, but each service would then need veth plumbing, per-service routes and NAT, which is the
complexity of Docker networking rebuilt by hand, for four services that are all on the same trust level
(the admin plane never separated them from each other either: Paperless, Jellyfin and Kuma shared
the one `admin` network).

*Decision.* Re-establish the *property* ("only reachable from the tailnet") with three layers:

1. **Default-deny firewall, ports opened on `tailscale0` only** (`modules/network/firewall.nix`):
   TCP 80/443 and TCP+UDP 53 for AdGuard. The only thing open globally is whatever the
   host file opens (sshd, by default).
1. **Loopback binds.** Everything Traefik proxies to listens on `127.0.0.1` (Paperless, Kuma, AdGuard
   UI, Alloy, Traefik's own API/metrics entrypoint, cloudflared metrics). Only Traefik and AdGuard's DNS
   face the network, and those are the firewall holes.
1. **`ts-only`** (`ipAllowList` on 100.64.0.0/10 and fd7a:115c:a1e0::/48) on every router: unchanged from
   compose, kept as defence in depth.

*And the part that replaces "by construction": evaluation-time enforcement.* Compose's CI checked "exactly
one published port". The equivalent here:

- A module assertion fails the build if any admin port (80, 443, DNS) appears in the *global*
  `networking.firewall.allowedTCPPorts/allowedUDPPorts`, and another if the firewall is disabled.
- `tests/invariants.nix` (run by `nix flake check`) asserts that every router carries `ts-only` and is TLS-only,
  every upstream is loopback, Traefik's API entrypoint is loopback, no secret path is in the store, and
  Tailscale state is excluded from backups.
- A duplicate-port assertion (`homelab.ports`) replaces the isolation Docker gave for free: two services can
  no longer collide silently, because they now share one port space.

I tested these by breaking each one on purpose (open 443 globally; disable the firewall; duplicate a port).
Each produced a readable error. See section 7.

*What is genuinely weaker.* The firewall is now a single point of failure for the "tailnet only" property. In compose,
removing a firewall changed nothing because nothing was published. Here, a service that binds `0.0.0.0` (Traefik,
AdGuard, Jellyfin) is protected only by the firewall rules. That is why the firewall is
asserted, why admin ports cannot be opened globally by accident, and why `homelab-doctor` lists every
non-loopback listener so you can eyeball it. Jellyfin is the notable case: it binds all interfaces and
has no option to change that from Nix. The default-deny firewall is what hides it (see D11).

*Rejected.*

- **Per-service network namespaces**: described above; high complexity for little isolation gain at this trust level.
- **Bind to the tailnet IP** so the service has "no network" without Tailscale: the address is not known at
  evaluation time (it is assigned by Tailscale), and binding before the interface exists makes services fail to
  start in the wrong order. A firewall rule on the *interface name* has none of these problems.
- **systemd `IPAddressDeny=any` + `IPAddressAllow=100.64.0.0/10`** on Traefik/AdGuard: elegant, but it filters
  egress too, and both need to talk to the internet (ACME DNS-01 and upstream DNS).

### D5. Keep Traefik (and what changed about it)

*Decision.* Keep Traefik, using `services.traefik`. Replace the Docker provider and labels with a single
*file provider* generated from the registry. Remove the Docker socket and `docker-socket-proxy`.

*Why keep it.* Behaviour parity: wildcard certificate via DNS-01, the `ts-only` middleware, the dashboard at
`traefik.<admin>`, Prometheus metrics. The alternatives are real (below) but would change *what the system is*
rather than *how it runs*.

*What changed.*

- **No Docker provider** → no socket → no socket-proxy. In compose, Traefik needed API access to Docker to
  discover containers; natively the registry is the discovery source and it is resolved at build time.
- **Static config comes from `staticConfigOptions`.** The nixpkgs module runs `envsubst` over the static file
  whenever `environmentFiles` is set (to inject secrets). I kept secrets *out* of the static file (the Cloudflare token
  reaches lego through the environment, which is how the compose version did it too), and I documented in the
  module that a literal `$` must never appear there.
- **API/ping/metrics on a loopback entrypoint** (`127.0.0.1:8080`) instead of inside the Tailscale container's
  namespace. Alloy scrapes it there.
- **ACME staging switch** (`homelab.acme.useStaging`) for first deploys, to stay clear of Let's Encrypt rate
  limits. Compose had none; an iterative NixOS workflow makes re-issuing more likely, so it is worth having.

*Rejected.*

- **nginx or Caddy + `security.acme`**: this is the most idiomatic NixOS answer (the ACME module does wildcard
  DNS-01 with lego natively, with renewal units). It would also be simpler. I did not choose it because
  Traefik is one of the services you listed and the wildcard/`ts-only`/dashboard behaviour you have is
  Traefik's. If you ever want to simplify, this is the first swap I would make; the registry makes it a
  one-file change because routes are data.
- **Keeping the Docker provider with Podman/Docker for just Traefik**: reintroduces a container runtime to
  discover things that are known at build time.

### D7. Secrets: sops-nix, age key file, and where each value lives

*Decision.* sops-nix. Secrets decrypt at activation into `/run/secrets` (tmpfs), root-owned `0400`,
and are consumed in one of three ways, chosen per consumer:

| Consumer wants | Mechanism | Example |
|---|---|---|
| a file path | `config.sops.secrets."x".path` | Paperless admin password, Tailscale auth key |
| a systemd credential | `LoadCredential=` | Cloudflare token for the DNS updater |
| `KEY=value` in an environment file | `sops.templates` (rendered with placeholders) | `CF_DNS_API_TOKEN` for Traefik, `PAPERLESS_DBPASS`, `GCLOUD_API_TOKEN`, `TUNNEL_TOKEN` |

*Why this is better than `.env`.* In compose, every secret sat decrypted in one plaintext `.env` (mode 0600) on
the host's disk and was injected as container environment variables, readable via `docker inspect`. Here nothing
is decrypted to persistent storage, each secret has its own file, and units only receive the ones they use
(`LoadCredential` scopes a file to a single unit).

*Disaster recovery parity.* `homelab.secrets.ageKeyFile` defaults to `/var/lib/sops-nix/key.txt`: the one
file you keep in your password manager, exactly like `~/.config/sops/age/keys.txt` in compose. The host's SSH
key is *also* accepted by sops-nix (its default), which gives you the alternative flow of re-keying to the
host's identity; both work at once.

*`restartUnits`.* Every secret and template declares which units to restart when it changes. Without this,
rotating a token in sops and deploying updates the file but leaves the service running with the old one
until something else restarts it; a classic sops-nix surprise.

*What is deliberately **not** a secret.* Grafana user IDs and URLs live in plain Nix in the host file. They identify
resources, they do not authenticate. They *will* be in your git history, so don't publish the repo if you consider
their existence sensitive (the token is safe either way). The compose repo kept these in the encrypted `.env`; I moved
them out so that diffs and review of host configuration are readable.

*The placeholder file.* `secrets/homelab.yaml` ships encrypted to a throwaway key whose private half I deleted.
That is intentional: the flake evaluates out of the box (sops-nix needs the file to exist) and fails at *activation*,
not silently, if you forget to replace it. `nix run .#init` replaces it.

*Rejected.* **agenix** (equally good; sops gives one multi-secret YAML, nested keys and templates, and keeps
your existing SOPS+age workflow and muscle memory). **Secrets in the Nix store** (world-readable; never).

### D9. Paperless-ngx

*Decision.* `services.paperless` with its embedded **SQLite** database, documents on local disk.

- **Redis is stricter than before.** The module provisions `redis-paperless` on a *unix socket* shared by
  group. Compose had Redis on an `internal: true` docker network; a unix socket is not on any network at all.
  `save = [ ]` reproduces `--save "" --appendonly no` (nothing persists; it is a task queue).
- **SQLite, selected by leaving things out.** Paperless picks PostgreSQL only if `PAPERLESS_DBHOST` is set;
  otherwise it uses `<dataDir>/db.sqlite3` (read from its `parse_db_settings`). So the module sets no database options at all,
  and an invariant fails the build if `PAPERLESS_DBHOST` or a non-SQLite engine ever appears. Paperless opens the file in
  **WAL mode** (`PRAGMA journal_mode=WAL`, busy timeout 5 s), which is exactly why it is never backed up as a plain file (D13).
  The trade-off: SQLite allows one writer at a time. For a single-household Paperless that is fine; heavy bulk imports are
  the case to watch.
- **Secret key** is generated by the module into `dataDir` on first start (and so is in the backup). I did not
  override it with sops: losing it logs people out, it does not lose data, so the extra moving part
  is not worth it.
- **OCR languages are automatic.** The module builds Tesseract with exactly the languages named in
  `PAPERLESS_OCR_LANGUAGE` (split on `+`). In Docker you also had to install the packs. Natively, changing
  `ocrLanguage` triggers a rebuild of the Paperless package, so the first switch after changing it is slower.
- **Behavioural difference: admin password.** Compose created the admin "on first start only". The nixpkgs
  module compares `user:password` with a state file and **re-applies the password whenever the sops value
  changes**. That is more declarative (rotation by editing sops) and it means a password changed in the UI will
  be overwritten the next time the sops value changes. Treat the sops value as the source of truth.
- **Consume directory.** `/var/lib/paperless/consume` is owned by the `paperless` user. To drop scans from your
  own account, set `services.paperless.consumptionDirIsPublic = true` (world-writable) or add your user to the
  `paperless` group. I did not pick for you.

### D10. AdGuard Home

*Decision.* `services.adguardhome` with declarative `settings` and `mutableSettings = true`.

- **No wizard, no "port 3000" gotcha.** Compose needed you to complete the setup wizard and set the admin
  port to 3000 because Traefik's file provider hard-coded it. Declarative settings mean AdGuard starts configured:
  DNS on 53, UI on `127.0.0.1:3002`, Traefik routes `dns.<admin>` to it. (D4's port table
  exists to catch exactly this kind of collision.)
- **Mutable on purpose.** Nix-supplied values win on every restart; everything else you configure in the UI
  (filters, rewrites, clients) persists in `/var/lib/private/AdGuardHome`, which restic backs up.
- **Regression to know about:** the wizard also created an admin *user*, so the UI had its own login.
  Declarative settings do not create one, and the password hash would be stored in the Nix store if I
  put it in `settings`. Today the UI is protected by the tailnet ACL, the firewall and `ts-only`, but has no
  login of its own. If you want one, either set a user in the UI after first start (it persists; Nix does not
  overwrite `users`), or restore your existing `AdGuardHome.yaml` (OPERATIONS.md).
- **systemd-resolved** binds `127.0.0.53:53`, which blocks AdGuard from binding `:53`. NixOS has resolved off
  by default; the module emits a *warning* (not an error: you may have disabled the stub) if you turned it on.

### D11. Jellyfin and Uptime Kuma

- **Jellyfin** is kept private (Cloudflare's terms restrict streaming video through its proxy; unchanged).
  `JELLYFIN_PublishedServerUrl` is set as before. GPU transcoding is one option that adds the `video` and
  `render` groups; drivers are host-specific and stay in the host file (the same split as
  `compose.override.yml`). **Jellyfin listens on all interfaces** and cannot be told otherwise from Nix: its bind
  settings live in its own `network.xml`. It is therefore protected by the firewall alone, with Traefik on
  `127.0.0.1:8096` as the only intended path. This is the case D4 calls out.
- **Uptime Kuma jumps from v1 to v2.** The compose file pins `louislam/uptime-kuma:1`; nixpkgs ships 2.x. That
  is a major version with a database schema change. For a *new* install there is nothing to do. For an
  existing one, copy `kuma.db` first and read upstream's v1→v2 migration notes, or accept recreating the
  monitors (usually minutes of work). I did not try to build a v1 package: running an upstream-EOL major for
  the sake of parity is the wrong trade.

### D12. Observability

*Decision.* The nixpkgs Alloy unit, a real `config/alloy/config.alloy` file (not an inline string, so you can
`alloy fmt` and review it), two build-time substitutions, and the same Grafana Cloud destinations.

| Compose | Native | Notes |
|---|---|---|
| `prometheus.exporter.unix` with `/host/*` mounts | same exporter, default paths, **plus** the `systemd` collector | The host is the host now: no `rootfs_path`/mounts. The systemd collector is new: per-unit state and restart counts for the services in the registry |
| cAdvisor (`docker_only`) | cAdvisor with `docker_only = false`, `raw_cgroup_prefix_allowlist = ["/system.slice/"]` | Every systemd service is a cgroup, so CPU/memory/IO per *service* replaces per-container metrics |
| Traefik at `tailscale:8080` | `127.0.0.1:8080` | |
| Docker log discovery (labels `container`, `service`, `stack`, `host`) | `loki.source.journal`; labels `unit`, `service` (unit minus `.service`), `level`, `syslog_identifier`, `host` | No `stack` label: there is no equivalent. Grafana's Linux integration uses `unit`, so the dashboards line up |

- **Cardinality.** The `systemd` collector's `unit_include` is generated from the registry, so only the units
  you actually run are exported (plus Alloy, restic and `homelab-*`). The compose README warned about free-tier
  active-series usage; this keeps the default well inside it by construction.
- **Credentials split.** Endpoints and user IDs go in the unit's environment from plain options; only the
  API token comes from sops. The config file is identical in shape to the original (`sys.env(...)`).
- **Telemetry off** (`--disable-reporting`), mirroring `ARCANE_ANALYTICS_ENABLED=false`.
- **The Alloy config is validated** with the real Alloy 1.16.0 `validate` command, both in my checks and in
  the CI workflow, so a typo in a component argument fails on a PR rather than on the host.
- **Not verified on a running host:** that cAdvisor's cgroup mode behaves without Docker present. The
  config is valid and the component supports `docker_only = false`, but I could not boot a host in my
  environment (section 7). If it complains, remove that one `prometheus.exporter.cadvisor` block and its
  scrape; everything else is independent.

### D13. Backups

*Decision.* Two `services.restic.backups` units that reproduce the three crons:

- `homelab`: nightly at 03:00, `--tag homelab`, `Persistent = true` so a missed night (machine off) runs at next boot.
- `homelab-maintenance`: Sundays 04:00, **no paths**. The nixpkgs restic module skips the `backup` step when
  there are no paths and still runs `forget --prune` and `check`, which gives the original's weekly prune and
  check in a separate unit, with retention 7 daily / 4 weekly / 6 monthly.

*Paths come from the registry, not a hand-kept list.* Each app contributes the directories that hold its state;
`tests/invariants.nix` verifies that the nightly job covers every registered path. Exclusions mirror the
original: Tailscale state (a restored machine must be a *new* node, so cloning an identity is impossible) and
Alloy's WAL are simply never registered.

*`DynamicUser` services live under `/var/lib/private/`.* Uptime Kuma and AdGuard use `DynamicUser`, so
`/var/lib/uptime-kuma` is a symlink to `/var/lib/private/uptime-kuma`. restic stores a symlink as a symlink;
backing up the symlink would silently back up nothing. The registry lists the real paths, and this is
the sort of thing that goes wrong quietly, hence the comment next to each.

*SQLite databases are snapshotted, never copied.* Every database in this deployment is an embedded SQLite file
(Paperless `db.sqlite3`, Uptime Kuma `kuma.db`, Jellyfin's `data/*.db`), and a plain file copy of a live SQLite database
is the classic way to get a backup that looks fine and is not. Paperless and Uptime Kuma open their databases in **WAL mode**
(verified in their source: `PRAGMA journal_mode=WAL` and `journal_mode = WAL`), where recent commits live in `<db>-wal` until a
checkpoint. Two experiments, run against the same SQLite engine the apps use:

| Experiment | Raw file copy | Snapshot (`VACUUM INTO`) |
|---|---|---|
| 1500 committed rows, 500 of them still only in the `-wal` | **1000 rows, `integrity_check` = ok**: 500 commits lost, nothing flags it | 1500 rows |
| 12 copies taken under ~3,000 transactions/s | **7 of 12 unreadable or corrupt** | 0 failures in 8 runs; every snapshot atomic (each transaction writes one row to two tables, and the two counts always matched) |

The first row is the important one: an integrity check on the *copy* cannot tell you it is incomplete.

*How it works* (`modules/backup.nix`, all driven by the registry's `backup.sqlite`):

1. Before each restic run, `homelab-sqlite-backup` takes a snapshot of every registered database into
   `/var/lib/homelab-backups/sqlite`, mirroring each database's absolute path, while the application keeps running.
1. restic **excludes** the live file and its `-wal`/`-shm`/`-journal` companions (the exclude list is generated from the same
   registry entries) and backs up the snapshots instead. A test with the real restic confirmed both halves: the live files are
   absent from the repository, the staging copies are present, and the anchored patterns do not swallow the staging mirror.
1. A snapshot that fails never cancels the file backup (your documents still get backed up), but it is never silent either:
   the snapshot unit fails, and restic's cleanup step then fails the backup unit as well (`is-failed` check), which is what
   `systemctl --failed`, `homelab-doctor` and Alloy's unit-state metric all see.

*Why `VACUUM INTO` and not `.backup`.* `.backup` is the obvious tool and I wrote the first version with it. Under sustained writes
it **starved**: the shell copies in 100-page steps and restarts whenever another process writes in between, so it took 19 seconds
and only finished when the writer stopped. `VACUUM INTO` runs in one read transaction: 0.4 to 1.3 seconds under the identical load,
and the snapshot comes from the middle of the write stream, which is exactly what you want. Its output is also a plain single-file
database, so nothing but the snapshot ever sits in the staging directory (the `.backup` output inherited WAL mode, and even a
read-only check on it created `-wal` and `-shm` files that restic would have stored as junk).

*Details that exist because a test showed they were needed:*

- **Everything excluded is represented in staging.** The exclude pattern for Jellyfin is a glob (`data/*.db`), which cannot tell a
  SQLite file from anything else named `.db`. A non-SQLite match is therefore *copied as a plain file* rather than skipped; skipping
  it would have excluded it from the file backup and from the snapshots: backed up nowhere. (A first version had exactly that hole.)
- **A missing database is not a failure.** On a fresh install a service may not have created its database yet; the run notes it and
  succeeds.
- **A failed run changes nothing.** Each snapshot is written to a temporary name and renamed into place only after
  `PRAGMA quick_check` passes, so the previous good snapshot survives a bad night byte for byte (tested by corrupting a live database).
- **The source is opened read-only and is never modified.** The unit runs as root so it can read every service's files; SQLite
  creates `-wal`/`-shm` with the *owner of the database file*, so the owning service is not locked out. Snapshots are `0600`.
- **Not every `.db` file is SQLite.** AdGuard's `stats.db` and `sessions.db` are bbolt files, so they are not in `backup.sqlite` and
  are copied live like any file. They are statistics, not data you cannot lose. If you want them consistent too:
  `homelab.backup.quiesceServices = [ "adguardhome" ]`. That option is no longer needed for SQLite.
- **Cost.** Snapshots are full, compacted copies, so staging needs free space roughly equal to your databases. restic deduplicates
  between nights, so the repository does not grow by that much.

*Restore* is a second helper generated from the same registry, `homelab-sqlite-restore`: after
`restic-homelab restore latest --target /` it copies each snapshot back to the path its service expects, takes ownership from the
destination directory, removes any stale `-wal`/`-shm` (a leftover WAL next to a restored database would be replayed into it) and
**refuses to run while any of those services is active**, because overwriting a database under a running application corrupts it.
I rehearsed the whole disaster path with the real restic (wipe, restore, helper): all databases came back consistent, owned by their
service users, and a service user could open one, switch it back to WAL and write.

*The Neon/restic restore skew is gone.* The compose version had a Postgres database at Neon and documents in restic, which can be
restored to different moments (its docs flagged this). With everything local, one restic snapshot is one consistent point in time.
The price is the loss of Neon's own redundancy: **restic is now your only copy**, so point `homelab.backup.repository` somewhere that is
not this machine.

*Default repository is local.* It protects against mistakes, not against losing the machine, like the original.
The option's description says so; point it at an external disk or remote.

### D14. DNS record for `*.<admin>`

*Decision.* `homelab-admin-dns` (oneshot, ordered after `tailscaled-autoconnect`) ports `cf-admin-dns.sh`: read the
tailnet IPv4, upsert the wildcard A record (DNS only, TTL 120, never proxied). It runs at boot, at every
activation where the unit changed, and on a daily timer with jitter. Failures retry after 30 s.

*Why a service instead of a command.* Compose required a human to remember `make dns-admin` after every move to a
new box ("new node, new IP"). A rebuilt NixOS host fixes its own record. That removes a step from the disaster-recovery
runbook rather than reproducing it.

*Details.* Runs as a `DynamicUser` with the standard sandbox; the Cloudflare token is delivered as a credential and
passed to `curl` through a config on stdin, so it never appears in a process listing. (The original ran the same
logic inside a throw-away `alpine` container started with `docker run`; with no Docker, it is a plain unit.)

### D15. The public plane (Cloudflare Tunnel): the isolation that does *not* port 1:1

*Decision.* `homelab.public.enable` runs `cloudflared tunnel run` as a hardened `DynamicUser` unit with the token from
sops. Routes are still managed in Cloudflare's dashboard, exactly as before. Off by default.

*What is lost.* In compose the tunnel sat on a docker network that physically could not reach Traefik, Arcane, AdGuard
or the databases, so a mistaken dashboard route ("never point a route at Traefik…") simply failed. Natively,
`cloudflared` runs in the host network namespace and a route to `http://127.0.0.1:3000` would work. The compose
rule "never route to admin services" is again a human rule rather than a technical one.

*What I recommend instead, in order:*

1. **Publish things from `nixos-containers` or a microVM with their own network namespace**, not from the host, if they are
   exposed to the internet. That restores real L3 separation for the apps that need it, still as systemd units.
1. **Switch to a locally-managed tunnel** (credentials file + `services.cloudflared.tunnels.<id>.ingress` in Nix). Routes
   then live in git, are reviewed like code, and you can add an assertion that no ingress target is in the admin
   port set. I did not make this the default because the compose repo uses token-mode tunnels and the dashboard
   workflow, and because the DNS CNAME for each hostname still has to be created.
1. An nftables rule that restricts the `cloudflared` user to an allow-list of loopback ports. It works, but it is
   security code I could not test here (no netfilter in my sandbox), so I did not ship it untested.

Nothing in the flake needs the public plane. It exists for parity.

### D16. Dropped: Arcane, Docker, and the socket proxy

*Decision.* No Docker anywhere, so no Arcane (a Docker UI), no `docker-socket-proxy`, and Alloy no longer needs the
socket.

*Why this is an improvement worth the loss.* In the compose files, Arcane mounts the Docker socket read-write
(which is root on the host), `docker-socket-proxy` and Alloy mount it read-only, and Arcane has a break-glass port
on `127.0.0.1:3552`. That is why Arcane was tailnet-only. Removing the Docker daemon removes the socket, the proxy
and the break-glass port together.

*What replaces what Arcane gave you:*

| You used Arcane for | Now |
|---|---|
| Seeing container state and stats | `systemctl status`, `homelab-doctor`, Grafana (per-service cgroup metrics) |
| Logs | `journalctl -u paperless-web -f`, Grafana Cloud logs (`{unit="paperless-web.service"}`) |
| A shell in a container | The services run on the host; `sudo -u paperless …` or `systemd-run` |
| One-off projects | Out of scope; run them as a NixOS service or a `nixos-container` |
| Break-glass UI when DNS/Tailscale is broken | SSH to the host (always open on the LAN) |

If you want a web UI, `services.cockpit` is a reasonable optional add; I left it out because it is a new service
with its own attack surface rather than part of "the same services".

### D17. Updates, rollback and CI

- **Updates.** `nix flake update` (a PR, a cron, or `make update`) replaces Renovate; `make diff` shows exactly which
  packages and units would change *before* you deploy (`nvd`). Digest pinning is inherent: `flake.lock` pins nixpkgs by
  hash, and every package in it is built from fixed inputs.
- **Rollback.** Every `switch` creates a boot-menu generation. A broken deploy is undone with
  `nixos-rebuild switch --rollback` or by choosing the previous entry at boot. Compose had no equivalent for
  "the new image broke it and I also changed three env vars".
- **Automatic upgrades are not enabled.** The compose repo updates when *you* run `make update`; I kept that
  contract. `system.autoUpgrade` is two lines if you want it.
- **CI** (`.github/workflows/check.yml`): `nix flake check` (evaluates both architectures, runs the invariants, builds
  and therefore shellchecks the scripts), builds the host closure, validates the rendered Alloy pipeline, and runs
  statix/deadnix as advisory. A weekly schedule catches upstream breakage when nothing changed in your repo.

### D18. Things I chose not to do

- **Disko / partitioning.** `hardware-configuration.nix` is a placeholder. Disk layout is a decision about *your*
  hardware, and `nixos-anywhere` + `nixos-generate-config` cover it; I did not guess.
- **Multi-host, impermanence, microVMs.** Real directions, none implied by "the same services".
- **A NixOS VM test.** The sandbox I worked in has no KVM and no binary cache, so I could not run one. A VM test
  could also not exercise Cloudflare or Tailscale without mocking both. See section 8.
- **Hardening beyond upstream defaults.** I rely on the sandboxing in the nixpkgs units and applied a strict
  profile to the units I wrote. I deliberately did not layer extra `serviceConfig` onto upstream units without being
  able to run them: an over-tight sandbox is an outage, and I could not test one.

### D19. Target: Incus/LXC system containers

*Context.* You may run this in an Incus (or LXD / Proxmox LXC) system container rather than on a machine.

*Decision.* One shared host configuration, two thin target files. `flake.nix` composes `hosts/homelab` with either
`hardware-configuration.nix` (`homelab`) or `incus.nix` (`homelab-incus`), and `tests/invariants.nix` runs against **both**, so
the security properties hold for the container variant as well. The container file contains only what a container actually
changes: the nixpkgs LXC module, tmpfs secrets, and the reverse-path filter (reasons in OPERATIONS.md §9).

*Why a second output rather than "just add this to the host".* The same file cannot be both: a machine needs a bootloader and
`fileSystems`, a container must have neither (`boot.isContainer`), and the LXC module is what keeps the config across restarts
by repointing `/sbin/init`. Selecting the target in the flake keeps the shared part free of conditionals.

*What does not carry over unchanged.*

- Everything the NixOS config *cannot* grant itself: nesting, the TUN device and the host's netfilter live in Incus, so they are
  documented as prerequisites rather than hidden. Userspace Tailscale is not an option: it creates no `tailscale0`, so the whole firewall
  model of D4 would match nothing.
- **Isolation is now layered differently.** The firewall still decides tailnet-only access, now inside the container's own
  namespace; Incus's bridge adds a layer in front (NAT by default). On the other hand, the container shares the host kernel, so
  it is a weaker boundary than a VM, and the unprivileged user-namespace mapping is what stands between a root-in-container
  compromise and the host. For anything you publish to the internet (D15), prefer a VM or a separate container.
- Host-level metrics describe the container's view (lxcfs), and the in-container restic repository is only as durable as the
  container (mount storage).

*Verification.* Evaluated and invariant-checked; the values I inspected: `boot.isContainer = true`, no bootloader, no
`fileSystems`, `sops.useTmpfs = true`, admin ports on `tailscale0` only, SSH the only globally open port, no warnings. **Not run**:
I had no Incus host, so nesting, TUN, netfilter and lxcfs behaviour are from the documentation and module source, not from
a running container. Treat the first start as the test (`incus exec homelab -- homelab-doctor`).

______________________________________________________________________

## 6. The ledger: what got better, what got worse

**Better**

| | Why |
|---|---|
| No root-equivalent daemon | No Docker socket held by Arcane, Alloy or a proxy; no break-glass port |
| Per-service users and sandboxes | In compose, Forgejo, Paperless, Jellyfin and Arcane all ran as the *same* host `PUID`, so everything they wrote to disk shared one identity. Now each service has its own user and the sandboxing its nixpkgs unit ships (it varies per service: private `/tmp`, `ProtectSystem`, restricted address families and so on); the units I wrote use a strict profile |
| Secrets never touch persistent disk decrypted | Was: plaintext `.env` (0600) on the host, injected into container environments |
| Guarantees are tested, not documented | Invariants and assertions run on every `nix flake check`; I broke each on purpose to prove it fires |
| Atomic deploys and one-command rollback | Generations, `--rollback`, `make diff` before `make switch` |
| One lock file for everything | `flake.lock`, versus per-image digests plus host packages plus Ansible |
| Fewer manual steps in DR | DNS self-heals; no `bootstrap.sh`; one `nixos-anywhere` command for a bare machine |
| Redis off the network | Unix socket instead of an internal docker network |
| Declarative AdGuard setup | No wizard, no "set the port to 3000" |
| No external database or object storage | No Neon credentials, no TLS-to-database, no restore skew between a database and the files it describes: one restic snapshot is one point in time |
| SQLite backups that cannot silently lose data | Snapshots instead of file copies, tested under load and through a disaster-recovery rehearsal (D13) |

**Worse (or merely different, but you should know)**

| | Detail | Mitigation |
|---|---|---|
| NixOS only | The compose repo ran on any Linux distro (its README's "Going further" names this trade) | None needed if you mean to move; otherwise keep the compose repo |
| Plane isolation is policy, not topology | D4, D15 | Firewall + assertions + invariants; containers for anything internet-facing |
| AdGuard UI has no login of its own | D10 | Add a user in the UI, or restore your old `AdGuardHome.yaml` |
| Uptime Kuma 1 → 2 | D11 | Fresh start or follow upstream migration; back up first |
| Paperless admin password is re-applied from sops | D9 | Treat sops as truth |
| restic is now the only copy of your data | The databases used to have Neon's own redundancy | Point `homelab.backup.repository` off this machine; run `restic-homelab check` and rehearse a restore |
| Paperless on SQLite: one writer at a time | D9 | Fine for one household; watch heavy bulk imports. Paperless supports PostgreSQL if you outgrow it |
| Changing OCR language rebuilds a package | D9 | Do it once |
| Single tailnet identity | The host *is* the node; the extra `homelab-*` container node is gone | Simpler: ssh-over-tailnet and the admin plane are the same node |
| No Arcane | D16 | `journalctl`, `systemctl`, `homelab-doctor`, Grafana |
| Requires Nix literacy to change things | `docker compose up` is easier to improvise with | The registry and the docs keep common changes to a few lines |

______________________________________________________________________

## 7. Verification status (read this)

I worked in a sandbox with a Nix evaluator and no ability to build NixOS closures, boot a VM, or reach
Cloudflare, Tailscale or Grafana. So the honest split is:

**Verified by running it**

| Check | How | Result |
|---|---|---|
| The whole NixOS configuration evaluates | `nix eval …config.system.build.toplevel.drvPath` with nixpkgs 26.05 + sops-nix, every option type-checked, every assertion evaluated | pass |
| `nix flake check --all-systems --no-build` | evaluates packages, apps, devShells, formatter, checks, for x86_64 and aarch64 | pass, no warnings |
| Invariants (`tests/invariants.nix`) | asserted at evaluation | pass |
| The guards actually fire | broke them on purpose: open port 443 globally → build error naming the port; disable the firewall → error; duplicate port → error. Also: adding a *non*-colliding port works | all three fail correctly, the benign one passes |
| Generated configuration is what I intend | inspected the evaluated Traefik routers/upstreams/static config, firewall rules, restic units, Paperless/Redis/Tailscale values | matches the design |
| Shell scripts | extracted the *generated* scripts from the instantiated derivations (DNS updater, SQLite snapshot and restore helpers, doctor, `init`) and ran `shellcheck` on each. Shellcheck proved *not* to be enough: it passed a `$${…}` escaping slip that only the runtime test caught | clean, after fixes |
| SQLite snapshots under load | the **real generated script**, real `sqlite3` 3.45.1, three WAL databases taking ~3,000 transactions/s each, 8 runs, atomicity checked with a two-table invariant | every snapshot atomic and valid, 0.4 to 1.3 s each |
| Control for the above | plain `cp` of the same live database, 12 tries | 7 of 12 unreadable or corrupt, so the test can fail |
| Failure semantics | corrupted a live database, ran the script | exit 1, previous snapshot byte-identical, other databases still snapshotted, no leftovers |
| Edge cases | database not created yet; non-SQLite `.db` file; file name containing a quote | success with a note; copied as a plain file; snapshotted correctly |
| restic include/exclude | real restic 0.18.1 with the exact paths and exclude list the config generates, over a tree with live databases | live databases and `-wal`/`-shm` absent from the repository, staging snapshots present, ordinary files present |
| Disaster-recovery rehearsal | wipe, `restic restore`, `homelab-sqlite-restore` (with a stub that makes a service look active, and users 701/702/703) | refuses while running; restores consistent databases owned by the right users; the service user can open one, switch back to WAL and write |
| The doctor's SQLite section | ran the generated section in three states | correct in healthy, failed-and-stale, and empty |
| Alloy pipeline | rendered with the registry-derived unit list and ran Alloy 1.16.0 `validate` | pass |
| The Alloy placeholder bug | `replaceVars` fails the *build* on a stray `@…@`; evaluation does not catch it. I found a comment containing one and fixed it | fixed |
| Escaping of the Alloy regex | printed what Nix emits (`\\.service`) | correct |
| Package versions in D1 | read from the locked nixpkgs | as listed |

**Not verified (no way to do it here); treat as "reviewed, not run"**

- Building the closure and booting it. CI builds the closure; a first `make test` on the real host is the real test.
- Anything that talks to the outside: Cloudflare API calls, ACME issuance, Tailscale login, Grafana ingestion.
- `homelab-doctor` against live services (only its SQLite section was exercised, in isolation).
- The snapshot unit **under systemd**: its sandbox (`ProtectSystem=strict` with the source directories as `ReadWritePaths`) and
  running as root. I tested the script, not the unit. A too-tight sandbox would show up as a failed `homelab-sqlite-backup`
  on the first `make test`, and the doctor reports it.
- That a failing restic cleanup command marks the backup unit failed. This follows from systemd's documented `ExecStopPost`
  behaviour; I did not run systemd.
- The three real applications' databases. Their file names and Paperless/Kuma's WAL mode come from upstream source; Jellyfin's
  journal mode and file list I did not verify, which is why its registration is a glob filtered at runtime.
- SQLite version: I tested with 3.45.1; nixpkgs ships a newer one (`VACUUM INTO` needs 3.27 or later).
- cAdvisor in cgroup mode without Docker (D12).
- The restic quiesce hooks.

The first deploy is therefore not "trust me" but "run `make test` (activates without becoming the boot
default; a reboot undoes it), then `sudo homelab-doctor`". OPERATIONS.md walks through it.

______________________________________________________________________

## 8. Where I would go next

1. **A `nixosTest` VM test** with the external dependencies mocked (a fake Cloudflare API, Tailscale as a plain
   interface). It would turn the "not verified" list above into assertions (the snapshot unit under real systemd
   first of all), and is the best next investment.
1. **Locally-managed Cloudflare tunnel** with ingress in Nix and an assertion that no ingress target is an admin
   port (D15), then drop token mode.
1. **Containers for anything you publish**, via `nixos-containers` with a private network.
1. **Swap Traefik for `services.nginx` or Caddy + `security.acme`** if you ever want the smallest possible
   surface (D5); the registry makes it a one-file change.
1. **Monitoring alerts as code** (Grafana Cloud rules or Alloy `prometheus.relabel` filters) so alerting lives in git
   as the rest does; the compose repo left this to the Grafana UI.
