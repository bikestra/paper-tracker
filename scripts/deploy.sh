#!/bin/bash
# Builds the image and rolls it out to the existing Cloud Run service.
#
# Changes only the image: secrets (Secret Manager), service account, database
# connection and access settings live on the service (see scripts/gcp-setup.sh)
# and are left alone, so this script needs no secrets.
#
# Normally run by .github/workflows/deploy.yml after approval. It also works
# from a laptop logged in to gcloud, with Docker configured once via:
#   gcloud auth configure-docker us-central1-docker.pkg.dev
# Don't run it from a Claude cloud session: those hold no Google credentials.

set -euo pipefail
cd "$(dirname "$0")/.."

PROJECT_ID="${PROJECT_ID:-project-f6dcbf1a-1498-4bd2-a78}"
REGION="${REGION:-us-central1}"
SERVICE_NAME="${SERVICE_NAME:-paper-tracker}"
TAG="$(git describe --always --dirty --abbrev=12 --exclude='*')"
IMAGE="us-central1-docker.pkg.dev/${PROJECT_ID}/paper-tracker/paper-tracker:${TAG}"

echo "Building ${IMAGE}..."
docker build --platform linux/amd64 -t "$IMAGE" .

echo "Pushing to Artifact Registry..."
docker push "$IMAGE"

echo "Deploying to Cloud Run..."
gcloud run services update "$SERVICE_NAME" \
  --project="$PROJECT_ID" --region="$REGION" --image="$IMAGE" --quiet

echo "Done! Service URL:"
gcloud run services describe "$SERVICE_NAME" \
  --project="$PROJECT_ID" --region="$REGION" --format="value(status.url)"
