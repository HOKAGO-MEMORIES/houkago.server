#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Verify the repository units on Linux without loading them into a running manager.
# The runner does not have the production executables or Docker system unit installed.
units="$(mktemp -d)"
trap 'rm -f -- "$units"/*.service "$units"/*.path; rmdir -- "$units"' EXIT
printf '[Service]\nType=oneshot\nExecStart=/usr/bin/true\n' > "$units/docker.service"
for unit in ops/systemd/houkago-*.service; do
    name="$(basename "$unit" .service)"
    grep -Fxq "ExecStart=/usr/local/sbin/${name}-worker" "$unit"
    grep -Fxq "Restart=on-failure" "$unit"
    grep -Fxq "RestartPreventExitStatus=1 2" "$unit"
    sed 's|^ExecStart=.*|ExecStart=/usr/bin/true|' "$unit" > "$units/$name.service"
done
cp ops/systemd/houkago-*.path "$units/"
SYSTEMD_UNIT_PATH="$units:" systemd-analyze verify --man=no "$units"/houkago-*
