# certs/

Put your custom CA certificates here (PEM, e.g. `corporate-root-ca.crt`). They are
**git-ignored**: only this README and `.gitkeep` are tracked.

`images/push-images.sh` builds the images that talk to Azure (Mimir, Loki, Tempo) with these
certificates **merged into the image's default CA bundle** (one file,
`/etc/ssl/certs/ca-certificates.crt`, `SSL_CERT_FILE`), e.g. for a TLS-inspecting
proxy or private CAs in front of `login.microsoftonline.com` / the storage account.

Re-run `images/push-images.sh` after adding or rotating a certificate.
