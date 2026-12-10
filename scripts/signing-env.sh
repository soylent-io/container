# Signing settings (see dot.env), sourced by the signing scripts from the repository root.
SIGNING_SECRETS=(APPLE_CERTIFICATE_P12 APPLE_CERTIFICATE_PASSWORD APPLE_INSTALLER_P12 APPLE_INSTALLER_PASSWORD APPLE_API_KEY_P8)
SIGNING_VARIABLES=(APPLE_TEAM_ID APPLE_API_KEY_ID APPLE_API_ISSUER)

# Prints NAME's value from .env.
env_value() { grep "^$1=" .env | head -1 | cut -d= -f2- || true; }
