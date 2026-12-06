#!/usr/bin/env bash
# Start the dev (localhost:5001) and prod (localhost:5002) registries.
source "$(dirname "$0")/lib.sh"
require docker curl

if ! docker info >/dev/null 2>&1; then
  if [[ $(uname -s) == Darwin ]]; then
    say "Starting Docker Desktop"
    open -a Docker
  fi
  for _ in $(seq 1 60); do docker info >/dev/null 2>&1 && break; sleep 2; done
  docker info >/dev/null 2>&1 || die "the Docker daemon is not running"
fi

say "Starting registries"
run docker compose -f "$ROOT/deploy/compose.yaml" up -d --quiet-pull
for registry in "$DEV_REGISTRY" "$PROD_REGISTRY"; do
  for _ in $(seq 1 30); do
    curl -fsS "http://$registry/v2/" >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "http://$registry/v2/" >/dev/null || die "$registry did not come up"
  note "$registry is serving the OCI distribution API"
done
