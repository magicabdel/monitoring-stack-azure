#!/usr/bin/env bash
# Diagnose why <storage-account>.blob.core.windows.net resolves to a PUBLIC IP from AKS
# (Private Link). Read-only: only `az ... show/list` calls. Works across subscriptions.
#
# Usage: edit the variables below, then:  bash tools/check-privatelink.sh
set -uo pipefail

# ============================== variables =====================================
STORAGE_ACCOUNT="mystorageaccount"            # storage account name
STORAGE_SUBSCRIPTION="<storage-subscription-id-or-name>"
AKS_SUBSCRIPTION="<aks-subscription-id-or-name>"
AKS_RESOURCE_GROUP="<aks-resource-group>"
AKS_NAME="<aks-cluster-name>"
# Subscriptions to search for privatelink.blob.core.windows.net zones.
# Empty = all subscriptions you can see (central DNS zones often live in a "connectivity" sub).
DNS_ZONE_SUBSCRIPTIONS=""                     # e.g. "sub-a sub-b"
# ==============================================================================

ZONE=privatelink.blob.core.windows.net
ok()   { printf '  \e[32mOK\e[0m   %s\n' "$*"; }
ko()   { printf '  \e[31mKO\e[0m   %s\n' "$*"; }
info() { printf '  ..   %s\n' "$*"; }
hdr()  { printf '\n\e[1m== %s\e[0m\n' "$*"; }

# ---------------------------------------------------------------- 1. storage account
hdr "1. storage account $STORAGE_ACCOUNT (subscription $STORAGE_SUBSCRIPTION)"
SA_JSON=$(az storage account list --subscription "$STORAGE_SUBSCRIPTION" \
  --query "[?name=='$STORAGE_ACCOUNT'] | [0]" -o json 2>/dev/null)
if [[ -z "$SA_JSON" || "$SA_JSON" == "null" ]]; then
  ko "storage account not found in subscription $STORAGE_SUBSCRIPTION"; exit 1
fi
SA_ID=$(jq -r .id <<<"$SA_JSON")
info "id: $SA_ID"
info "publicNetworkAccess: $(jq -r '.publicNetworkAccess // "n/a"' <<<"$SA_JSON")  defaultAction: $(jq -r '.networkRuleSet.defaultAction // "n/a"' <<<"$SA_JSON")"

# ---------------------------------------------------------------- 2. private endpoints
hdr "2. private endpoint connections (need sub-resource 'blob' + Approved)"
PE_IDS=()
while IFS=$'\t' read -r pe state; do
  [[ -z "$pe" ]] && continue
  PE_IDS+=("$pe")
  [[ "$state" == "Approved" ]] && ok "$state  $pe" || ko "$state  $pe  (approve it: Storage account > Networking > Private endpoint connections)"
done < <(jq -r '.privateEndpointConnections[]? | [.privateEndpoint.id, .privateLinkServiceConnectionState.status] | @tsv' <<<"$SA_JSON")
[[ ${#PE_IDS[@]} -eq 0 ]] && ko "no private endpoint connection on the storage account"

BLOB_PE_IPS=()
for pe in "${PE_IDS[@]}"; do
  pe_sub=$(cut -d/ -f3 <<<"$pe"); pe_rg=$(cut -d/ -f5 <<<"$pe"); pe_name=$(basename "$pe")
  PE_JSON=$(az network private-endpoint show --subscription "$pe_sub" --ids "$pe" -o json 2>/dev/null) \
    || { ko "cannot read $pe (no access to subscription $pe_sub?)"; continue; }
  groups=$(jq -r '[.privateLinkServiceConnections[]?.groupIds[]?, .manualPrivateLinkServiceConnections[]?.groupIds[]?] | join(",")' <<<"$PE_JSON")
  info "endpoint $pe_name (sub $pe_sub, rg $pe_rg) sub-resource: $groups  subnet: $(jq -r .subnet.id <<<"$PE_JSON")"
  if [[ ",$groups," == *",blob,"* ]]; then
    ok "sub-resource blob"
    while IFS=$'\t' read -r fqdn ip; do
      info "  $fqdn -> $ip"; [[ "$fqdn" == "$STORAGE_ACCOUNT.blob.core.windows.net" ]] && BLOB_PE_IPS+=("$ip")
    done < <(jq -r '.customDnsConfigs[]? | [.fqdn, .ipAddresses[0]] | @tsv' <<<"$PE_JSON")
    # NIC IP (customDnsConfigs can be empty)
    nic=$(jq -r '.networkInterfaces[0].id // empty' <<<"$PE_JSON")
    [[ -n "$nic" ]] && info "  NIC private IP: $(az network nic show --subscription "$pe_sub" --ids "$nic" --query 'ipConfigurations[0].privateIPAddress' -o tsv 2>/dev/null)"
    zg=$(az network private-endpoint dns-zone-group list --subscription "$pe_sub" -g "$pe_rg" --endpoint-name "$pe_name" \
          --query "[].privateDnsZoneConfigs[].privateDnsZoneId" -o tsv 2>/dev/null)
    if [[ -n "$zg" ]]; then ok "DNS zone group -> $zg"
    else info "no DNS zone group on the endpoint (OK only if a central zone is filled by Azure Policy / the platform team)"; fi
  else
    ko "not a blob endpoint (sub-resource $groups): you need a private endpoint for 'blob'"
  fi
done

# ---------------------------------------------------------------- 3. AKS VNet + DNS servers
hdr "3. AKS $AKS_NAME (subscription $AKS_SUBSCRIPTION): VNet and DNS servers"
AKS_SUBNET=$(az aks show --subscription "$AKS_SUBSCRIPTION" -g "$AKS_RESOURCE_GROUP" -n "$AKS_NAME" \
  --query "agentPoolProfiles[0].vnetSubnetId" -o tsv 2>/dev/null)
if [[ -z "$AKS_SUBNET" || "$AKS_SUBNET" == "None" ]]; then
  NODE_RG=$(az aks show --subscription "$AKS_SUBSCRIPTION" -g "$AKS_RESOURCE_GROUP" -n "$AKS_NAME" --query nodeResourceGroup -o tsv)
  VNET_ID=$(az network vnet list --subscription "$AKS_SUBSCRIPTION" -g "$NODE_RG" --query "[0].id" -o tsv)
  info "AKS uses its managed VNet (node resource group $NODE_RG)"
else
  VNET_ID=${AKS_SUBNET%/subnets/*}
fi
info "AKS VNet: $VNET_ID"
DNS_SERVERS=$(az network vnet show --subscription "$(cut -d/ -f3 <<<"$VNET_ID")" --ids "$VNET_ID" --query "dhcpOptions.dnsServers" -o tsv 2>/dev/null | tr '\n' ' ')
if [[ -z "${DNS_SERVERS// }" ]]; then
  info "DNS servers: Azure-provided (168.63.129.16) -> the $ZONE zone must be LINKED to this VNet"
else
  info "DNS servers: CUSTOM ($DNS_SERVERS) -> your own zone links are ignored; the record must be in the zone"
  info "those DNS servers use (usually a central zone / DNS forwarder in the hub). Ask the network team."
fi

# ---------------------------------------------------------------- 4. privatelink zones
hdr "4. $ZONE zones: A record for $STORAGE_ACCOUNT and VNet links"
SUBS=$DNS_ZONE_SUBSCRIPTIONS
[[ -z "$SUBS" ]] && SUBS=$(az account list --query "[?state=='Enabled'].id" -o tsv)
found_zone=0; found_record=0; linked=0
for sub in $SUBS; do
  for z in $(az network private-dns zone list --subscription "$sub" --query "[?name=='$ZONE'].id" -o tsv 2>/dev/null); do
    found_zone=1; zrg=$(cut -d/ -f5 <<<"$z")
    info "zone: $z"
    rec=$(az network private-dns record-set a show --subscription "$sub" -g "$zrg" -z "$ZONE" -n "$STORAGE_ACCOUNT" \
          --query "aRecords[].ipv4Address" -o tsv 2>/dev/null | tr '\n' ' ')
    if [[ -n "${rec// }" ]]; then ok "A record $STORAGE_ACCOUNT -> $rec"; found_record=1
      for ip in "${BLOB_PE_IPS[@]}"; do [[ " $rec " == *" $ip "* ]] || ko "A record does not match private endpoint IP $ip"; done
    else ko "no A record '$STORAGE_ACCOUNT' in this zone"; fi
    links=$(az network private-dns link vnet list --subscription "$sub" -g "$zrg" -z "$ZONE" --query "[].virtualNetwork.id" -o tsv 2>/dev/null)
    if grep -qix "$VNET_ID" <<<"$links"; then ok "zone is linked to the AKS VNet"; linked=1
    else info "zone is NOT linked to the AKS VNet (linked VNets: $(echo $links | wc -w))"; fi
  done
done
[[ $found_zone -eq 0 ]] && ko "no $ZONE zone found in the searched subscriptions"

# ---------------------------------------------------------------- verdict
hdr "verdict"
if [[ ${#PE_IDS[@]} -eq 0 ]]; then ko "create a private endpoint (sub-resource blob) for $STORAGE_ACCOUNT"
elif [[ $found_record -eq 0 ]]; then ko "no DNS A record: add a DNS zone group to the endpoint (or ask the platform team to register it in the central zone)"
elif [[ -z "${DNS_SERVERS// }" && $linked -eq 0 ]]; then ko "link the $ZONE zone (the one with the A record) to the AKS VNet $VNET_ID"
elif [[ -n "${DNS_SERVERS// }" ]]; then info "custom DNS ($DNS_SERVERS): check the A record exists in the zone used by those DNS servers / forwarders"
else ok "Azure side looks right: check from a pod that the name resolves to the private IP (CoreDNS cache, restart pods)"; fi
