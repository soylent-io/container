#!/bin/bash
# Uploads the signing settings from .env (see dot.env) to GitHub Actions:
# certificates, passwords and the API key as secrets, identifiers as variables.
# Usage: scripts/push-signing-secrets.sh [owner/repo]  (default: soylent-io/container)
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="${1:-soylent-io/container}"
[[ -f .env ]] || { echo "error: no .env (copy dot.env and fill it in)" >&2; exit 1; }
SECRETS=(APPLE_CERTIFICATE_P12 APPLE_CERTIFICATE_PASSWORD APPLE_INSTALLER_P12 APPLE_INSTALLER_PASSWORD APPLE_API_KEY_P8)
VARIABLES=(APPLE_TEAM_ID APPLE_API_KEY_ID APPLE_API_ISSUER)
value() { grep "^$1=" .env | head -1 | cut -d= -f2-; }
for name in "${SECRETS[@]}"; do
  v="$(value "$name")"
  # GitHub can't store an empty secret; the signing script treats a missing password as empty.
  if [[ -z "$v" ]]; then echo "skip $name (empty)"; continue; fi
  printf "%s" "$v" | gh secret set "$name" -R "$REPO"  # stdin keeps it off the command line
done
for name in "${VARIABLES[@]}"; do
  v="$(value "$name")"
  [[ -n "$v" ]] || { echo "error: $name is empty" >&2; exit 1; }
  gh variable set "$name" -R "$REPO" --body "$v"
done
