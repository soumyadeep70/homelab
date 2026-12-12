#!/usr/bin/env bash
# Runs once, after the dev container is created. Idempotent: safe to re-run by hand.
set -euo pipefail
cd "$(dirname "$0")/.."

# The Nix daemon is started by the feature's entrypoint, concurrently with VS Code attaching. Wait for it.
for _ in $(seq 1 60); do
  [ -S /nix/var/nix/daemon-socket/socket ] && break
  sleep 1
done
[ -S /nix/var/nix/daemon-socket/socket ] || {
  echo "nix-daemon did not come up (see /tmp/nix-daemon.log); try: sudo nix-daemon &" >&2
  exit 1
}

# Bind mounts are owned by a different uid than `vscode`; both git and Nix refuse such repositories otherwise.
git config --global --add safe.directory "$PWD"

# Install the tools from this repo's pinned flake
if grep -q 'homelab-dev-tools' < <(nix profile list 2>/dev/null); then
  echo "dev tools already installed"
else
  nix profile add ".#dev-tools"
fi

# Warm the cache: fetches nixpkgs and sops-nix so the first `nix flake check` is not a cold start.
nix flake metadata >/dev/null || echo "warning: could not prefetch flake inputs (offline?)" >&2

cat <<'MSG'

Ready. Useful next steps:
  make check            evaluate everything, run invariants        (no build, no VM, a minute or two)
  nix fmt               format all Nix files
  nix develop           shell with the same tools as the editor
Note: flakes only see files git knows about; run `git add` for new files before `make check`.
MSG
