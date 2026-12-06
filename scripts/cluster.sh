#!/usr/bin/env bash
# Create the kind cluster that plays production, wire its container runtime
# to the prod registry, and install Kyverno.
#
# The node learns one registry name, localhost:5002, mapped to the
# prod-registry container. The dev registry is deliberately not wired in;
# the Kyverno policies then refuse anything that is not a signed prod digest.
source "$(dirname "$0")/lib.sh"
require docker kind kubectl helm

CLUSTER="${CLUSTER:-signed-promotion}"
KYVERNO_CHART_VERSION="${KYVERNO_CHART_VERSION:-3.10.0}"

if grep -qx "$CLUSTER" <<<"$(kind get clusters 2>/dev/null)"; then
  say "kind cluster $CLUSTER already exists"
else
  say "Creating kind cluster $CLUSTER"
  run kind create cluster --config "$ROOT/deploy/kind/cluster.yaml"
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

say "Connecting prod-registry to the kind network"
if grep -q '"kind"' <<<"$(docker inspect -f '{{json .NetworkSettings.Networks}}' prod-registry)"; then
  note "already connected"
else
  run docker network connect kind prod-registry
fi

say "Mapping localhost:5002 on each node to the prod registry"
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec -i "$node" sh -c '
    dir=/etc/containerd/certs.d/localhost:5002
    mkdir -p "$dir"
    cat >"$dir/hosts.toml"' <<'TOML'
server = "http://prod-registry:5000"

[host."http://prod-registry:5000"]
  capabilities = ["pull", "resolve"]
TOML
  note "$node: /etc/containerd/certs.d/localhost:5002/hosts.toml"
done

say "Installing Kyverno (chart $KYVERNO_CHART_VERSION)"
run helm repo add kyverno https://kyverno.github.io/kyverno/ --force-update >/dev/null
run helm upgrade --install kyverno kyverno/kyverno \
  --version "$KYVERNO_CHART_VERSION" \
  --namespace kyverno --create-namespace \
  --values "$ROOT/deploy/kyverno/values.yaml" \
  --wait --timeout 10m >/dev/null
run kubectl -n kyverno get pods
