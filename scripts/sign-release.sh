#!/bin/bash
# Builds the release package with Developer ID signatures (hardened runtime), then
# signs, notarizes and staples it: bin/release/container-installer-signed.pkg.
# Settings: the APPLE_* variables of dot.env, from the environment or else from .env.
# Arguments are passed to `make release` (e.g. RELEASE_VERSION=..., CLUSTER_SHIM_BINARY=...).
set -euo pipefail
cd "$(dirname "$0")/.."

VARS=(APPLE_CERTIFICATE_P12 APPLE_INSTALLER_P12 APPLE_TEAM_ID APPLE_API_KEY_ID APPLE_API_ISSUER APPLE_API_KEY_P8)
for v in "${VARS[@]}" APPLE_CERTIFICATE_PASSWORD APPLE_INSTALLER_PASSWORD; do
  if [[ -z "${!v:-}" && -f .env ]]; then
    val="$(grep "^$v=" .env | head -1 | cut -d= -f2-)" || true
    export "$v=$val"
  fi
done
missing=(); for v in "${VARS[@]}"; do [[ -n "${!v:-}" ]] || missing+=("$v"); done
[[ ${#missing[@]} -eq 0 ]] || { echo "error: signing variables missing: ${missing[*]}" >&2; exit 1; }

work="$(mktemp -d)"; chmod 700 "$work"
KEYCHAIN="$work/signing.keychain-db"; kc_password="$(openssl rand -hex 16)"
SEARCH_LIST=(); while IFS= read -r kc; do SEARCH_LIST+=("$kc"); done < <(security list-keychains -d user | sed 's/^ *"//; s/"$//')
cleanup() {
  if [[ ${#SEARCH_LIST[@]} -gt 0 ]]; then security list-keychains -d user -s "${SEARCH_LIST[@]}" || true; fi
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

security create-keychain -p "$kc_password" "$KEYCHAIN"
security set-keychain-settings -lut 7200 "$KEYCHAIN"
security unlock-keychain -p "$kc_password" "$KEYCHAIN"
base64 --decode <<<"$APPLE_CERTIFICATE_P12" >"$work/app.p12"
base64 --decode <<<"$APPLE_INSTALLER_P12" >"$work/installer.p12"
security import "$work/app.p12" -k "$KEYCHAIN" -P "${APPLE_CERTIFICATE_PASSWORD:-}" -T /usr/bin/codesign >/dev/null
security import "$work/installer.p12" -k "$KEYCHAIN" -P "${APPLE_INSTALLER_PASSWORD:-}" -T /usr/bin/productsign >/dev/null
rm -f "$work/app.p12" "$work/installer.p12"
# Apple's Developer ID intermediate: without it a user whose keychains lack it (such as
# a CI runner's) cannot build the chain, and the identities are not valid.
security import signing/DeveloperIDG2CA.cer -k "$KEYCHAIN" >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kc_password" "$KEYCHAIN" >/dev/null
# codesign and productsign find identities only in the search list; restored on exit.
security list-keychains -d user -s "$KEYCHAIN" ${SEARCH_LIST[@]+"${SEARCH_LIST[@]}"}

identity() {
  security find-identity -v "$KEYCHAIN" |
    awk -v kind="$1" -v team="($APPLE_TEAM_ID)" 'index($0, kind) && index($0, team) { print $2; exit }'
}
app_id="$(identity "Developer ID Application")"
installer_id="$(identity "Developer ID Installer")"
if [[ -z "$app_id" || -z "$installer_id" ]]; then
  # Names and validity only (no secrets), to show why an identity is not valid.
  echo "keychain search list:" >&2; security list-keychains -d user >&2 || true
  echo "identities in the signing keychain (including invalid ones):" >&2
  security find-identity "$KEYCHAIN" >&2 || true
fi
[[ -n "$app_id" ]] || { echo "error: no Developer ID Application identity for team $APPLE_TEAM_ID" >&2; exit 1; }
[[ -n "$installer_id" ]] || { echo "error: no Developer ID Installer identity for team $APPLE_TEAM_ID" >&2; exit 1; }

make release SIGNING_ID_PREFIX=io.soylent.container. PKG_IDENTIFIER=io.soylent.container-installer \
  CODESIGN_OPTS="--force --options runtime --timestamp --keychain $KEYCHAIN --sign $app_id" "$@"

unsigned=bin/release/container-installer-unsigned.pkg
signed=bin/release/container-installer-signed.pkg
rm -f "$signed"
productsign --keychain "$KEYCHAIN" --timestamp --sign "$installer_id" "$unsigned" "$signed"

base64 --decode <<<"$APPLE_API_KEY_P8" >"$work/api-key.p8"
auth=(--key "$work/api-key.p8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
result="$(xcrun notarytool submit "$signed" "${auth[@]}" --wait --timeout 30m --output-format plist)" || true
status="$(plutil -extract status raw - <<<"$result" 2>/dev/null)" || { echo "notarization did not finish: $result" >&2; exit 1; }
if [[ "$status" != Accepted ]]; then
  id="$(plutil -extract id raw - <<<"$result")"
  echo "notarization $status (submission $id):" >&2
  xcrun notarytool log "$id" "${auth[@]}" >&2 || true
  exit 1
fi
xcrun stapler staple "$signed"
spctl -a -vv -t install "$signed"
echo "$signed"
