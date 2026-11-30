# Rootless rebuild of grafana/mimir (upstream image declares USER 0).
# Static Go binary; UID/GID 10001 matches the mimir-distributed chart podSecurityContext.
ARG BASE_IMAGE=docker.io/grafana/mimir:3.2.3
FROM ${BASE_IMAGE}
USER 10001:10001
ENTRYPOINT ["/bin/mimir"]
