# observability-stack

Helmfile (`helmfile.d/00-monitoring.yaml.gotmpl`), with all charts **vendored in `charts/`**, deploying into namespace **`observability.namespace`** (default `observability`) on **AKS**:

| # | Release | Chart (source, vendored in `charts/`) | Version |
|---|---------|-------|---------|
| 01 | kube-prometheus-stack (Prometheus Operator, Prometheus → remote_write to Mimir, Alertmanager, kube-state-metrics, dashboards; node-exporter disabled) | prometheus-community/kube-prometheus-stack | 94.2.2 |
| 02 | mimir (classic architecture, no Kafka) | grafana/mimir-distributed | 6.2.2 |
| 03 | loki (monolithic) | grafana-community/loki | 21.6.4 |
| 04 | tempo (single binary; metrics-generator → Mimir) | grafana-community/tempo | 3.2.1 |
| 05 | grafana (datasources: Mimir, Alertmanager, Loki, Tempo) | grafana-community/grafana | 14.6.1 |

All settings come from the project-wide config file given by **`$PROJECT_CONFIG`** (required). Only its
**`observability`** key is used, as `.Values.observability` in `values/observability/*.gotmpl`. See
[`values/observability/project-config.example.yaml`](values/observability/project-config.example.yaml).

```yaml
# $PROJECT_CONFIG
otherStuff: ...
observability:
  clusterName: my-cluster
  registry: { url: ..., pullSecret: "" }
  images:   { grafana: { name: grafana, tag: 13.3.2-distroless }, ... }
  azure:    { tenantId: ..., clientId: ..., storageAccount: ..., container: ..., prefixes: {...} }
  retention: { mimir: 30d }
```

## Storage mode: `useStorageAccount`
`observability.useStorageAccount` in `$PROJECT_CONFIG` (default `true`):

| | `true` (storage account) | `false` (volumes only) |
|---|---|---|
| Metrics | Prometheus (24h) → **Mimir** → Azure Blob (`retention.mimir`) | **no Mimir**; Prometheus TSDB on its PVC (`retention.prometheusLocal`, `volumes.prometheus`) |
| Logs | Loki → Azure Blob | Loki filesystem on its PVC (`volumes.loki`) |
| Traces | Tempo → Azure Blob | Tempo local backend on its PVC (`volumes.tempo`) |
| Tempo metrics-generator | → Mimir distributor | → Prometheus (`enableRemoteWriteReceiver`) |
| Grafana default datasource | Mimir (query-frontend) | Prometheus |
| Workload Identity / `azure:` | used | not used (plain ServiceAccounts, `azure:` can be omitted) |

Retention applies in both modes: `retention.loki` (Loki compactor) and `retention.tempo`.
Volumes-only mode is single-replica and limited by PVC size: no long-term or HA metrics.

## Object storage: Azure Blob + Managed Identity
One storage account, **one container**, one prefix per service:

```
<storageAccount>/<container>/
├── mimirblocks/        Mimir TSDB blocks
├── mimirruler/         Mimir ruler store (ruler disabled, reserved)
├── mimiralertmanager/  Mimir alertmanager store (disabled, reserved)
├── loki/               Loki chunks + TSDB index
├── lokiruler/          Loki ruler store
└── tempo/              Tempo trace blocks
```
(Mimir only accepts letters + digits in prefixes.)

Auth is **AKS Workload Identity** with a **user-assigned managed identity**, no keys or secrets:
- The pods of Mimir, Loki and Tempo are labelled `azure.workload.identity/use: "true"` and run with
  the ServiceAccounts set in `observability.azure.serviceAccounts`:
  ```yaml
  azure:
    serviceAccounts:
      mimir: { name: mimir-sa, create: false }   # existing SA (default): no clientId/tenantId needed
      loki:  { name: loki-sa,  create: false }
      tempo: { name: tempo, create: true, clientId: <id> }   # created here with client-id annotation
    # clientId: <id>   # only for create: true (global default for all SAs)
    # tenantId: <id>   # optional, the webhook defaults to the cluster's tenant
  ```
  - `create: false`: use an existing ServiceAccount, which must already carry the
    `azure.workload.identity/client-id` annotation. The pod spec still sets
    `automountServiceAccountToken: false`.
  - `create: true`: the SA is created with `automountServiceAccountToken: false` + `client-id`
    (+ `tenant-id` if set). Rendering fails if no `clientId` is configured.
  - Every SA name needs a federated credential `system:serviceaccount:<namespace>:<name>` on the
    identity (`SERVICE_ACCOUNTS="..."` for `azure/setup-workload-identity.sh`).
- The workload-identity webhook injects `AZURE_CLIENT_ID/TENANT_ID/FEDERATED_TOKEN_FILE` and its
  own projected token (`/var/run/secrets/azure/tokens`). This works with
  `automountServiceAccountToken: false`.
- Mimir and Loki use the Thanos objstore Azure client (no key ⇒ `DefaultAzureCredential` ⇒ workload
  identity). Tempo uses `use_federated_token: true`.
- The identity gets **Storage Blob Data Contributor** on the container only.

One-time setup (creates storage account/container, identity, 3 federated credentials, role assignment):
```bash
az aks update -g $AKS_RG -n $AKS_NAME --enable-oidc-issuer --enable-workload-identity
RG=rg-observability LOCATION=westeurope AKS_RG=$AKS_RG AKS_NAME=$AKS_NAME \
STORAGE_ACCOUNT=myobservabilitysa azure/setup-workload-identity.sh
# -> copy the printed values into observability.azure of your PROJECT_CONFIG
```

## Charts
All charts, including their subcharts, are vendored under `charts/<name>/`, and the helmfile uses
them with `skipDeps: true`, so no Helm repository access is needed at deploy time.
`mimir-distributed` carries one local patch (pod-level `automountServiceAccountToken`, see below).
To bump a chart, edit the version in `charts/update-charts.sh`, run it, review the diff, then
re-check images (`images/generate-images-list.sh`).

## Mimir endpoints (no gateway)
The Mimir nginx gateway is disabled: Istio sidecars provide mTLS/retries, and clients call the
components directly:
- write (Prometheus remote_write, Tempo metrics-generator): `http://mimir-distributor.<ns>.svc:8080/api/v1/push`
- read (Grafana datasource): `http://mimir-query-frontend.<ns>.svc:8080/prometheus`

The chart's `mimir-smoke-test` (a `helm test` hook, never run by `helmfile apply`) still targets the
gateway URL, so don't run `helm test` on the mimir release.

## Namespace
Set `observability.namespace` in `$PROJECT_CONFIG` (default `observability`). The releases use it, and
every in-cluster URL (Prometheus/Tempo remote_write to Mimir, Grafana datasources) is built from
`.Release.Namespace`. Outside the repo, also update:
- the federated credential subjects `system:serviceaccount:<namespace>:<sa>` on the managed identity
  (`NAMESPACE=<namespace> azure/setup-workload-identity.sh`)
- the existing ServiceAccounts (`create: false`) and the pull secret, which must live in that namespace.

## Grafana login with OIDC
`observability.grafana.oidc` in `$PROJECT_CONFIG` configures Grafana's `[auth.generic_oauth]` for a
custom OIDC provider. It's off by default.

```yaml
grafana:
  rootUrl: https://grafana.example.com          # redirect URI on the provider: <rootUrl>/login/generic_oauth
  useProxy: false                               # true: Grafana gets observability.proxy env
  oidc:
    enabled: true
    clientId: grafana
    clientSecret: { secretName: grafana-oidc, key: client-secret }   # or { value: "..." }
    authUrl: ...          # copy once: tools/oidc-endpoints.sh <issuer-url>
    tokenUrl: ...
    apiUrl: ...
    roleAttributePath: "contains(groups[*], 'grafana-admins') && 'Admin' || 'Viewer'"
    caFromCerts: true     # trust certs/*.crt for the token/userinfo calls (tls_client_ca)
```
- **Endpoints**: Grafana has no OIDC discovery. `tools/oidc-endpoints.sh <issuer-url> [--cacert ...]`
  prints the lines to paste (from `/.well-known/openid-configuration`).
- **Client secret**: by default an existing Secret:
  `kubectl -n <ns> create secret generic grafana-oidc --from-literal=client-secret=...`. Use
  `clientSecret.value` only if `PROJECT_CONFIG` itself is kept secret (the chart then creates the
  Secret, and the value appears in rendered manifests and the Helm release).
- **CA**: `caFromCerts: true` builds a `grafana-oidc-ca` ConfigMap from `certs/*.crt|*.pem` and sets
  `tls_client_ca`. Grafana then trusts only these CAs for the provider.
- Rendering fails with a clear message if `rootUrl`, `clientId`, `authUrl`, `tokenUrl` or `apiUrl`
  is missing. Optional keys and their defaults are listed in the example config.

## Custom CA certificates and proxy
Mimir, Loki and Tempo call Azure (storage account + `login.microsoftonline.com` for the Workload
Identity token exchange).

- **CA certificates**: put the PEM files (`*.crt`) in [`certs/`](certs/README.md). Its content is
  git-ignored. `images/push-images.sh` builds Mimir, Loki and Tempo (`build:` entries in
  `images/images.txt`) with them **merged into the default CA bundle**
  (`/etc/ssl/certs/ca-certificates.crt` = `SSL_CERT_FILE`; a build-time alpine stage concatenates them). Re-run the script after adding or rotating a certificate.
- **Proxy**: `observability.proxy` in `$PROJECT_CONFIG`:
  ```yaml
  proxy:
    httpProxy: http://proxy.example.com:3128
    httpsProxy: http://proxy.example.com:3128
    noProxy: localhost,127.0.0.1,.svc,.svc.cluster.local,.cluster.local,10.0.0.0/8,...
  ```
  This sets `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY` (upper and lower case) on the Mimir, Loki and Tempo
  pods only. Leave both proxies empty to set nothing. **`noProxy` must cover all in-cluster traffic**:
  the pod and service CIDRs, the cluster domain and localhost, because Mimir's gRPC clients dial pod
  IPs and honour `HTTPS_PROXY`. Add the storage account host if a private endpoint must bypass the
  proxy.

## Requirements
`helm` and `helmfile` (no kustomize needed), and an AKS cluster with OIDC issuer + workload
identity enabled.

## Security constraints
- **`automountServiceAccountToken: false`** on every ServiceAccount **and** every pod spec
  (incl. `Prometheus`/`Alertmanager` CRs). The mimir-distributed chart has no pod-level setting for it,
  so the vendored chart is **patched**: `charts/update-charts.sh` adds
  `automountServiceAccountToken: {{ .Values.automountServiceAccountToken | default false }}` after
  each pod-spec `serviceAccountName:` (19 templates). The script re-applies the patch on every chart
  update and fails if the count changes. The patched chart also works with plain `helm`.
- **`runAsNonRoot: true`** with an explicit numeric `runAsUser` on every pod.
- Components that must call the Kubernetes API (prometheus-operator, Prometheus k8s SD,
  kube-state-metrics, Grafana dashboards sidecar) get an **explicit projected short-lived token**
  (`kube-api-access` volume) mounted only into the container that needs it.
- Removed components that need root or API access: Grafana `initChownData`, the operator admission
  webhook and its certgen Jobs, Loki gateway/canary/memcached/rules-sidecar, Mimir nginx gateway, Mimir rollout-operator
  (so zone-aware replication is disabled), Kafka, MinIO.

## Images
Two locations, both in `observability.registry` of `$PROJECT_CONFIG`:

| Setting | Used by | Layout |
|---|---|---|
| `registry.url` | **the pods (pull)**, e.g. your Harbor | `<url>/<name>:<tag>`, one repository per image |
| `registry.mirrorUrl` | `images/push-images.sh` only (transport, e.g. ECR) | `<mirrorUrl>:<name>-<tag>`, **one** repository, one tag per image, so you don't have to create a repository per image |

Harbor then replicates or mirrors `<mirrorUrl>:<name>-<tag>` into `<url>/<name>:<tag>`.

```yaml
registry:
  url: harbor.example.com/observability                                          # pull
  mirrorUrl: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/my-project/images    # push transport
  pullSecret: ""        # optional Secret name -> imagePullSecrets on every pod ("" = none)
images:
  grafana: { name: grafana, tag: 13.3.2-distroless }
  # pods:   harbor.example.com/observability/grafana:13.3.2-distroless
  # pushed: 123456789012.dkr.ecr.eu-west-1.amazonaws.com/my-project/images:grafana-13.3.2-distroless
  ...
```

[`images/images.txt`](images/images.txt) lists the upstream sources. `build:<dir>` entries are rebuilt
rootless from `images/<dir>/Dockerfile` (Mimir: upstream USER 0, rebuilt as 10001).

Push everything to the transport repository (`observability.registry.mirrorUrl`, override with `REPOSITORY_URL=`):
```bash
AWS_PROFILE=<profile> PROJECT_CONFIG=/path/to/project-config.yaml images/push-images.sh   # requires AWS_PROFILE
PROJECT_CONFIG=... DRY_RUN=1 images/push-images.sh                  # show what would be done
```
The script fails if `images.txt` and `observability.images` disagree (keep the one-line `{ name: …, tag: … }` form there; the script parses it without yq). When everything has been
pushed, it prints all pushed image references (one per line) and the `pushed -> pull` mapping for
the Harbor replication. Copies keep all architectures. Rebuilt
images are built for linux/amd64 + linux/arm64.

`images/generate-images-list.sh [--check]` prints the image references the helmfile really deploys.

Optional pull secret (`kubernetes.io/dockerconfigjson`) in namespace `observability` (`observability.namespace`). Create it, then set
`observability.registry.pullSecret: <secret-name>` (empty = no `imagePullSecrets`):
```bash
kubectl -n observability create secret docker-registry <secret-name> \
  --docker-server=<registry host> --docker-username=<user> --docker-password=<password>
```

## Deploy
```bash
PROJECT_CONFIG=/path/to/project-config.yaml helmfile apply      # or: helmfile template
```
