# homelab-nix

The docker-compose homelab, rebuilt as a NixOS flake: **the same services, as native systemd units,
configured through NixOS options.** No Docker, no compose files, no `.env` on disk.

> Admin things are reachable **only over Tailscale**. Internet-facing things go **only through
> Cloudflare Tunnel** (optional, off by default). The only port open to the world is your SSH port.

| | Admin plane (tailnet only) | Public plane (optional) |
|---|---|---|
| Services | Forgejo, Paperless-ngx, Jellyfin, Uptime Kuma, AdGuard Home, Traefik UI | nothing by default |
| Reach it via | `https://<name>.<homelab.domain.admin>` + git over SSH | Cloudflare Tunnel |
| Entry | Tailscale → Traefik (wildcard TLS, Cloudflare DNS-01) | `cloudflared` (outbound only) |

Databases and Forgejo's object storage stay on **Neon**; Paperless documents and git repositories stay on
local disk and are backed up by **restic**; metrics and logs go to **Grafana Cloud** through **Alloy**.
Secrets live in **sops-nix** (age). That is the whole compose repo, minus the container runtime.

**Read [docs/DESIGN.md](docs/DESIGN.md) first if you want to know *why* anything is the way it is.**
Day-to-day and migration steps are in [docs/OPERATIONS.md](docs/OPERATIONS.md).

## What maps to what

| Compose version | This flake |
|---|---|
| `stacks/*/compose.yml` | `modules/**` (one NixOS module per component, `homelab.*` options) |
| Tailscale container + shared netns | `services.tailscale` + default-deny firewall, ports opened on `tailscale0` only |
| Traefik with Docker labels | `services.traefik`, routes generated from a service registry |
| Forgejo / Paperless containers | `services.forgejo` / `services.paperless` (+ Redis on a unix socket) |
| Jellyfin, Uptime Kuma, AdGuard | `services.jellyfin` / `services.uptime-kuma` / `services.adguardhome` |
| Alloy container + Docker socket | `services.alloy`, cgroup metrics and journald logs |
| restic container with three crons | two `services.restic.backups` units (nightly backup, weekly prune + check) |
| `.env` + `.env.enc` (SOPS) | sops-nix, secrets rendered to tmpfs at activation |
| `make dns-admin` | `homelab-admin-dns` unit + daily timer |
| `make doctor`, `make cloud-check` | `homelab-doctor` on the host |
| `bootstrap.sh` / Ansible | NixOS itself (`nixos-anywhere` for a bare machine) |
| Renovate digest pins | `flake.lock` |
| Arcane | dropped (it managed Docker; see DESIGN.md) |

## Quick start

```sh
git clone <your-repo> homelab-nix && cd homelab-nix

nix run .#init                          # age key, .sops.yaml, secrets/homelab.yaml (generated values filled in)
sops secrets/homelab.yaml               # replace every REPLACE_ME (Tailscale, Cloudflare, Grafana Cloud)
NEON_API_KEY=napi_... nix run .#neon-bootstrap   # prints Neon secrets + endpoints; paste them in
$EDITOR hosts/homelab/default.nix       # domains, Neon endpoints, Grafana URLs, your SSH key
nixos-generate-config --show-hardware-config > hosts/homelab/hardware-configuration.nix   # on the target

make check                              # evaluates everything, runs the invariants, shellchecks the scripts
make install TARGET=root@<ip>           # bare machine (wipes it!), or:  make switch  on an existing NixOS box
sudo homelab-doctor                     # on the host: services, tailnet, DNS, TLS, Neon, backups
```

Running in an **Incus/LXC container** instead? Use the `homelab-incus` output (`hosts/homelab/incus.nix`) and read
[OPERATIONS.md §9](docs/OPERATIONS.md#9-running-in-an-incus-container): it needs `security.nesting` and `/dev/net/tun` on the Incus side.

`secrets/homelab.yaml` as shipped is a **placeholder encrypted to a discarded key** so the flake evaluates
out of the box. `nix run .#init` replaces it with one encrypted to *your* key.

## Developing on a machine without NixOS

Open the folder in VS Code and choose **Reopen in Container** (needs Docker or Podman; Codespaces works too).
`.devcontainer/` installs Nix with flakes and then installs the tools from this repo's own pinned flake
(`nix profile install .#dev-tools`: `nil`, `nixfmt`, `shellcheck`, `sops`, `age`, `statix`, `deadnix`, `nvd`,
`nixos-anywhere`, `make`), so your editor uses the same versions as CI. `.vscode/settings.json` turns on format-on-save for
Nix, makes `secrets/homelab.yaml` and `flake.lock` read-only in the editor, and keeps `make` files on tabs.

```sh
make check      # evaluate everything + run the invariants (no build, no VM)
nix fmt         # format
nix develop     # the same tools in any terminal, with or without VS Code
```

Your sops age key is **not** mounted into the container by default: every extension in it could read it. An opt-in mount is
shown (commented) in `devcontainer.json`. Without Docker, `nix develop` on any machine with Nix gives you the same tools.

## Layout

```
flake.nix                 inputs: nixpkgs (nixos-26.05), sops-nix. Outputs: module, host, apps, checks
modules/
  options.nix             homelab.* globals, port table, and the SERVICE REGISTRY
  secrets.nix             sops-nix defaults (age key file)
  network/                tailscale, firewall, traefik, adguard, cloudflare-dns, cloudflared
  apps/                   forgejo, paperless, jellyfin, uptime-kuma
  observability.nix       Alloy -> Grafana Cloud
  backup.nix              restic (+ optional pg_dump of the Neon databases)
  doctor.nix              homelab-doctor
config/alloy/             the Alloy pipeline (a real .alloy file, two tokens filled in by Nix)
hosts/homelab/            shared host config (YOUR values) + hardware-configuration.nix (VM/metal) or incus.nix (container)
secrets/                  homelab.example.yaml (template) and homelab.yaml (sops-encrypted)
scripts/                  `init` and `neon-bootstrap` (packaged as flake apps)
tests/invariants.nix      security properties, checked at `nix flake check`
docs/                     DESIGN.md (decisions and reasoning), OPERATIONS.md (run it, move to it)
.devcontainer/ .vscode/   development environment for machines without NixOS
```

## Adding a service

Declare it once in the registry; ingress, backups, monitoring and the doctor pick it up.

```nix
# modules/apps/myapp.nix  (import it in modules/default.nix)
services.myapp = { enable = true; port = 9000; };

homelab.services.myapp = {
  units = [ "myapp" ];                                  # monitored + checked by the doctor
  route = { subdomain = "myapp"; port = 9000; };        # https://myapp.<admin domain>, behind ts-only
  backup.paths = [ "/var/lib/myapp" ];                  # (DynamicUser services: /var/lib/private/myapp)
};
homelab.ports.myapp = 9000;                             # add it to the port table so collisions are caught
```

Evaluation fails on a duplicate port, which is the replacement for Docker giving every container its own
network namespace.

## Requirements

A machine that can run NixOS (x86_64 or aarch64), `/dev/net/tun` available (not an issue on bare metal or
a normal VM; on LXC/VPS enable TUN), and the accounts the compose repo already needed: Tailscale,
Cloudflare (a zone + API token), Neon, Grafana Cloud. Nix with flakes on your workstation.
