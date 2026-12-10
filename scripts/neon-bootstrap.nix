# `nix run .#neon-bootstrap`: the native `make neon-bootstrap`.
# One Neon project per service. Instead of writing .env it prints two blocks: the secret values to paste
# into `sops secrets/homelab.yaml`, and the non-secret endpoints for hosts/<name>/default.nix.
{
  writeShellApplication,
  curl,
  jq,
  coreutils,
}:
writeShellApplication {
  name = "homelab-neon-bootstrap";
  runtimeInputs = [
    curl
    jq
    coreutils
  ];
  text = builtins.readFile ./neon-bootstrap.sh;
}
