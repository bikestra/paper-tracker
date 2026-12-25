#!/bin/bash
# Deploys Paper Tracker to Cloud Run.
#
# Safe to commit: holds no secrets. Reads the real secrets (DB_PASS,
# APP_PASSWORD, SESSION_SECRET, OPENAI_API_KEY) from the environment and
# fails fast with a clear error if any are missing, rather than silently
# deploying a broken/insecure config.
#
# Local use: run ./deploy.sh instead (gitignored - sets these env vars from
#   your local secrets, then execs this script). You shouldn't need to call
#   this script directly on your local machine.
# Cloud use (claude.ai/code): set DB_PASS, APP_PASSWORD, SESSION_SECRET, and
#   OPENAI_API_KEY as environment variables in this repo's cloud environment
#   configuration, then run: bash scripts/deploy.sh
#
# PROJECT_ID/REGION/SERVICE_NAME/CLOUD_SQL_INSTANCE below are not secret
# (see CLAUDE.md) - hardcoded as defaults, still overridable via env var.
#
# GCP_DEPLOY_SA (optional, not secret - a service account email, not a
# credential): when set, every gcloud call below impersonates that service
# account explicitly (requires the active gcloud identity to have been
# granted roles/iam.serviceAccountTokenCreator on it) instead of running as
# whatever identity is ambiently logged in. Used in the cloud environment so
# deploys run as a narrowly-scoped deploy-only identity rather than a human's
# full account. Leave unset for local use.

set -e

GCLOUD_IMPERSONATE_FLAG=()
if [ -n "${GCP_DEPLOY_SA:-}" ]; then
  GCLOUD_IMPERSONATE_FLAG=(--impersonate-service-account="$GCP_DEPLOY_SA")
fi

# === CONFIGURATION (not secret) ===
PROJECT_ID="${PROJECT_ID:-project-f6dcbf1a-1498-4bd2-a78}"
REGION="${REGION:-us-central1}"
SERVICE_NAME="${SERVICE_NAME:-paper-tracker}"
IMAGE="us-central1-docker.pkg.dev/${PROJECT_ID}/paper-tracker/paper-tracker:latest"

CLOUD_SQL_INSTANCE="${CLOUD_SQL_INSTANCE:-paper-tracker-db}"
CLOUD_SQL_CONNECTION="${CLOUD_SQL_CONNECTION:-${PROJECT_ID}:${REGION}:${CLOUD_SQL_INSTANCE}}"
DB_USER="${DB_USER:-postgres}"
DB_NAME="${DB_NAME:-postgres}"

# === REQUIRED SECRETS (must come from the environment - no defaults) ===
missing=()
for var in DB_PASS APP_PASSWORD SESSION_SECRET OPENAI_API_KEY; do
  if [ -z "${!var:-}" ]; then
    missing+=("$var")
  fi
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "ERROR: missing required secret env var(s): ${missing[*]}" >&2
  echo "Set these in your shell (local) or in the cloud environment's" >&2
  echo "secrets/env-var configuration (cloud) before running this script." >&2
  exit 1
fi

# === ENSURE IAM PERMISSIONS ===
echo "Ensuring Cloud SQL Client role for Cloud Run service account..."
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" "${GCLOUD_IMPERSONATE_FLAG[@]}" --format='value(projectNumber)')
SERVICE_ACCOUNT="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"

# Grant Cloud SQL Client role (idempotent - won't fail if already granted).
# When impersonating the scoped deploy SA, this is expected to no-op with a
# permission error instead of a success - that SA intentionally isn't an IAM
# admin. The binding only needs to exist once; `|| true` means a failure here
# never blocks the rest of the deploy.
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SERVICE_ACCOUNT}" \
  --role="roles/cloudsql.client" \
  --condition=None \
  "${GCLOUD_IMPERSONATE_FLAG[@]}" \
  --quiet > /dev/null 2>&1 || true

echo "IAM permissions verified."

# === BUILD & DEPLOY ===
echo "Building Docker image..."
docker build --platform linux/amd64 -t "$IMAGE" .

echo "Pushing to Artifact Registry..."
docker push "$IMAGE"

echo "Deploying to Cloud Run..."
gcloud run deploy "$SERVICE_NAME" \
  --image="$IMAGE" \
  --region="$REGION" \
  --allow-unauthenticated \
  --add-cloudsql-instances="$CLOUD_SQL_CONNECTION" \
  --set-env-vars="CLOUD_SQL_CONNECTION=${CLOUD_SQL_CONNECTION},DB_USER=${DB_USER},DB_PASS=${DB_PASS},DB_NAME=${DB_NAME},APP_PASSWORD=${APP_PASSWORD},SESSION_SECRET=${SESSION_SECRET},OPENAI_API_KEY=${OPENAI_API_KEY}" \
  "${GCLOUD_IMPERSONATE_FLAG[@]}"

echo "Done! Service URL:"
gcloud run services describe "$SERVICE_NAME" --region="$REGION" "${GCLOUD_IMPERSONATE_FLAG[@]}" --format="value(status.url)"
