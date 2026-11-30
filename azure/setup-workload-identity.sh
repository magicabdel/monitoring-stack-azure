#!/usr/bin/env bash
# One-time Azure setup: storage container + user-assigned managed identity,
# federated with the mimir/loki/tempo ServiceAccounts (AKS Workload Identity),
# and RBAC on the container. Prints the values to put in PROJECT_CONFIG (observability.azure).
#
# Prereqs: az CLI logged in; AKS cluster with --enable-oidc-issuer --enable-workload-identity
#   az aks update -g $AKS_RG -n $AKS_NAME --enable-oidc-issuer --enable-workload-identity
set -euo pipefail
: "${RG:?resource group for storage + identity}"
: "${LOCATION:?e.g. westeurope}"
: "${AKS_RG:?AKS resource group}"
: "${AKS_NAME:?AKS cluster name}"
: "${STORAGE_ACCOUNT:?globally unique storage account name}"
CONTAINER=${CONTAINER:-observability}
IDENTITY=${IDENTITY:-observability-storage}
NAMESPACE=${NAMESPACE:-observability}   # must match observability.namespace in PROJECT_CONFIG
# must match observability.azure.serviceAccounts.*.name in PROJECT_CONFIG
SERVICE_ACCOUNTS=${SERVICE_ACCOUNTS:-"mimir loki tempo"}

az storage account show -g "$RG" -n "$STORAGE_ACCOUNT" >/dev/null 2>&1 || \
  az storage account create -g "$RG" -n "$STORAGE_ACCOUNT" -l "$LOCATION" \
    --sku Standard_ZRS --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --allow-shared-key-access false
az storage container-rm show -g "$RG" --storage-account "$STORAGE_ACCOUNT" -n "$CONTAINER" >/dev/null 2>&1 || \
  az storage container-rm create -g "$RG" --storage-account "$STORAGE_ACCOUNT" -n "$CONTAINER" >/dev/null

az identity show -g "$RG" -n "$IDENTITY" >/dev/null 2>&1 || az identity create -g "$RG" -n "$IDENTITY" -l "$LOCATION" >/dev/null
CLIENT_ID=$(az identity show -g "$RG" -n "$IDENTITY" --query clientId -o tsv)
PRINCIPAL_ID=$(az identity show -g "$RG" -n "$IDENTITY" --query principalId -o tsv)
TENANT_ID=$(az account show --query tenantId -o tsv)
ISSUER=$(az aks show -g "$AKS_RG" -n "$AKS_NAME" --query oidcIssuerProfile.issuerUrl -o tsv)

for sa in $SERVICE_ACCOUNTS; do
  az identity federated-credential create -g "$RG" --identity-name "$IDENTITY" \
    -n "${NAMESPACE}-${sa}" --issuer "$ISSUER" \
    --subject "system:serviceaccount:${NAMESPACE}:${sa}" \
    --audiences api://AzureADTokenExchange >/dev/null
done

SA_ID=$(az storage account show -g "$RG" -n "$STORAGE_ACCOUNT" --query id -o tsv)
az role assignment create --assignee-object-id "$PRINCIPAL_ID" --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" \
  --scope "$SA_ID/blobServices/default/containers/$CONTAINER" >/dev/null

cat <<OUT

Existing ServiceAccounts (create: false) need the annotation:
$(for sa in $SERVICE_ACCOUNTS; do echo "  kubectl -n $NAMESPACE annotate sa $sa azure.workload.identity/client-id=$CLIENT_ID --overwrite"; done)

Put this in your PROJECT_CONFIG file (clientId/tenantId only used for create: true):
observability:
  azure:
    tenantId: $TENANT_ID
    clientId: $CLIENT_ID
    storageAccount: $STORAGE_ACCOUNT
    container: $CONTAINER
OUT
