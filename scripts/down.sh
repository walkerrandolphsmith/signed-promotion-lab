#!/usr/bin/env bash
# Tear everything down: the kind cluster, both registries and their data, and
# the per-run state. The signing key in keys/ is kept (make clean removes it).
source "$(dirname "$0")/lib.sh"
require docker kind

CLUSTER="${CLUSTER:-signed-promotion}"
if grep -qx "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)"; then
  run kind delete cluster --name "$CLUSTER"
fi
run docker compose -f "$ROOT/deploy/compose.yaml" down --volumes --remove-orphans
rm -rf "$STATE_DIR"
say "Down"
