#!/bin/bash

set +e

if ! pidof nix-daemon > /dev/null 2>&1; then
    # shellcheck disable=SC2024
    sudo -n sh -c '
        . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
        exec /nix/var/nix/profiles/default/bin/nix-daemon
    ' > /tmp/nix-daemon.log 2>&1 &

    for _ in $(seq 1 50); do
        [ -S /nix/var/nix/daemon-socket/socket ] && break
        sleep 0.1
    done
fi

exec "$@"
