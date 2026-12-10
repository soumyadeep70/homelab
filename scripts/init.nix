# `nix run .#init`: the native `make init` + `make secrets-keygen`.
# Creates the age key, wires its public key into .sops.yaml, and writes secrets/homelab.yaml with the
# secrets that can be generated already filled in. You fill in the rest with `sops secrets/homelab.yaml`.
{
  writeShellApplication,
  age,
  sops,
  openssl,
  gnused,
  coreutils,
}:
writeShellApplication {
  name = "homelab-init";
  runtimeInputs = [
    age
    sops
    openssl
    gnused
    coreutils
  ];
  text = ''
    [ -f flake.nix ] && [ -f .sops.yaml ] || { echo "run this from the root of the repository" >&2; exit 1; }

    key="''${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"
    if [ -f "$key" ]; then
      echo "age key exists: $key"
    else
      mkdir -p "$(dirname "$key")"
      age-keygen -o "$key" 2>/dev/null
      chmod 600 "$key"
      echo "!! created $key"
      echo "!! BACK IT UP in your password manager NOW. Without it, secrets/homelab.yaml is unrecoverable."
    fi
    pub="$(age-keygen -y "$key")"
    sed -i "s|age: .*|age: $pub|" .sops.yaml
    echo "public key set in .sops.yaml: $pub"

    out=secrets/homelab.yaml
    if [ -f "$out" ] && ! grep -q 'REPLACE_ME' <(SOPS_AGE_KEY_FILE="$key" sops --decrypt "$out" 2>/dev/null); then
      echo "$out already holds real values; not touching it. Edit with: sops $out"
      exit 0
    fi

    rand() { openssl rand -hex "$1"; }
    tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
    sed \
      -e "s|FORGEJO_SECRET_KEY_GENERATED|$(rand 32)|" \
      -e "s|FORGEJO_ADMIN_PASSWORD_GENERATED|$(rand 16)|" \
      -e "s|PAPERLESS_ADMIN_PASSWORD_GENERATED|$(rand 16)|" \
      -e "s|RESTIC_PASSWORD_GENERATED|$(rand 16)|" \
      secrets/homelab.example.yaml > "$tmp"
    rm -f "$out"
    cp "$tmp" "$out"
    sops --encrypt --in-place "$out"
    echo
    echo "wrote $out (generated: forgejo secret-key + admin password, paperless admin password, restic password)"
    echo "next:  sops $out        # replace every REPLACE_ME (Tailscale, Cloudflare, Grafana Cloud, Neon)"
    echo "       nix run .#neon-bootstrap    # creates the Neon projects and prints the Neon values"
    echo "!! also keep the generated restic password outside this machine: lose it and the backups are unreadable."
  '';
}
