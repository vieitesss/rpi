#!/usr/bin/env bash
# Pull the homelab secrets from GCP Secret Manager into a 0600 env file that
# Compose reads (env_file). Runs only on deploy, so nothing polls Secret Manager.
# Never prints a value. The notes set goes to its own file so the app never sees
# the backup credentials.
set -euo pipefail

out=${1:?usage: secrets.sh <env file> [backup|notes]}
set_name=${2:-backup}
project=${GCP_PROJECT:?set GCP_PROJECT in .env}

# ENV_VAR=secret-name, or ENV_VAR=secret-name#key for one key of a JSON secret
case $set_name in
  backup)
    secrets=(
      B2_ACCOUNT_ID=rpi-b2-account-id
      B2_ACCOUNT_KEY=rpi-b2-account-key
      RPI_RESTIC_PASSWORD=restic_password
      NTFY_TOPIC=ntfy_backup_error
    )
    ;;
  notes) secrets=(NOTES_API_TOKEN=rpi_static_credentials#notes_api_token) ;;
  *) echo "unknown secret set: $set_name (want backup or notes)" >&2; exit 1 ;;
esac

umask 077
mkdir -p "$(dirname "$out")"
tmp=$(mktemp "$out.XXXXXX")
trap 'rm -f "$tmp"' EXIT

for pair in "${secrets[@]}"; do
  name=${pair%%=*}
  ref=${pair#*=}
  secret=${ref%%#*}
  value=$(gcloud secrets versions access latest --secret="$secret" --project="$project")
  if [[ $ref == *"#"* ]]; then
    # jq -e fails on a missing or null key, so the old env file stays in place.
    value=$(jq -er --arg key "${ref#*#}" '.[$key]' <<<"$value")
  fi
  # Single quotes keep Compose from interpolating `$` in the value.
  if [[ $value == *"'"* || $value == *$'\n'* ]]; then
    echo "secret $ref contains a single quote or newline; cannot write it as an env file value" >&2
    exit 1
  fi
  printf "%s='%s'\n" "$name" "$value" >>"$tmp"
done

mv "$tmp" "$out"
trap - EXIT
echo "wrote ${#secrets[@]} secrets to $out"
