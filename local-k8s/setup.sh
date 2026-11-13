#!/usr/bin/env bash
# Brings up a local kind cluster with Consul Connect + widgetgrid-server +
# an Envoy edge gateway, so you can exercise the actual gRPC-Web/Consul
# Connect/Envoy sidecar wiring locally before it ever touches EKS. See
# local-k8s/README.md for what this proves and what it deliberately doesn't
# (static assets, HA Consul sizing, TLS to the outside world).
#
# Safe to re-run: creation steps are skipped if already done, and
# manifest/config apply is idempotent throughout.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."  # repo root

CLUSTER_NAME=widgetgrid
CONSUL_CHART_VERSION=2.0.3

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required tool: $1" >&2
    echo "  $2" >&2
    exit 1
  fi
}

require docker  "https://docs.docker.com/desktop/ -- and if you're on WSL2, enable this distro under Docker Desktop's Settings > Resources > WSL Integration"
require kind    "https://kind.sigs.k8s.io/docs/user/quick-start/#installation"
require kubectl "https://kubernetes.io/docs/tasks/tools/#kubectl"
require helm    "https://helm.sh/docs/intro/install/"
require jq      "https://jqlang.org/download/"

if ! docker info >/dev/null 2>&1; then
  echo "docker CLI found but the daemon isn't reachable -- is Docker Desktop running, and (on WSL2) is this distro's integration enabled?" >&2
  exit 1
fi

echo "== kind cluster =="
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "cluster '$CLUSTER_NAME' already exists, skipping creation"
else
  kind create cluster --config local-k8s/kind-config.yaml --retain
fi
kubectl config use-context "kind-$CLUSTER_NAME"

echo
echo "== Consul (Helm) =="
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null
helm repo update hashicorp >/dev/null
helm upgrade --install consul hashicorp/consul \
  --namespace consul --create-namespace \
  --values local-k8s/consul-values.yaml \
  --version "$CONSUL_CHART_VERSION" \
  --wait --timeout 5m
# The injector's webhook certificate lasts 24 hours and isn't rotated here:
# renewed every 12 (manifests/consul-cert-renewal.yaml).
kubectl apply -f local-k8s/manifests/consul-cert-renewal.yaml

echo
echo "== site configuration (Consul key config/widgetgrid) =="
# The runtime configuration widgetgrid-server watches (feature flags --
# packages/server/src/siteConfig.js). Its source is the pielabs-
# configuration repo (render.sh merges widgetgrid/dev.json over its
# defaults; apply.sh writes it). Here it's written only when the key isn't
# there yet (a new cluster), never put back over a value someone has set.
# Without the repo, every flag starts off.
# Local kind starts from dev's configuration; after that it's a sandbox,
# flipped in the Consul UI.
CONFIG_REPO_DIR="${CONFIG_REPO_DIR:-$(cd .. && pwd)/pielabs-configuration}"
if kubectl exec -n consul consul-server-0 -c consul -- consul kv get config/widgetgrid >/dev/null 2>&1; then
  echo "config/widgetgrid already set -- left as it is"
elif [ -x "$CONFIG_REPO_DIR/render.sh" ]; then
  "$CONFIG_REPO_DIR/render.sh" widgetgrid dev \
    | kubectl exec -i -n consul consul-server-0 -c consul -- consul kv put config/widgetgrid -
else
  echo "No $CONFIG_REPO_DIR/render.sh -- every flag starts off" >&2
  kubectl exec -n consul consul-server-0 -c consul -- consul kv put config/widgetgrid '{"featureFlags":{}}'
fi

echo
echo "== widgetgrid-server image =="
docker build -f packages/server/Dockerfile -t widgetgrid-server:local .
kind load docker-image widgetgrid-server:local --name "$CLUSTER_NAME"

echo
echo "== embuscade-server image =="
# The game lives in its own repo (~/GIT/embuscade by default, a sibling
# of this one -- same layout widgets/embuscade's vendor script assumes).
# Optional: without it, everything else still comes up, just no game.
EMBUSCADE_REPO_DIR=${EMBUSCADE_REPO_DIR:-../embuscade}
if [ -f "$EMBUSCADE_REPO_DIR/Dockerfile" ]; then
  docker build -t embuscade-server:local "$EMBUSCADE_REPO_DIR"
  kind load docker-image embuscade-server:local --name "$CLUSTER_NAME"
  HAVE_EMBUSCADE=1
else
  echo "no $EMBUSCADE_REPO_DIR/Dockerfile -- skipping the game server (set EMBUSCADE_REPO_DIR if it lives elsewhere)"
  HAVE_EMBUSCADE=
fi

echo
echo "== service-creatures image =="
# The Last Naming's creature service lives in c-libraries (~/GIT/c-libraries
# by default, a sibling of this one), built from its own
# Dockerfile.service-creatures with that repo as the context -- its
# submodules checked out (git submodule update --init). Optional, like the
# game server: without it, everything else still comes up. The first build
# compiles all of its third-party libraries (several minutes); after that
# Docker's layer cache keeps them unless third-party/ changes.
C_LIBRARIES_REPO_DIR=${C_LIBRARIES_REPO_DIR:-../c-libraries}
if [ -f "$C_LIBRARIES_REPO_DIR/Dockerfile.service-creatures" ]; then
  docker build -f "$C_LIBRARIES_REPO_DIR/Dockerfile.service-creatures" -t service-creatures:local "$C_LIBRARIES_REPO_DIR"
  kind load docker-image service-creatures:local --name "$CLUSTER_NAME"
  HAVE_CREATURES=1
else
  echo "no $C_LIBRARIES_REPO_DIR/Dockerfile.service-creatures -- skipping the creature service (set C_LIBRARIES_REPO_DIR if it lives elsewhere)"
  HAVE_CREATURES=
fi

echo
echo "== service-grammar image =="
# The Last Naming's conversation service: SWI-Prolog, in the same repo under
# grammar/xbar, built from its own Dockerfile.service-grammar with that
# directory as the context (its .dockerignore keeps only the Prolog
# sources). Seconds to build -- no compilation. Optional too.
GRAMMAR_DIR="$C_LIBRARIES_REPO_DIR/grammar/xbar"
if [ -f "$GRAMMAR_DIR/Dockerfile.service-grammar" ]; then
  docker build -f "$GRAMMAR_DIR/Dockerfile.service-grammar" -t service-grammar:local "$GRAMMAR_DIR"
  kind load docker-image service-grammar:local --name "$CLUSTER_NAME"
  HAVE_GRAMMAR=1
else
  echo "no $GRAMMAR_DIR/Dockerfile.service-grammar -- skipping the conversation service (set C_LIBRARIES_REPO_DIR if it lives elsewhere)"
  HAVE_GRAMMAR=
fi

echo
echo "== service-transcripts image =="
# The Last Naming's opt-in transcripts (packages/transcripts-server): this
# repo, plain HTTP, Postgres -- the tln_transcripts table (npm run db:migrate).
docker build -f packages/transcripts-server/Dockerfile -t service-transcripts:local .
kind load docker-image service-transcripts:local --name "$CLUSTER_NAME"

echo
echo "== service-magie image =="
# The Last Naming's magic service: the maze model of magic, in the same repo
# (magie/service), built from Dockerfile.service-magie with the repo as the
# context. Nothing third-party to compile -- about 35 s. Optional too.
if [ -f "$C_LIBRARIES_REPO_DIR/Dockerfile.service-magie" ]; then
  docker build -f "$C_LIBRARIES_REPO_DIR/Dockerfile.service-magie" -t service-magie:local "$C_LIBRARIES_REPO_DIR"
  kind load docker-image service-magie:local --name "$CLUSTER_NAME"
  HAVE_MAGIE=1
else
  echo "no $C_LIBRARIES_REPO_DIR/Dockerfile.service-magie -- skipping the magic service (set C_LIBRARIES_REPO_DIR if it lives elsewhere)"
  HAVE_MAGIE=
fi

echo
echo "== applying manifests =="
kubectl apply -f local-k8s/manifests/namespace.yaml
# Tells Consul's connect-inject webhook widgetgrid-server speaks gRPC, and
# (via localRequestTimeoutMs) disables the INBOUND route timeout on
# widgetgrid-server's own sidecar -- see the file's own header comment.
kubectl apply -f local-k8s/manifests/service-defaults.yaml
# Companion to the above: disables the timeout on the OTHER half of the
# mesh hop, envoy-gateway's own OUTBOUND route to widgetgrid-server -- see
# this file's header comment for why both are needed.
kubectl apply -f local-k8s/manifests/service-router.yaml
# Generated from the file rather than duplicated inline -- see
# local-k8s/manifests/envoy-gateway.yaml's header comment for why.
kubectl create configmap envoy-gateway-config \
  --from-file=envoy.yaml=local-k8s/envoy/envoy-local.yaml \
  --namespace widgetgrid \
  --dry-run=client -o yaml | kubectl apply -f -

# host.docker.internal is NOT used here despite being the commonly-cited
# way to reach the host from a container: on Docker Desktop/WSL2, it
# resolves and completes a TCP handshake fine, but connections through it
# reset ~5s into any real protocol exchange -- confirmed by hand (a raw pg
# query over host.docker.internal reset after ~5s from both a kind node
# and a plain non-kind container; the same query over the kind Docker
# network's own bridge gateway succeeded in single-digit ms). That gateway
# IP is what actually reaches the host's published ports without going
# through Docker Desktop's vpnkit hairpin path -- computed fresh here
# since it depends on which subnet Docker assigns the "kind" network,
# which is not guaranteed stable across `kind create cluster` runs.
KIND_GATEWAY=$(docker network inspect kind | jq -r '.[0].IPAM.Config[] | select(.Subnet | contains(":") | not) | .Gateway')
kubectl create configmap widgetgrid-server-config \
  --from-literal=DATABASE_URL="postgres://widgetgrid:widgetgrid@${KIND_GATEWAY}:5432/widgetgrid" \
  --namespace widgetgrid \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f local-k8s/manifests/widgetgrid-server.yaml
if [ -n "$HAVE_EMBUSCADE" ]; then
  kubectl apply -f local-k8s/manifests/embuscade-server.yaml
  # Pick up a rebuilt image on re-runs: the tag never changes (:local), so
  # without a restart the running pod keeps the old one.
  kubectl rollout restart deployment/embuscade-server -n widgetgrid
fi
if [ -n "$HAVE_CREATURES" ]; then
  kubectl apply -f local-k8s/manifests/service-creatures.yaml
  # Same reason as embuscade-server above: a fixed :local tag.
  kubectl rollout restart deployment/service-creatures -n widgetgrid
fi
if [ -n "$HAVE_GRAMMAR" ]; then
  kubectl apply -f local-k8s/manifests/service-grammar.yaml
  # Same reason again: a fixed :local tag.
  kubectl rollout restart deployment/service-grammar -n widgetgrid
fi
kubectl apply -f local-k8s/manifests/service-transcripts.yaml
# A fixed :local tag again.
kubectl rollout restart deployment/service-transcripts -n widgetgrid
if [ -n "$HAVE_MAGIE" ]; then
  kubectl apply -f local-k8s/manifests/service-magie.yaml
  # Same reason again: a fixed :local tag.
  kubectl rollout restart deployment/service-magie -n widgetgrid
fi
kubectl apply -f local-k8s/manifests/envoy-gateway.yaml
# The gateway's config lives in a ConfigMap (envoy-local.yaml), read at
# start: a new route -- /creatures/ -- needs a restart to take effect.
kubectl rollout restart deployment/envoy-gateway -n widgetgrid

echo
echo "== waiting for pods to be ready (includes their injected Consul sidecars) =="
kubectl wait --for=condition=ready pod -l app=widgetgrid-server -n widgetgrid --timeout=180s
if [ -n "$HAVE_EMBUSCADE" ]; then
  kubectl rollout status deployment/embuscade-server -n widgetgrid --timeout=180s
fi
if [ -n "$HAVE_CREATURES" ]; then
  kubectl rollout status deployment/service-creatures -n widgetgrid --timeout=180s
fi
if [ -n "$HAVE_GRAMMAR" ]; then
  kubectl rollout status deployment/service-grammar -n widgetgrid --timeout=180s
fi
kubectl rollout status deployment/service-transcripts -n widgetgrid --timeout=180s
if [ -n "$HAVE_MAGIE" ]; then
  kubectl rollout status deployment/service-magie -n widgetgrid --timeout=180s
fi
# Not a pod wait: the restart above leaves the old pod terminating, and a
# pod wait races with it (infra/eks/deploy.sh does the same)
kubectl rollout status deployment/envoy-gateway -n widgetgrid --timeout=180s

cat <<'EOF'

Ready. The Envoy gateway is reachable at http://localhost:8080.

Try it (needs grpcurl: https://github.com/fullstorydev/grpcurl):
  grpcurl -plaintext -import-path proto -proto proto/widgetgrid/v1/page.proto \
    -d '{"slug":"home"}' localhost:8080 widgetgrid.v1.PageService/GetPageLayout

(That'll come back NOT_FOUND unless you've also run `npm run db:migrate` +
`npm run db:seed` against the Postgres this pod is configured to reach --
see local-k8s/README.md.)

The creature service (if built) is at http://localhost:8080/creatures/ --
  curl localhost:8080/creatures/health
  and the game's VITE_CREATURE_SERVICE=http://localhost:8080/creatures.

The conversation service (if built) is at http://localhost:8080/grammar/ --
  curl localhost:8080/grammar/health
  curl -X POST localhost:8080/grammar/ask -d '{"npc":"kalo","text":"who holds the torch?"}'
  and the game's VITE_CONVERSATION_SERVICE=http://localhost:8080/grammar.

The magic service (if built) is at http://localhost:8080/magie/ --
  curl localhost:8080/magie/health
  curl -X POST localhost:8080/magie/mage -d '{"graine":7}'
  and the game's VITE_MAGIC_SERVICE=http://localhost:8080/magie.

Useful commands:
  kubectl get pods -n widgetgrid
  kubectl logs -n widgetgrid deploy/widgetgrid-server -c widgetgrid-server
  kubectl logs -n widgetgrid deploy/envoy-gateway -c envoy
  kubectl logs -n widgetgrid deploy/envoy-gateway -c consul-dataplane   # the injected sidecar (name per Consul K8s 1.x/2.x's dataplane model --
                                                                        # if that container name doesn't exist, `kubectl describe pod -n widgetgrid -l app=envoy-gateway` lists the real ones)
  kubectl port-forward -n consul svc/consul-ui 8500:80   # then http://localhost:8500

Tear down: local-k8s/teardown.sh
EOF
