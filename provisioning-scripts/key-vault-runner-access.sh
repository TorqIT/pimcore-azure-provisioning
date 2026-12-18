# shellcheck shell=bash
# Temporary Key Vault data-plane access for the machine running provisioning. Callers set KEY_VAULT_NAME and
# KEY_VAULT_RESOURCE_GROUP_NAME; everything granted here is removed when the calling shell exits.

. ./provisioning-scripts/runner-ip.sh

KEY_VAULT_SECRETS_OFFICER_ROLE_ID=b86a8fe4-44ce-4948-aee5-eccb2c155cd7

remove_key_vault_runner_access() {
  if [ -n "${KEY_VAULT_RUNNER_IP:-}" ]; then
    echo Removing network rule for this runner from the Key Vault firewall...
    az keyvault network-rule remove \
      --name "$KEY_VAULT_NAME" \
      --resource-group "$KEY_VAULT_RESOURCE_GROUP_NAME" \
      --ip-address "$KEY_VAULT_RUNNER_IP" \
      --output none || true
  fi
  if [ -n "${KEY_VAULT_TEMPORARY_ROLE_ASSIGNMENT_ID:-}" ]; then
    echo Removing the temporary Key Vault Secrets Officer role assignment...
    az role assignment delete --ids "$KEY_VAULT_TEMPORARY_ROLE_ASSIGNMENT_ID" --output none || true
  fi
  if [ -n "${SERVICES_VM_KEY_DIR:-}" ]; then
    rm -rf "$SERVICES_VM_KEY_DIR"
  fi
}

# Re-adding is harmless: az skips an address the firewall already allows. A full provisioning redeploys the
# Key Vault without IP rules, so callers add the rule again before each later write.
add_key_vault_runner_rule() {
  trap remove_key_vault_runner_access EXIT
  if [ -z "${KEY_VAULT_RUNNER_IP:-}" ]; then
    KEY_VAULT_RUNNER_IP=$(get_runner_ip) || return 1
  fi
  echo Adding temporary network rule to the Key Vault firewall...
  az keyvault network-rule add \
    --name "$KEY_VAULT_NAME" \
    --resource-group "$KEY_VAULT_RESOURCE_GROUP_NAME" \
    --ip-address "$KEY_VAULT_RUNNER_IP" \
    --output none
}

# Grants Key Vault Secrets Officer to the signed-in principal unless it already holds it on the vault
grant_temporary_key_vault_secrets_officer() {
  trap remove_key_vault_runner_access EXIT
  local vault_id principal_type object_id assignee_type existing
  vault_id=$(az keyvault show --name "$KEY_VAULT_NAME" --resource-group "$KEY_VAULT_RESOURCE_GROUP_NAME" --query id --output tsv)
  principal_type=$(az account show --query user.type --output tsv)
  if [ "$principal_type" = user ]; then
    assignee_type=User
    object_id=$(az ad signed-in-user show --query id --output tsv)
  else
    assignee_type=ServicePrincipal
    object_id=$(az ad sp show --id "$(az account show --query user.name --output tsv)" --query id --output tsv)
  fi
  existing=$(az role assignment list \
    --scope "$vault_id" \
    --role "$KEY_VAULT_SECRETS_OFFICER_ROLE_ID" \
    --query "length([?principalId=='$object_id'])" \
    --output tsv)
  if [ "$existing" != 0 ]; then
    return 0
  fi
  echo Assigning a temporary Key Vault Secrets Officer role to the current principal...
  KEY_VAULT_TEMPORARY_ROLE_ASSIGNMENT_ID=$(az role assignment create \
    --assignee-object-id "$object_id" \
    --assignee-principal-type "$assignee_type" \
    --role "$KEY_VAULT_SECRETS_OFFICER_ROLE_ID" \
    --scope "$vault_id" \
    --query id \
    --output tsv)
}

# Role assignments and firewall rules can take a few minutes to apply
wait_for_key_vault_access() {
  local attempt
  for attempt in $(seq 1 10); do
    if az keyvault secret list --vault-name "$KEY_VAULT_NAME" --maxresults 1 --output none 2>/dev/null; then
      return 0
    fi
    echo "Waiting for Key Vault access to apply (attempt $attempt of 10)..."
    sleep 30
  done
  echo "ERROR: still no access to Key Vault '$KEY_VAULT_NAME' after 5 minutes." >&2
  return 1
}
