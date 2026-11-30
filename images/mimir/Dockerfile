# Rootless rebuild of grafana/mimir (upstream image declares USER 0) + custom CAs.
# Static Go binary; UID/GID 10001 matches the mimir-distributed chart podSecurityContext.
ARG BASE_IMAGE=docker.io/grafana/mimir:3.2.3
FROM ${BASE_IMAGE}

# Custom CA certificates from <repo>/certs (named build context "certs").
# Go loads SSL_CERT_FILE (default bundle, kept) + every file in SSL_CERT_DIR.
COPY --from=certs --chmod=0444 . /etc/ssl/custom-certs/
ENV SSL_CERT_DIR=/etc/ssl/custom-certs
USER 10001:10001
ENTRYPOINT ["/bin/mimir"]
