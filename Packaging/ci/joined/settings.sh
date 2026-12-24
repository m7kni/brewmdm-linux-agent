#!/usr/bin/env bash
# The synthetic settings for one disposable Compose stack.
set -euo pipefail
work=$1
host=mdm.example.test
secret() { openssl rand 32 | basenc --base64url | tr -d '=\n'; }

echo '== A control plane with its database, an identity provider and HTTPS'
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$host" -addext "subjectAltName=DNS:$host,DNS:id.example.test" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
openssl genrsa -out "$work/provider.pem" 2048 2>/dev/null
echo "DATABASE_PASSWORD=$(openssl rand -hex 24)" >"$work/compose.env"
for key in POLICY_WRAPPING_KEY DEK_WRAPPING_KEY SBOM_ATTESTATION_WRAPPING_KEY MAIL_QUOTA_KEY \
    PREAUTHORIZED_ENROLLMENT_LOOKUP_KEY OIDC_CLIENT_SECRET_MATERIAL OIDC_ATTEMPT_KEY; do
    echo "BREWMDM_$key=$(secret)"
done >"$work/server.env"
# The containers run as other accounts, and everything in here is thrown away with the machine.
chmod 0755 "$work"
chmod 0644 "$work"/*
