#!/usr/bin/env bash
# Brings up the real widgetgrid app on the EKS cluster WidgetgridEksStack
# provisions -- the AWS-side sibling of local-k8s/setup.sh, same Consul
# Connect + Envoy edge gateway topology, same idempotent-to-re-run design,
# now with real ECR images and a real RDS-backed DATABASE_URL instead of a
# kind-loaded local image and a docker-compose Postgres. See
# infra/cdk/README.md for the full sequencing this script fits into
# (WidgetgridEksStack and WidgetgridRdsStack must already be deployed before
# running this).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."  # repo root

# Defaults to dev so a bare `./deploy.sh` keeps behaving exactly as it
# always has -- `./deploy.sh prod` is the only new invocation this adds.
ENV="${1:-dev}"
case "$ENV" in
  dev) EKS_STACK=WidgetgridEksStack; RDS_STACK=WidgetgridRdsStack; GATEWAY_STACK=WidgetgridDevGatewayStack; TARGET_GROUP_CONTEXT_KEY=envoyTargetGroupArn; SITE_HOST=dev.pie-laboratories.com; IDENTITY_STACK=WidgetgridDevIdentityStack ;;
  prod) EKS_STACK=WidgetgridProdEksStack; RDS_STACK=WidgetgridProdRdsStack; GATEWAY_STACK=WidgetgridProdGatewayStack; TARGET_GROUP_CONTEXT_KEY=prodEnvoyTargetGroupArn; SITE_HOST=www.pie-laboratories.com; IDENTITY_STACK=WidgetgridIdentityStack ;;
  *) echo "Unknown environment '$ENV' -- expected 'dev' or 'prod'" >&2; exit 1 ;;
esac

REGION=us-east-1
# Every emailed and RSS link is built on this (widgetgrid-server's SITE_ORIGIN).
SITE_ORIGIN="https://${SITE_HOST}"
CONSUL_CHART_VERSION=2.0.3

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required tool: $1" >&2
    echo "  $2" >&2
    exit 1
  fi
}

require docker    "https://docs.docker.com/desktop/"
require kubectl   "https://kubernetes.io/docs/tasks/tools/#kubectl"
require helm      "https://helm.sh/docs/intro/install/"
require aws       "https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
require jq        "https://jqlang.org/download/"
require envsubst  "part of gettext -- 'apt install gettext-base' / 'brew install gettext'"

echo "== reading ${EKS_STACK} / ${RDS_STACK} outputs =="
eks_outputs=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$EKS_STACK" --query 'Stacks[0].Outputs' --output json)
CLUSTER_NAME=$(echo "$eks_outputs" | jq -r '.[] | select(.OutputKey=="ClusterName") | .OutputValue')
TARGET_GROUP_ARN=$(echo "$eks_outputs" | jq -r '.[] | select(.OutputKey=="EnvoyTargetGroupArn") | .OutputValue')
BLOG_S3_BUCKET=$(echo "$eks_outputs" | jq -r '.[] | select(.OutputKey=="BlogBucketName") | .OutputValue')
BLOG_ASSETS_BASE_URL=$(echo "$eks_outputs" | jq -r '.[] | select(.OutputKey=="BlogBucketPublicUrl") | .OutputValue')
MEDIA_S3_BUCKET=$(echo "$eks_outputs" | jq -r '.[] | select(.OutputKey=="MediaBucketName") | .OutputValue // empty')
# The ECR repos are shared by both environments (WidgetgridSharedStack,
# see infra/cdk/lib/shared-stack.js), so both push to these same URIs
# regardless of $ENV.
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
SERVER_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/widgetgrid-server"
STATIC_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/widgetgrid-static"
EMBUSCADE_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/embuscade-server"
LHORAIRE_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/lhoraire-server"
CREATURES_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/service-creatures"
GRAMMAR_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/service-grammar"
MAGIE_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/service-magie"
TRANSCRIPTS_REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/service-transcripts"

rds_outputs=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$RDS_STACK" --query 'Stacks[0].Outputs' --output json)
DB_SECRET_ARN=$(echo "$rds_outputs" | jq -r '.[] | select(.OutputKey=="DbSecretArn") | .OutputValue')

# widgetgrid-server signs people up through the user pool's registration
# client (packages/server/src/registrar.js), which has a secret --
# CloudFormation doesn't output secrets, so it's read from Cognito itself.
# Prod uses the shared pool (WidgetgridIdentityStack); dev, when stood up,
# its own (WidgetgridDevIdentityStack).
identity_outputs=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$IDENTITY_STACK" --query 'Stacks[0].Outputs' --output json)
USER_POOL_ID=$(echo "$identity_outputs" | jq -r '.[] | select(.OutputKey=="UserPoolId") | .OutputValue')
REGISTRATION_CLIENT_ID=$(echo "$identity_outputs" | jq -r '.[] | select(.OutputKey=="RegistrationClientId") | .OutputValue')
if [ -z "$REGISTRATION_CLIENT_ID" ] || [ "$REGISTRATION_CLIENT_ID" = "null" ]; then
  echo "${IDENTITY_STACK} has no RegistrationClientId output -- deploy it first (cdk deploy ${IDENTITY_STACK})." >&2
  exit 1
fi
# Which pool the site signs in against. Left empty for the shared pool --
# its ids are packages/auth-web's and packages/auth-node's defaults -- and
# set for dev's own: baked into the static image's bundles, and the
# servers verify tokens against it.
if [ "$ENV" = dev ]; then
  COGNITO_USER_POOL_ID="$USER_POOL_ID"
  COGNITO_SPA_CLIENT_ID=$(echo "$identity_outputs" | jq -r '.[] | select(.OutputKey=="SpaClientId") | .OutputValue')
  COGNITO_AUTH_ORIGIN=$(echo "$identity_outputs" | jq -r '.[] | select(.OutputKey=="AuthOrigin") | .OutputValue')
else
  COGNITO_USER_POOL_ID=; COGNITO_SPA_CLIENT_ID=; COGNITO_AUTH_ORIGIN=
fi
# The email + password client, from whichever pool is the environment's --
# read for prod too (no default in the code to fall back on yet). Empty if
# the identity stack predates it: sign-in then uses the SPA client alone.
COGNITO_EMAIL_CLIENT_ID=$(echo "$identity_outputs" | jq -r '.[] | select(.OutputKey=="EmailClientId") | .OutputValue')
REGISTRATION_CLIENT_SECRET=$(aws cognito-idp describe-user-pool-client --region "$REGION" \
  --user-pool-id "$USER_POOL_ID" --client-id "$REGISTRATION_CLIENT_ID" \
  --query 'UserPoolClient.ClientSecret' --output text)

# envsubst silently substitutes an empty string for any unset/empty
# variable rather than failing -- confirmed the hard way that a manually
# reproduced deploy step missing one of these produced a deployed manifest
# with a blank BLOG_ASSETS_BASE_URL and broken image links, no error
# anywhere in the chain. Failing loudly here, before that template ever
# gets rendered, is cheap insurance against the same mistake recurring.
for var in CLUSTER_NAME SERVER_REPO STATIC_REPO EMBUSCADE_REPO CREATURES_REPO GRAMMAR_REPO MAGIE_REPO TARGET_GROUP_ARN BLOG_S3_BUCKET BLOG_ASSETS_BASE_URL MEDIA_S3_BUCKET DB_SECRET_ARN; do
  if [ -z "${!var}" ]; then
    echo "Missing/empty required value: $var (check WidgetgridEksStack/WidgetgridRdsStack outputs)" >&2
    exit 1
  fi
done

echo
echo "== kubeconfig =="
aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER_NAME"
kubectl get nodes

echo
echo "== StorageClass (gp3 -- EKS ships none by default, see consul-values.yaml) =="
kubectl apply -f infra/eks/manifests/storageclass.yaml

echo
echo "== Consul (Helm) =="
helm repo add hashicorp https://helm.releases.hashicorp.com >/dev/null
helm repo update hashicorp >/dev/null
helm upgrade --install consul hashicorp/consul \
  --namespace consul --create-namespace \
  --values infra/eks/consul-values.yaml \
  --version "$CONSUL_CHART_VERSION" \
  --wait --timeout 5m

echo
echo "== site configuration (Consul key config/widgetgrid) =="
# The runtime configuration widgetgrid-server watches (feature flags --
# packages/server/src/siteConfig.js). Its source is the pielabs-
# configuration repo (render.sh merges widgetgrid/<env>.json over its
# defaults; apply.sh writes it). Here it's written only when the key isn't
# there yet (a new cluster), never put back over a value someone has set.
# Without the repo, every flag starts off.
CONFIG_REPO_DIR="${CONFIG_REPO_DIR:-$(cd .. && pwd)/pielabs-configuration}"
if kubectl exec -n consul consul-server-0 -c consul -- consul kv get config/widgetgrid >/dev/null 2>&1; then
  echo "config/widgetgrid already set -- left as it is"
elif [ -x "$CONFIG_REPO_DIR/render.sh" ]; then
  "$CONFIG_REPO_DIR/render.sh" widgetgrid $ENV \
    | kubectl exec -i -n consul consul-server-0 -c consul -- consul kv put config/widgetgrid -
else
  echo "No $CONFIG_REPO_DIR/render.sh -- every flag starts off" >&2
  kubectl exec -n consul consul-server-0 -c consul -- consul kv put config/widgetgrid '{"featureFlags":{}}'
fi

echo
echo "== building + pushing images =="
IMAGE_TAG="${ENV}-$(git rev-parse --short HEAD)-$(date +%s)"
SERVER_IMAGE="${SERVER_REPO}:${IMAGE_TAG}"
STATIC_IMAGE="${STATIC_REPO}:${IMAGE_TAG}"
EMBUSCADE_IMAGE="${EMBUSCADE_REPO}:${IMAGE_TAG}"
LHORAIRE_IMAGE="${LHORAIRE_REPO}:${IMAGE_TAG}"
CREATURES_IMAGE="${CREATURES_REPO}:${IMAGE_TAG}"
GRAMMAR_IMAGE="${GRAMMAR_REPO}:${IMAGE_TAG}"
MAGIE_IMAGE="${MAGIE_REPO}:${IMAGE_TAG}"
TRANSCRIPTS_IMAGE="${TRANSCRIPTS_REPO}:${IMAGE_TAG}"
MIGRATE_IMAGE="${SERVER_REPO}:migrate-${IMAGE_TAG}"  # shares the server repo -- one-off, not worth its own ECR repo

aws ecr get-login-password --region "$REGION" | \
  docker login --username AWS --password-stdin "${SERVER_REPO%%/*}"

# The EKS nodes are Graviton, arm64 (t4g.medium, see
# infra/cdk/lib/prod-eks-stack.js): built natively on an Apple Silicon Mac,
# with the same layer cache as local-k8s/setup.sh's builds. From an Intel
# machine Docker Desktop emulates arm64 -- it works, slowly, as amd64 did
# on a Mac. The platform stays explicit either way: an image built for the
# host's own architecture on an Intel machine would fail on the nodes with
# "exec format error".
IMAGE_PLATFORM=linux/arm64
docker build --platform "$IMAGE_PLATFORM" -f packages/server/Dockerfile -t "$SERVER_IMAGE" .
docker push "$SERVER_IMAGE"
docker build --platform "$IMAGE_PLATFORM" -f packages/lhoraire-server/Dockerfile -t "$LHORAIRE_IMAGE" .
docker push "$LHORAIRE_IMAGE"

# packages/static-server/Dockerfile needs widgets/solitaire's build, which
# needs the sibling ~/GIT/solitaire repo's own `npm run build` output --
# Docker can't COPY across the build-context boundary, so it's staged
# inside the widgetgrid tree first (gitignored, dockerignore-excepted --
# see packages/static-server/Dockerfile's ENV SOLITAIRE_REPO_DIR comment).
SOLITAIRE_SRC_DIR="${SOLITAIRE_REPO_DIR:-../solitaire}"
if [ ! -d "${SOLITAIRE_SRC_DIR}/dist" ]; then
  echo "Missing ${SOLITAIRE_SRC_DIR}/dist -- run 'npm run build' in ${SOLITAIRE_SRC_DIR} first (or set SOLITAIRE_REPO_DIR)." >&2
  exit 1
fi
rm -rf widgets/solitaire/.vendor-src
mkdir -p widgets/solitaire/.vendor-src
cp -r "${SOLITAIRE_SRC_DIR}/dist" widgets/solitaire/.vendor-src/dist
cp "${SOLITAIRE_SRC_DIR}/solitaire.css" widgets/solitaire/.vendor-src/solitaire.css

# widgets/embuscade's build depends on ANOTHER separate sibling repo
# (~/GIT/embuscade) -- same Docker-build-context boundary as solitaire
# above, same staging fix. See widgets/embuscade/scripts/vendor-embuscade.mjs
# and packages/static-server/Dockerfile's EMBUSCADE_REPO_DIR.
EMBUSCADE_SRC_DIR="${EMBUSCADE_REPO_DIR:-../embuscade}"
if [ ! -d "${EMBUSCADE_SRC_DIR}/packages/client/dist" ]; then
  echo "Missing ${EMBUSCADE_SRC_DIR}/packages/client/dist -- run 'npm run build' in ${EMBUSCADE_SRC_DIR}/packages/client first (or set EMBUSCADE_REPO_DIR)." >&2
  exit 1
fi
rm -rf widgets/embuscade/.vendor-src
mkdir -p widgets/embuscade/.vendor-src/packages/client
cp -r "${EMBUSCADE_SRC_DIR}/packages/client/dist" widgets/embuscade/.vendor-src/packages/client/dist

# And widgets/lastnaming's (~/GIT/the-last-naming, private) -- same
# staging. The game is its text version, packages/if (the browser game,
# packages/client, retired from the site 2026-11-29); its dist/ carries the
# packed glTF too (dist/assets/). See
# widgets/lastnaming/scripts/vendor-lastnaming.mjs.
LASTNAMING_SRC_DIR="${LASTNAMING_REPO_DIR:-../the-last-naming}"
if [ ! -f "${LASTNAMING_SRC_DIR}/packages/if/dist/the-last-naming.js" ]; then
  echo "Missing ${LASTNAMING_SRC_DIR}/packages/if/dist -- run 'npm run build' in ${LASTNAMING_SRC_DIR} first (or set LASTNAMING_REPO_DIR)." >&2
  exit 1
fi
rm -rf widgets/lastnaming/.vendor-src
mkdir -p widgets/lastnaming/.vendor-src/packages/if
cp -r "${LASTNAMING_SRC_DIR}/packages/if/dist" widgets/lastnaming/.vendor-src/packages/if/dist

# The game's assets to S3 (prod): CloudFront serves /widgets/the-last-naming-vendor/assets/* from the
# gateway stack's bucket, not from the static server (infra/cdk/lib/prod-gateway-stack.js, 2026-12-10).
# .glb with their own type (S3 would guess octet-stream); browsers recheck hourly, CloudFront keeps a
# year -- and is told to forget the path here, as a re-exported model keeps its name. The static image
# still carries them too: pointing DNS back at the ALB (-c prodCdn=false) loses nothing.
if [ "$ENV" = prod ]; then
  gateway_outputs=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$GATEWAY_STACK" --query 'Stacks[0].Outputs' --output json)
  ASSETS_BUCKET=$(echo "$gateway_outputs" | jq -r '.[] | select(.OutputKey=="GameAssetsBucket") | .OutputValue')
  CDN_ID=$(echo "$gateway_outputs" | jq -r '.[] | select(.OutputKey=="CdnDistributionId") | .OutputValue')
  if [ -n "$ASSETS_BUCKET" ] && [ "$ASSETS_BUCKET" != null ]; then
    echo "== The Last Naming's assets -> s3://${ASSETS_BUCKET} =="
    ASSETS_PREFIX=widgets/the-last-naming-vendor/assets
    ASSETS_CACHE="public, max-age=3600, s-maxage=31536000"
    aws s3 sync "${LASTNAMING_SRC_DIR}/packages/if/dist/assets" "s3://${ASSETS_BUCKET}/${ASSETS_PREFIX}" \
      --exclude "*" --include "*.glb" --content-type model/gltf-binary --cache-control "$ASSETS_CACHE" --only-show-errors
    aws s3 sync "${LASTNAMING_SRC_DIR}/packages/if/dist/assets" "s3://${ASSETS_BUCKET}/${ASSETS_PREFIX}" \
      --exclude "*.glb" --cache-control "$ASSETS_CACHE" --only-show-errors
    aws cloudfront create-invalidation --distribution-id "$CDN_ID" --paths "/${ASSETS_PREFIX}/*" \
      --query 'Invalidation.Id' --output text
  else
    echo "No GameAssetsBucket output on ${GATEWAY_STACK} -- assets served by the static image only" >&2
  fi
fi

# The Turnstile site key (public -- the subscribe form's captcha) is baked
# into the widget bundles at build time. Read straight out of .env rather
# than sourcing it here: .env is only sourced further down, deliberately
# (see the widgetgrid-server secret step). Without it the bundles fall
# back to Cloudflare's always-pass test key, which the real secret key
# then rejects -- so subscribing would fail in production.
TURNSTILE_SITE_KEY_BUILD=$( [ -f .env ] && sed -n 's/^TURNSTILE_SITE_KEY=//p' .env | tail -1 )
if [ -z "$TURNSTILE_SITE_KEY_BUILD" ]; then
  echo "WARNING: no TURNSTILE_SITE_KEY in .env -- the subscribe form's captcha will not work in production." >&2
fi
docker build --platform "$IMAGE_PLATFORM" -f packages/static-server/Dockerfile \
  --build-arg VITE_TURNSTILE_SITE_KEY="$TURNSTILE_SITE_KEY_BUILD" \
  --build-arg VITE_COGNITO_AUTH_ORIGIN="$COGNITO_AUTH_ORIGIN" \
  --build-arg VITE_COGNITO_SPA_CLIENT_ID="$COGNITO_SPA_CLIENT_ID" \
  --build-arg VITE_COGNITO_EMAIL_CLIENT_ID="$COGNITO_EMAIL_CLIENT_ID" \
  -t "$STATIC_IMAGE" .
docker push "$STATIC_IMAGE"
rm -rf widgets/solitaire/.vendor-src widgets/embuscade/.vendor-src widgets/lastnaming/.vendor-src
docker build --platform "$IMAGE_PLATFORM" -f infra/eks/migrate.Dockerfile -t "$MIGRATE_IMAGE" .
docker push "$MIGRATE_IMAGE"

echo
echo "== embuscade-server image (from ${EMBUSCADE_SRC_DIR}'s own Dockerfile -- a separate repo/build, not part of this one) =="
docker build --platform "$IMAGE_PLATFORM" -t "$EMBUSCADE_IMAGE" "$EMBUSCADE_SRC_DIR"
docker push "$EMBUSCADE_IMAGE"

# The Last Naming's creature service: another separate repo
# (~/GIT/c-libraries), built from its own Dockerfile.service-creatures with
# that repo as the context -- its submodules checked out (git submodule
# update --init). Not optional here, unlike local-k8s/setup.sh: the edge
# routes /creatures/ to it. Built for arm64 like the rest -- natively on an
# Apple Silicon Mac, sharing local-k8s/setup.sh's layer cache: its
# third-party C/C++ libraries are compiled once and kept until they change
# (Dockerfile.service-creatures).
C_LIBRARIES_SRC_DIR="${C_LIBRARIES_REPO_DIR:-../c-libraries}"
if [ ! -f "${C_LIBRARIES_SRC_DIR}/Dockerfile.service-creatures" ]; then
  echo "Missing ${C_LIBRARIES_SRC_DIR}/Dockerfile.service-creatures -- clone c-libraries beside this repo (or set C_LIBRARIES_REPO_DIR)." >&2
  exit 1
fi
echo
echo "== service-creatures image (from ${C_LIBRARIES_SRC_DIR}'s Dockerfile.service-creatures) =="
docker build --platform "$IMAGE_PLATFORM" -f "${C_LIBRARIES_SRC_DIR}/Dockerfile.service-creatures" -t "$CREATURES_IMAGE" "$C_LIBRARIES_SRC_DIR"
docker push "$CREATURES_IMAGE"

# The Last Naming's opt-in transcripts (packages/transcripts-server): this
# repo, plain Node; its table comes with the migrations below.
echo
echo "== service-transcripts image =="
docker build --platform "$IMAGE_PLATFORM" -f packages/transcripts-server/Dockerfile -t "$TRANSCRIPTS_IMAGE" .
docker push "$TRANSCRIPTS_IMAGE"

# Its conversation service, from the same repo: grammar/xbar's own
# Dockerfile.service-grammar, with that directory as the context (its
# .dockerignore keeps only the Prolog sources). Required too -- the edge
# routes /grammar/ to it, and the game pauses without it. SWI-Prolog from
# Debian, no compilation: seconds, even emulated.
GRAMMAR_SRC_DIR="${C_LIBRARIES_SRC_DIR}/grammar/xbar"
if [ ! -f "${GRAMMAR_SRC_DIR}/Dockerfile.service-grammar" ]; then
  echo "Missing ${GRAMMAR_SRC_DIR}/Dockerfile.service-grammar -- c-libraries beside this repo needs grammar/xbar (or set C_LIBRARIES_REPO_DIR)." >&2
  exit 1
fi
echo
echo "== service-grammar image (from ${GRAMMAR_SRC_DIR}'s Dockerfile.service-grammar) =="
docker build --platform "$IMAGE_PLATFORM" -f "${GRAMMAR_SRC_DIR}/Dockerfile.service-grammar" -t "$GRAMMAR_IMAGE" "$GRAMMAR_SRC_DIR"
docker push "$GRAMMAR_IMAGE"

# Its magic service, from the same repo too: Dockerfile.service-magie, with
# the repo as the context. Required -- the edge routes /magie/ to it, and the
# game pauses without it once it's configured (VITE_MAGIC_SERVICE=/magie in
# the game's build). Nothing third-party to compile: seconds, under a minute
# emulated.
echo
echo "== service-magie image (from ${C_LIBRARIES_SRC_DIR}'s Dockerfile.service-magie) =="
docker build --platform "$IMAGE_PLATFORM" -f "${C_LIBRARIES_SRC_DIR}/Dockerfile.service-magie" -t "$MAGIE_IMAGE" "$C_LIBRARIES_SRC_DIR"
docker push "$MAGIE_IMAGE"

echo
echo "== applying cluster-scoped manifests =="
kubectl apply -f infra/eks/manifests/namespace.yaml
kubectl apply -f infra/eks/manifests/service-account.yaml
# See these files' own header comments for why both are needed (one fixes
# each half of the mesh hop's route timeout) and the "only reaches Consul's
# catalog on first apply, not on update" caveat.
kubectl apply -f infra/eks/manifests/service-defaults.yaml
kubectl apply -f infra/eks/manifests/service-router.yaml
kubectl apply -f infra/eks/manifests/service-defaults-static.yaml
kubectl create configmap envoy-gateway-config \
  --from-file=envoy.yaml=infra/eks/envoy/envoy-eks.yaml \
  --namespace widgetgrid \
  --dry-run=client -o yaml | kubectl apply -f -

echo
echo "== widgetgrid-server secret (DATABASE_URL from Secrets Manager, OWNER_PHONE_NUMBER/OWNER_EMAIL/VAPID_*/BLUESKY_APP_PASSWORD from .env) =="
# .env, not a literal in this script -- same gitignored local file
# packages/db/packages/server already read for local dev (see .env.example).
# Sourced BEFORE computing DATABASE_URL below, deliberately: .env's own
# DATABASE_URL is the LOCAL Postgres placeholder
# (postgres://widgetgrid:widgetgrid@localhost:5432/widgetgrid) -- sourcing
# it after would silently clobber the real RDS connection string with that
# placeholder (confirmed the hard way: the migrate Job tried to connect to
# 127.0.0.1:5432 in the cluster and got ECONNREFUSED, because that's
# exactly what happened on an earlier run of this script before this
# comment existed). OWNER_PHONE_NUMBER is only ever logged right now (no
# real SMS provider wired up, see packages/server/src/smsSender.js), so
# it's harmless to leave unset if .env doesn't have it.
[ -f .env ] && set -a && source .env && set +a
db_secret_json=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$DB_SECRET_ARN" --query SecretString --output text)
# sslmode=require, not left off the way local Postgres is: this RDS
# instance's default parameter group forces SSL (rds.force_ssl) --
# confirmed the hard way (the migrate Job connected fine over the network
# but got rejected at auth with "no pg_hba.conf entry ... no encryption").
# `require` (with uselibpqcompat=true) encrypts without verifying the
# server cert against a CA bundle (verify-full -- what plain sslmode=require
# actually means in current pg/pg-connection-string versions, a recent
# security-hardening change -- would need Amazon's RDS CA bundle baked into
# every image that connects) -- a reasonable tradeoff for this
# cost-minimized dev tier, not appropriate to relax further for anything
# handling real user data. Confirmed the hard way: plain sslmode=require
# alone failed with SELF_SIGNED_CERT_IN_CHAIN (it was silently attempting
# full verification); pg's own warning output pointed at uselibpqcompat=true
# as the way back to true libpq "encrypt, don't verify" semantics. `pg`'s
# connection-string parser reads both params directly, so this needs no
# packages/db/src/pool.js change -- local dev's plain DATABASE_URL (neither
# param set) is completely unaffected.
DATABASE_URL=$(echo "$db_secret_json" | jq -r '"postgres://\(.username):\(.password)@\(.host):\(.port)/\(.dbname)?sslmode=require&uselibpqcompat=true"')
# Bluesky posting is prod's alone: the account is the real, public one,
# so a test on dev only logs what it would have posted.
BLUESKY_FOR_ENV=""
[ "$ENV" = prod ] && BLUESKY_FOR_ENV="${BLUESKY_APP_PASSWORD:-}"
kubectl create secret generic widgetgrid-server-secret \
  --from-literal=DATABASE_URL="$DATABASE_URL" \
  --from-literal=OWNER_PHONE_NUMBER="${OWNER_PHONE_NUMBER:-}" \
  --from-literal=OWNER_EMAIL="${OWNER_EMAIL:-}" \
  --from-literal=ASSIGNED_USERNAMES="${ASSIGNED_USERNAMES:-}" \
  --from-literal=VAPID_PUBLIC_KEY="${VAPID_PUBLIC_KEY:-}" \
  --from-literal=VAPID_PRIVATE_KEY="${VAPID_PRIVATE_KEY:-}" \
  --from-literal=TURNSTILE_SECRET_KEY="${TURNSTILE_SECRET_KEY:-}" \
  --from-literal=BLUESKY_APP_PASSWORD="$BLUESKY_FOR_ENV" \
  --from-literal=COGNITO_REGISTRATION_CLIENT_ID="$REGISTRATION_CLIENT_ID" \
  --from-literal=COGNITO_REGISTRATION_CLIENT_SECRET="$REGISTRATION_CLIENT_SECRET" \
  --from-literal=COGNITO_USER_POOL_ID="$COGNITO_USER_POOL_ID" \
  --from-literal=COGNITO_SPA_CLIENT_ID="$COGNITO_SPA_CLIENT_ID" \
  --from-literal=COGNITO_EMAIL_CLIENT_ID="$COGNITO_EMAIL_CLIENT_ID" \
  --namespace widgetgrid \
  --dry-run=client -o yaml | kubectl apply -f -
# lhoraire-server needs only the database and which pool to verify
# tokens against (see its manifest).
kubectl create secret generic lhoraire-server-secret \
  --from-literal=DATABASE_URL="$DATABASE_URL" \
  --from-literal=COGNITO_USER_POOL_ID="$COGNITO_USER_POOL_ID" \
  --from-literal=COGNITO_SPA_CLIENT_ID="$COGNITO_SPA_CLIENT_ID" \
  --from-literal=COGNITO_EMAIL_CLIENT_ID="$COGNITO_EMAIL_CLIENT_ID" \
  --namespace widgetgrid \
  --dry-run=client -o yaml | kubectl apply -f -

echo
echo "== pre-migration RDS snapshot =="
# A bad migration is the one deploy mistake `kubectl rollout undo` can't
# fix, and with no dev environment in front of prod any more, nothing
# else has run it against an RDS copy first. Manual snapshots are
# incremental, so this is quick for a database this size. SKIP_DB_SNAPSHOT=1
# skips it (e.g. a manifest-only redeploy right after another deploy).
SNAPSHOT_KEEP=5
if [ "${SKIP_DB_SNAPSHOT:-}" = 1 ]; then
  echo "SKIP_DB_SNAPSHOT=1 -- skipping"
else
  DB_INSTANCE_ID=$(aws cloudformation describe-stack-resource --region "$REGION" --stack-name "$RDS_STACK" \
    --logical-resource-id InstanceC1063A87 --query 'StackResourceDetail.PhysicalResourceId' --output text)
  SNAPSHOT_ID="predeploy-${IMAGE_TAG}"
  aws rds create-db-snapshot --region "$REGION" \
    --db-instance-identifier "$DB_INSTANCE_ID" --db-snapshot-identifier "$SNAPSHOT_ID" \
    --query 'DBSnapshot.DBSnapshotIdentifier' --output text
  aws rds wait db-snapshot-available --region "$REGION" --db-snapshot-identifier "$SNAPSHOT_ID"
  echo "snapshot ${SNAPSHOT_ID} available"
  # Keep the newest $SNAPSHOT_KEEP pre-deploy snapshots for this instance;
  # anything older is deleted. Other manual snapshots are left alone.
  aws rds describe-db-snapshots --region "$REGION" --db-instance-identifier "$DB_INSTANCE_ID" --snapshot-type manual \
    --query 'DBSnapshots[?starts_with(DBSnapshotIdentifier, `predeploy-`)].[SnapshotCreateTime,DBSnapshotIdentifier]' --output text \
    | sort -r | tail -n +$((SNAPSHOT_KEEP + 1)) | awk '{ print $2 }' \
    | xargs -r -n1 aws rds delete-db-snapshot --region "$REGION" --query 'DBSnapshot.DBSnapshotIdentifier' --output text --db-snapshot-identifier
fi

echo
echo "== running migrations =="
MIGRATE_JOB_NAME="migrate-${IMAGE_TAG}"
export MIGRATE_JOB_NAME MIGRATE_IMAGE
envsubst < infra/eks/migrate-job.yaml | kubectl apply -f -
kubectl wait --for=condition=complete "job/${MIGRATE_JOB_NAME}" -n widgetgrid --timeout=180s
# Old completed migrate-* Jobs aren't useful to keep around indefinitely --
# each run gets a fresh name (Jobs aren't mutable in place), so this is
# just housekeeping, not required for correctness. `|| true`: on a
# first-ever run there are zero OTHER jobs, so the `grep -v` above matches
# nothing and exits 1 -- under this script's `set -e` that silently killed
# the entire deploy right here (confirmed the hard way on prod's first
# run: it stopped dead after migrations with no error printed). Finding
# nothing to clean up is a normal outcome, not a real failure.
kubectl get jobs -n widgetgrid -o name | grep '^job.batch/migrate-' | grep -v "$MIGRATE_JOB_NAME" | xargs -r kubectl delete -n widgetgrid || true

echo
echo "== seeding demo data =="
# Every run, not just first-time bootstrap -- see infra/eks/seed-job.yaml's
# header comment for why (packages/db/seeds/seed.mjs resets "home" on
# every run by design, no authoring UI exists yet).
SEED_JOB_NAME="seed-${IMAGE_TAG}"
export SEED_JOB_NAME
envsubst < infra/eks/seed-job.yaml | kubectl apply -f -
kubectl wait --for=condition=complete "job/${SEED_JOB_NAME}" -n widgetgrid --timeout=60s
kubectl get jobs -n widgetgrid -o name | grep '^job.batch/seed-' | grep -v "$SEED_JOB_NAME" | xargs -r kubectl delete -n widgetgrid || true

echo
echo "== applying app manifests =="
export SERVER_IMAGE STATIC_IMAGE EMBUSCADE_IMAGE LHORAIRE_IMAGE CREATURES_IMAGE GRAMMAR_IMAGE MAGIE_IMAGE TRANSCRIPTS_IMAGE BLOG_S3_BUCKET BLOG_ASSETS_BASE_URL MEDIA_S3_BUCKET SITE_ORIGIN
envsubst < infra/eks/manifests/widgetgrid-server.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/static-server.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/embuscade-server.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/lhoraire-server.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/service-creatures.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/service-grammar.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/service-magie.yaml | kubectl apply -f -
envsubst < infra/eks/manifests/service-transcripts.yaml | kubectl apply -f -
kubectl apply -f infra/eks/manifests/envoy-gateway.yaml
# Pick up a rebuilt image on re-runs: the tag changes every run (unlike
# local-k8s/setup.sh's fixed :local), so this is normally implicit via the
# Deployment's new pod spec -- but envoy-gateway itself has no image bump to
# trigger a rollout when only its ConfigMap (envoy-gateway-config, applied
# above) changes, e.g. adding this very route. Same reasoning as
# local-k8s/setup.sh's own restart for embuscade-server.
kubectl rollout restart deployment/envoy-gateway -n widgetgrid

echo
echo "== waiting for pods to be ready (includes their injected Consul sidecars) =="
kubectl wait --for=condition=ready pod -l app=widgetgrid-server -n widgetgrid --timeout=180s
kubectl wait --for=condition=ready pod -l app=static-server -n widgetgrid --timeout=180s
kubectl wait --for=condition=ready pod -l app=embuscade-server -n widgetgrid --timeout=180s
kubectl wait --for=condition=ready pod -l app=lhoraire-server -n widgetgrid --timeout=180s
kubectl rollout status deployment/service-creatures -n widgetgrid --timeout=180s
kubectl rollout status deployment/service-grammar -n widgetgrid --timeout=180s
kubectl rollout status deployment/service-magie -n widgetgrid --timeout=180s
kubectl rollout status deployment/service-transcripts -n widgetgrid --timeout=180s
kubectl rollout status deployment/envoy-gateway -n widgetgrid --timeout=180s
# No separate pod wait for envoy-gateway: rollout status above already
# means ready, and a pod wait races with superseded pods when this run
# both changed its spec and restarted it (two rollouts back to back).

echo
echo "== target group health =="
aws elbv2 describe-target-health --region "$REGION" --target-group-arn "$TARGET_GROUP_ARN" \
  --query 'TargetHealthDescriptions[].TargetHealth.State' --output text

echo
echo "== smoke check =="
infra/eks/smoke-check.sh "$ENV" || echo "Smoke check failed -- see above. Pre-migration snapshot: ${SNAPSHOT_ID:-none}" >&2

cat <<EOF

Ready. If ${GATEWAY_STACK} hasn't been redeployed with this target
group wired in yet, do that now:

  npm run deploy --workspace infra/cdk -- ${GATEWAY_STACK} -c ${TARGET_GROUP_CONTEXT_KEY}=${TARGET_GROUP_ARN}

Then verify: curl -v https://${SITE_HOST}

Useful commands:
  kubectl get pods -n widgetgrid
  kubectl logs -n widgetgrid deploy/widgetgrid-server -c widgetgrid-server
  kubectl logs -n widgetgrid deploy/envoy-gateway -c envoy
  kubectl port-forward -n consul svc/consul-ui 8500:80   # then http://localhost:8500

Tear down (k8s side only -- cluster/RDS teardown is 'cdk destroy'):
  infra/eks/teardown.sh
EOF
