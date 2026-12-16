# sops-nix wiring. Secrets are decrypted at activation into /run/secrets (tmpfs) and never enter the
# Nix store. Individual modules declare the secrets they need; this file only sets the defaults.
{
  config,
  lib,
  inputs,
  ...
}:
let
  cfg = config.homelab;
in
{
  imports = [
    inputs.sops-nix.nixosModules.sops
  ];

  options.homelab.secrets = {
    file = lib.mkOption {
      type = lib.types.path;
      example = lib.literalExpression "./secrets/homelab.yaml";
      description = "sops-encrypted YAML file holding every secret (see secrets/homelab.example.yaml).";
    };
    ageKeyFile = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/sops-nix/key.txt";
      description = ''
        Where the age *private* key lives on the host. Restoring this single file (from your password
        manager) is the whole secrets story of a disaster recovery; it is the NixOS counterpart of
        ~/.config/sops/age/keys.txt in the compose version. The host's SSH key is accepted as well.
      '';
    };
    validate = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Check at build time that every declared secret exists in the sops file.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops = {
      defaultSopsFile = cfg.secrets.file;
      validateSopsFiles = cfg.secrets.validate;
      age = {
        keyFile = cfg.secrets.ageKeyFile;
        generateKey = false;
      };
    };
  };
}
