# ==============================================================================
# Stage 1: Key Generator (Build Stage)
# ==============================================================================
FROM --platform=$BUILDPLATFORM alpine:latest AS key-builder

RUN apk add --no-cache openssl

# Generate ALL THREE required key formats (PEM, PUB DER, PRIV DER)
# Use 644 so the non-root vaultwarden user can read them from /etc/vaultwarden/keys/
RUN mkdir -p /keys && \
    openssl genrsa -out /keys/rsa_key.pem 2048 && \
    openssl rsa -in /keys/rsa_key.pem -outform DER -out /keys/rsa_key.der && \
    openssl rsa -in /keys/rsa_key.pem -pubout -outform DER -out /keys/rsa_key.pub.der && \
    chmod 644 /keys/rsa_key.pem /keys/rsa_key.der /keys/rsa_key.pub.der

# ==============================================================================
# Stage 2: Final Runtime Image
# ==============================================================================
FROM vaultwarden/server:latest

# Install AWS CLI and jq for secret retrieval at startup
RUN apt-get update && \
    apt-get install -y --no-install-recommends awscli jq && \
    rm -rf /var/lib/apt/lists/*

# Copy AWS Lambda Web Adapter
COPY --from=public.ecr.aws/awsguru/aws-lambda-adapter:0.8.4 /lambda-adapter /opt/extensions/lambda-adapter

# Copy all static keys into template location
COPY --from=key-builder /keys/ /etc/vaultwarden/keys/

ENV ROCKET_PORT=8080 \
    AWS_LWA_PORT=8080 \
    AWS_LWA_READINESS_CHECK_PATH=/alive \
    DATABASE_TIMEOUT=60 \
    AWS_LWA_READINESS_CHECK_TIMEOUT_MS=20000 \
    DATA_FOLDER=/tmp/data

EXPOSE 8080

COPY --chmod=755 entrypoint.sh /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
