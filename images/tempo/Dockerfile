# grafana/tempo (already rootless, USER 10001) + custom CAs.
ARG BASE_IMAGE=docker.io/grafana/tempo:3.1.1
FROM ${BASE_IMAGE}

# Custom CA certificates from <repo>/certs (named build context "certs").
# Go loads SSL_CERT_FILE (default bundle, kept) + every file in SSL_CERT_DIR.
# u=rwX,go=rX: files 0644, directory 0755 (a plain 0444 would also apply to the
# directory and make the certs unreadable for the non-root user)
COPY --from=certs --chmod=u=rwX,go=rX . /etc/ssl/custom-certs/
ENV SSL_CERT_DIR=/etc/ssl/custom-certs
USER 10001:10001
ENTRYPOINT ["/tempo"]
