# grafana/loki (already rootless, USER 10001) + custom CAs.
ARG BASE_IMAGE=docker.io/grafana/loki:3.7.11
FROM ${BASE_IMAGE}

# Custom CA certificates from <repo>/certs (named build context "certs").
# Go loads SSL_CERT_FILE (default bundle, kept) + every file in SSL_CERT_DIR.
COPY --from=certs --chmod=0444 . /etc/ssl/custom-certs/
ENV SSL_CERT_DIR=/etc/ssl/custom-certs
USER 10001:10001
ENTRYPOINT ["/usr/bin/loki"]
