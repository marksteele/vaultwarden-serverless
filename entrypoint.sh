#!/bin/sh
set -euo

mkdir -p /tmp/data

# Sync all 3 key files into /tmp/data if not present
if [ ! -f /tmp/data/rsa_key.pem ]; then
    cp /etc/vaultwarden/keys/* /tmp/data/
fi

# Fetch secrets from Secrets Manager and export variables
if [ -n "${SECRET_ARN:-}" ]; then
  echo "Fetching app credentials from Secrets Manager..."
  SECRET_JSON=$(aws secretsmanager get-secret-value \
    --secret-id "$SECRET_ARN" \
    --query SecretString \
    --output text)

  export DATABASE_URL=$(echo "$SECRET_JSON" | jq -r .DATABASE_URL)
  export ADMIN_TOKEN=$(echo "$SECRET_JSON" | jq -r '.ADMIN_TOKEN // empty')
  
  # --- Add SES SMTP credential extraction ---
  export SMTP_USERNAME=$(echo "$SECRET_JSON" | jq -r '.SMTP_USERNAME // empty')
  export SMTP_PASSWORD=$(echo "$SECRET_JSON" | jq -r '.SMTP_PASSWORD // empty')
fi

echo "RSA Key MD5: $(md5sum /tmp/data/rsa_key.pem | awk '{print $1}')"
exec /vaultwarden
