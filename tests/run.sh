#!/bin/bash
# Runs the end-to-end test in a throwaway container (needs podman, no root).
set -euo pipefail
cd "$(dirname "$0")/.."
podman build -q -t double-vpn-test tests >/dev/null
exec podman run --rm --privileged -v "$PWD:/repo:ro" double-vpn-test bash /repo/tests/e2e.sh
