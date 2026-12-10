#!/bin/bash
# Uploads the signing settings from .env (see dot.env) to GitHub Actions:
# certificates, passwords and the API key as secrets, identifiers as variables.
# Usage: scripts/push-signing-secrets.sh [owner/repo]  (default: soylent-io/container)
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="${1:-soylent-io/container}"
[[ -f .env ]] || { echo "error: no .env (copy dot.env and fill it in)" >&2; exit 1; }
source scripts/signing-env.sh
for name in "${SIGNING_SECRETS[@]}"; do
  v="$(env_value "$name")"
  # GitHub can't store an empty secret; the signing script treats a missing password as empty.
  if [[ -z "$v" ]]; then echo "skip $name (empty)"; continue; fi
  printf "%s" "$v" | gh secret set "$name" -R "$REPO"  # stdin keeps it off the command line
done
for name in "${SIGNING_VARIABLES[@]}"; do
  v="$(env_value "$name")"
  [[ -n "$v" ]] || { echo "error: $name is empty" >&2; exit 1; }
  gh variable set "$name" -R "$REPO" --body "$v"
done
