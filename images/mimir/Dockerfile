# Rootless rebuild of grafana/mimir (upstream image declares USER 0) + custom CAs.
# The custom CAs (named build context "certs" = *.crt/*.pem from <repo>/certs) are
# MERGED with the image's default bundle into ONE file, used as SSL_CERT_FILE.
ARG BASE_IMAGE=docker.io/grafana/mimir:3.2.3
ARG HELPER_IMAGE=docker.io/library/alpine:3.22

FROM ${BASE_IMAGE} AS base

# build-time helper only (the final image has no shell): concatenate the bundles
FROM --platform=$BUILDPLATFORM ${HELPER_IMAGE} AS bundle
COPY --from=base /etc/ssl/certs/ca-certificates.crt /in/base.crt
COPY --from=certs . /in/custom/
RUN set -e; { cat /in/base.crt; for f in /in/custom/*; do [ -f "$f" ] || continue; echo; cat "$f"; done; echo; } > /ca-certificates.crt \
 && echo "bundle: $(grep -c 'BEGIN CERTIFICATE' /in/base.crt) default + $(cat /in/custom/* 2>/dev/null | grep -c 'BEGIN CERTIFICATE') custom = $(grep -c 'BEGIN CERTIFICATE' /ca-certificates.crt)"

FROM base
COPY --from=bundle --chmod=0644 /ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
USER 10001:10001
ENTRYPOINT ["/bin/mimir"]
