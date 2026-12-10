# Thin wrappers around nix commands, so muscle memory from the compose repo keeps working.
# Everything here is a one-liner you could type yourself; `make help` lists them.
SHELL    := /usr/bin/env bash
HOST     ?= homelab
# Where to deploy: user@host (ssh) or `local` to rebuild the machine you are on.
TARGET   ?= local
# NB: `#` starts a comment in make; it must be escaped inside variable values.
FLAKE    := .\#$(HOST)
TOPLEVEL := .\#nixosConfigurations.$(HOST).config.system.build.toplevel
REBUILD  := $(if $(filter local,$(TARGET)),sudo nixos-rebuild --flake $(FLAKE),nixos-rebuild --flake $(FLAKE) --target-host $(TARGET) --sudo)
.DEFAULT_GOAL := help

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

init: ## Create the age key, .sops.yaml recipient and secrets/homelab.yaml (generated values filled in)
	nix run .#init

secrets: ## Edit the encrypted secrets
	sops secrets/homelab.yaml

neon-bootstrap: ## Create/reuse one Neon project per service and print the values: NEON_API_KEY=... make neon-bootstrap
	nix run .#neon-bootstrap

check: ## Evaluate everything, run invariants, shellcheck the scripts (no VM needed)
	nix flake check

build: ## Build the system closure without activating it
	nix build $(TOPLEVEL) --no-link --print-out-paths

diff: ## Show what a deploy would change (needs nvd)
	nix build $(TOPLEVEL) -o result-new
	nvd diff /run/current-system result-new

test: ## Activate without making it the boot default (reboot undoes it)
	$(REBUILD) test

switch: ## Build, activate and make it the boot default (TARGET=user@host for a remote machine)
	$(REBUILD) switch

install: ## Fresh machine over SSH (wipes it!): make install TARGET=root@192.168.1.10
	@test "$(TARGET)" != local || { echo "usage: make install TARGET=root@<ip>"; exit 1; }
	nixos-anywhere --flake $(FLAKE) $(TARGET)

doctor: ## Run the on-host checks over SSH: make doctor TARGET=user@host
	@test "$(TARGET)" != local && ssh $(TARGET) sudo homelab-doctor || sudo homelab-doctor

update: ## Bump flake inputs (then: make check && make diff)
	nix flake update

fmt: ## Format all Nix files
	nix fmt

.PHONY: help init secrets neon-bootstrap check build diff test switch install doctor update fmt
