#!/usr/bin/env bash
# Print the Grafana OIDC endpoints (observability.grafana.oidc.*) from an issuer's
# discovery document, ready to paste into PROJECT_CONFIG. Grafana itself has no discovery.
# Usage: tools/oidc-endpoints.sh https://idp.example.com/realms/xyz [curl options, e.g. --cacert certs/sg-unipass.crt]
set -euo pipefail
issuer=${1:?usage: $0 <issuer-url> [curl options]}; shift
curl -fsS "$@" "${issuer%/}/.well-known/openid-configuration" | jq -r '
  "      authUrl: \(.authorization_endpoint)",
  "      tokenUrl: \(.token_endpoint)",
  "      apiUrl: \(.userinfo_endpoint)",
  (if .end_session_endpoint then "      signoutRedirectUrl: \(.end_session_endpoint)" else empty end),
  "      # scopes supported: \((.scopes_supported // []) | join(" "))",
  "      # claims supported: \((.claims_supported // []) | join(" "))"'
