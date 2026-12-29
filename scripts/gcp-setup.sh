#!/bin/bash
# One-time Google Cloud setup for approved deploys from GitHub Actions.
#
# Run this yourself, as the project owner, in Google Cloud Shell
# (https://shell.cloud.google.com). Never from a Claude session: it needs your
# owner login, which must not be stored there.
#
#   bash scripts/gcp-setup.sh setup     # before the first GitHub deploy
#   bash scripts/gcp-setup.sh cleanup   # after the first GitHub deploy works
#   bash scripts/gcp-setup.sh rotate    # replace all four app secrets
#
# Each command is safe to re-run. Secret values are never printed.

set -euo pipefail

PROJECT_ID="project-f6dcbf1a-1498-4bd2-a78"
PROJECT_NUMBER="531032889576"
REGION="us-central1"
SERVICE="paper-tracker"
AR_REPO="paper-tracker"
SQL_INSTANCE="paper-tracker-db"
DB_USER="postgres"

GITHUB_REPO="bikestra/paper-tracker"
GITHUB_REPO_ID="968980709" # numeric, so a renamed or re-created repo can't match
POOL="github"
PROVIDER="paper-tracker"

DOMAIN="${PROJECT_ID}.iam.gserviceaccount.com"
DEPLOY_SA="paper-tracker-github-deploy@${DOMAIN}"
RUNTIME_SA="paper-tracker-runtime@${DOMAIN}"
OLD_DEPLOY_SA="paper-tracker-cloud-deploy@${DOMAIN}"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"

SECRET_VARS=(DB_PASS APP_PASSWORD SESSION_SECRET OPENAI_API_KEY)

export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

step() { printf '\n==> %s\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# DB_PASS -> paper-tracker-db-pass
secret_name() { echo "paper-tracker-$(echo "$1" | tr 'A-Z_' 'a-z-')"; }

# New service accounts take a little while to become usable in IAM policies.
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" >/dev/null && return 0
    echo "    not ready yet, retrying ($i/5)..." >&2
    sleep 10
  done
  die "gave up on: $*"
}

confirm() {
  if [ "${CLAUDE_CODE_REMOTE:-}" = "true" ]; then
    die "don't run this from a Claude session - use Google Cloud Shell."
  fi
  echo "Project: $PROJECT_ID"
  echo "Account: $(gcloud config get-value account 2>/dev/null)"
  local answer
  read -r -p "$1 Type 'yes' to continue: " answer
  [ "$answer" = "yes" ] || die "cancelled, nothing changed."
}

service_json() { gcloud run services describe "$SERVICE" --region="$REGION" --format=json; }

# Prints a plain-text env var of the live service (empty if unset or a secret).
live_env() {
  python3 -c '
import json, sys
env = json.loads(sys.argv[1])["spec"]["template"]["spec"]["containers"][0].get("env", [])
sys.stdout.write(next((e.get("value") or "" for e in env if e["name"] == sys.argv[2]), ""))
' "$1" "$2"
}

live_service_account() {
  gcloud run services describe "$SERVICE" --region="$REGION" \
    --format='value(spec.template.spec.serviceAccountName)'
}

ensure_service_account() { # email, display name
  gcloud iam service-accounts describe "$1" >/dev/null 2>&1 ||
    gcloud iam service-accounts create "${1%%@*}" --display-name="$2"
}

setup() {
  confirm "This sets up deploys from GitHub and restarts the app once."

  step "Enabling APIs"
  gcloud services enable secretmanager.googleapis.com sts.googleapis.com \
    iamcredentials.googleapis.com iam.googleapis.com

  step "Creating the app's own service account"
  ensure_service_account "$RUNTIME_SA" "Paper Tracker app"
  retry gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$RUNTIME_SA" --role=roles/cloudsql.client --condition=None

  step "Moving the app's secrets into Secret Manager"
  local json var name value
  local move=()
  json="$(service_json)"
  for var in "${SECRET_VARS[@]}"; do
    name="$(secret_name "$var")"
    value="$(live_env "$json" "$var")"
    if [ -n "$value" ]; then
      gcloud secrets describe "$name" >/dev/null 2>&1 ||
        gcloud secrets create "$name" --replication-policy=automatic
      printf '%s' "$value" | gcloud secrets versions add "$name" --data-file=-
      move+=("$var")
    else
      gcloud secrets describe "$name" >/dev/null 2>&1 ||
        die "$var is neither on the live service nor in Secret Manager."
    fi
    retry gcloud secrets add-iam-policy-binding "$name" \
      --member="serviceAccount:$RUNTIME_SA" --role=roles/secretmanager.secretAccessor
  done

  step "Switching the app to that account and those secrets"
  if [ "${#move[@]}" -gt 0 ] || [ "$(live_service_account)" != "$RUNTIME_SA" ]; then
    local args=(--service-account="$RUNTIME_SA")
    if [ "${#move[@]}" -gt 0 ]; then
      local refs=()
      for var in "${move[@]}"; do refs+=("${var}=$(secret_name "$var"):latest"); done
      args+=(--remove-env-vars="$(IFS=,; echo "${move[*]}")")
      args+=(--update-secrets="$(IFS=,; echo "${refs[*]}")")
    fi
    # Permissions can take a minute or so to apply. If the new revision still
    # fails to start, Cloud Run keeps serving the old one; just re-run.
    echo "    waiting 60s for permissions to apply..."
    sleep 60
    gcloud run services update "$SERVICE" --region="$REGION" "${args[@]}"
  else
    echo "    already done"
  fi

  step "Creating the GitHub deploy account"
  ensure_service_account "$DEPLOY_SA" "Paper Tracker deploys from GitHub Actions"
  # This one service only. Not run.admin: it can't create services or change access.
  retry gcloud run services add-iam-policy-binding "$SERVICE" --region="$REGION" \
    --member="serviceAccount:$DEPLOY_SA" --role=roles/run.developer
  # This one image repository only.
  retry gcloud artifacts repositories add-iam-policy-binding "$AR_REPO" --location="$REGION" \
    --member="serviceAccount:$DEPLOY_SA" --role=roles/artifactregistry.writer
  # Deploys may only run as the app's account.
  retry gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" \
    --member="serviceAccount:$DEPLOY_SA" --role=roles/iam.serviceAccountUser

  step "Trusting the approved GitHub workflow (and nothing else)"
  gcloud iam workload-identity-pools describe "$POOL" --location=global >/dev/null 2>&1 ||
    gcloud iam workload-identity-pools create "$POOL" --location=global \
      --display-name="GitHub Actions"
  local condition="assertion.repository_id == '${GITHUB_REPO_ID}'"
  condition+=" && assertion.ref == 'refs/heads/main'"
  condition+=" && assertion.environment == 'production'"
  condition+=" && assertion.workflow_ref == '${GITHUB_REPO}/.github/workflows/deploy.yml@refs/heads/main'"
  local verb=create-oidc
  if gcloud iam workload-identity-pools providers describe "$PROVIDER" \
    --workload-identity-pool="$POOL" --location=global >/dev/null 2>&1; then
    verb=update-oidc
  fi
  gcloud iam workload-identity-pools providers "$verb" "$PROVIDER" \
    --workload-identity-pool="$POOL" --location=global \
    --issuer-uri="https://token.actions.githubusercontent.com" \
    --attribute-mapping="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id" \
    --attribute-condition="$condition"
  retry gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" \
    --role=roles/iam.workloadIdentityUser \
    --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository_id/${GITHUB_REPO_ID}"

  step "Turning on daily database backups and deletion protection"
  gcloud sql instances patch "$SQL_INSTANCE" \
    --backup-start-time=10:00 --retained-backups-count=7 --deletion-protection

  step "Setup finished"
  echo "Open the app and check that your papers are there:"
  gcloud run services describe "$SERVICE" --region="$REGION" --format='value(status.url)'
}

cleanup() {
  [ "$(live_service_account)" = "$RUNTIME_SA" ] ||
    die "the app doesn't use $RUNTIME_SA yet - run 'setup' first."
  confirm "This deletes the old deploy account and old permissions. Only do it after a GitHub deploy has worked."

  step "Removing the old Claude deploy account"
  local role
  for role in run.admin artifactregistry.writer iam.serviceAccountUser viewer; do
    gcloud projects remove-iam-policy-binding "$PROJECT_ID" --condition=None \
      --member="serviceAccount:$OLD_DEPLOY_SA" --role="roles/$role" >/dev/null 2>&1 ||
      echo "    roles/$role was not granted"
  done
  if gcloud iam service-accounts describe "$OLD_DEPLOY_SA" >/dev/null 2>&1; then
    gcloud iam service-accounts delete "$OLD_DEPLOY_SA"
  fi

  step "Removing permissions the default account no longer needs"
  for role in storage.admin cloudsql.client artifactregistry.writer; do
    gcloud projects remove-iam-policy-binding "$PROJECT_ID" --condition=None \
      --member="serviceAccount:$COMPUTE_SA" --role="roles/$role" >/dev/null 2>&1 ||
      echo "    roles/$role was not granted"
  done

  step "Cleanup finished. Remaining project permissions:"
  gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --format='table(bindings.role,bindings.members)'
}

rotate() {
  [ "$(live_service_account)" = "$RUNTIME_SA" ] ||
    die "the app doesn't use Secret Manager yet - run 'setup' first."
  confirm "This replaces all four secrets, restarts the app and logs you out of it."

  local app_password app_password_again openai_key db_pass session_secret
  while true; do
    read -r -s -p "New app login password: " app_password; echo
    read -r -s -p "Same password again: " app_password_again; echo
    if [ -n "$app_password" ] && [ "$app_password" = "$app_password_again" ]; then break; fi
    echo "Empty or didn't match, try again."
  done
  read -r -s -p "New OpenAI API key: " openai_key; echo
  [ -n "$app_password" ] && [ -n "$openai_key" ] || die "both are required, nothing changed."
  db_pass="$(openssl rand -hex 32)"
  session_secret="$(openssl rand -hex 32)"

  step "Saving the new secrets"
  printf '%s' "$app_password" | gcloud secrets versions add "$(secret_name APP_PASSWORD)" --data-file=-
  printf '%s' "$openai_key" | gcloud secrets versions add "$(secret_name OPENAI_API_KEY)" --data-file=-
  printf '%s' "$session_secret" | gcloud secrets versions add "$(secret_name SESSION_SECRET)" --data-file=-
  printf '%s' "$db_pass" | gcloud secrets versions add "$(secret_name DB_PASS)" --data-file=-

  step "Changing the database password and restarting the app"
  gcloud sql users set-password "$DB_USER" --instance="$SQL_INSTANCE" --password="$db_pass"
  gcloud run services update "$SERVICE" --region="$REGION" \
    --update-labels="secrets-rotated=$(date +%Y%m%d-%H%M%S)"

  step "Rotation finished. Now delete the old key in the OpenAI dashboard."
}

case "${1:-}" in
  setup | cleanup | rotate) "$1" ;;
  *) die "usage: bash scripts/gcp-setup.sh setup|cleanup|rotate" ;;
esac
