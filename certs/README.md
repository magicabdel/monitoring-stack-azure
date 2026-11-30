# certs/

Put your custom CA certificates here (PEM, e.g. `corporate-root-ca.crt`). They are
**git-ignored**: only this README and `.gitkeep` are tracked.

`images/push-images.sh` bakes every file of this directory into the images that
talk to Azure (Mimir, Loki, Tempo) at `/etc/ssl/custom-certs/` and sets
`SSL_CERT_DIR=/etc/ssl/custom-certs`. Go then trusts the image's default CA bundle
(`SSL_CERT_FILE`) **plus** these certificates, e.g. for a TLS-inspecting proxy or
private CAs in front of `login.microsoftonline.com` / the storage account.

Re-run `images/push-images.sh` after adding or rotating a certificate.
