. ./provisioning-scripts/runner-ip.sh

RESOURCE_GROUP=$(jq -r '.parameters.resourceGroupName.value' $1)
LOCATION=$(jq -r '.parameters.location.value' $1)
KEY_VAULT_NAME=$(jq -r '.parameters.keyVaultName.value' $1)
KEY_VAULT_RESOURCE_GROUP_NAME=$(jq -r --arg RESOURCE_GROUP "$RESOURCE_GROUP" '.parameters.keyVaultResourceGroupName.value // $RESOURCE_GROUP' $1)

set +e
az keyvault show \
  --resource-group $KEY_VAULT_RESOURCE_GROUP_NAME \
  --name $KEY_VAULT_NAME \
  --output none
returnCode=$?
set -e

# If the Key Vault does not yet exist deploy it initially
if [ $returnCode -ne 0 ]; then
  KEY_VAULT_ENABLE_PURGE_PROTECTION=$(jq -r '.parameters.keyVaultEnablePurgeProtection.value // empty' $1)
  echo "Deploying Key Vault..."
  az deployment group create \
    --resource-group $KEY_VAULT_RESOURCE_GROUP_NAME \
    --template-file ./bicep/key-vault/key-vault.bicep \
    --parameters \
      name=$KEY_VAULT_NAME \
      location=$LOCATION \
      enablePurgeProtection=$KEY_VAULT_ENABLE_PURGE_PROTECTION
fi

KEY_VAULT_GENERATE_RANDOM_SECRETS=$(jq -r '.parameters.keyVaultGenerateRandomSecrets.value' $1) 
if [ "${KEY_VAULT_GENERATE_RANDOM_SECRETS}" = true ]; then
  # Undo the temporary access below however provisioning ends. When provision.sh sources this script, this runs
  # when provision.sh exits. When the script runs on its own, the CI workflow still needs the role to set its own
  # secrets afterwards, so only the firewall rule is removed and the next provision.sh run removes the role.
  remove_key_vault_runner_access() {
    if [ -n "${KEY_VAULT_RUNNER_IP:-}" ]; then
      echo Removing network rule for this runner from the Key Vault firewall...
      az keyvault network-rule remove \
        --name $KEY_VAULT_NAME \
        --resource-group $KEY_VAULT_RESOURCE_GROUP_NAME \
        --ip-address "$KEY_VAULT_RUNNER_IP" \
        --output none || true
    fi
    if [ -n "${KEY_VAULT_SECRETS_OFFICER_ASSIGNMENT_ID:-}" ] && [ "${BASH_SOURCE[0]}" != "$0" ]; then
      echo Removing the Key Vault Secrets Officer role from the current user...
      az role assignment delete --ids "$KEY_VAULT_SECRETS_OFFICER_ASSIGNMENT_ID" --output none || true
    fi
    if [ -n "${SERVICES_VM_KEY_DIR:-}" ]; then
      rm -rf "$SERVICES_VM_KEY_DIR"
    fi
  }
  trap remove_key_vault_runner_access EXIT

  echo "Assigning Key Vault Secrets Officer role to current user..."
  PRINCIPAL_TYPE=$(az account show --query "user.type" -o tsv)
  KEY_VAULT_SECRETS_OFFICER_ASSIGNMENT_ID=$(az deployment group create \
    --resource-group $KEY_VAULT_RESOURCE_GROUP_NAME \
    --template-file ./bicep/key-vault/key-vault-roles.bicep \
    --parameters \
      keyVaultName=$KEY_VAULT_NAME \
      principalType=$PRINCIPAL_TYPE \
    --query properties.outputs.roleAssignmentId.value \
    --output tsv)

  KEY_VAULT_RUNNER_IP=$(get_runner_ip)
  echo Adding temporary network rule to the Key Vault firewall...
  az keyvault network-rule add \
    --name $KEY_VAULT_NAME \
    --resource-group $KEY_VAULT_RESOURCE_GROUP_NAME \
    --ip-address "$KEY_VAULT_RUNNER_IP" \
    --output none

  SECRETS=("databasePassword" "pimcore-admin-password" "kernel-secret" "mercure-jwt" "n8n-db-password" "agent-server-admin-token")
  for secret in "${SECRETS[@]}"; do
    set +e
    echo Checking for existence of secret $secret in Key Vault...
    az keyvault secret show \
      --vault-name $KEY_VAULT_NAME \
      --name $secret \
      --output none
    returnCode=$?
    set -e
    if [ $returnCode -ne 0 ]; then
      echo Setting random value for secret $secret...
      az keyvault secret set \
        --vault-name $KEY_VAULT_NAME \
        --name $secret \
        --file <(openssl rand -hex 16 | tr -d '\n') \
        --output none
    else
      echo Secret $secret already exists in Key Vault!
    fi
  done

  # The services VM's admin SSH keypair - generated once and stored in Key Vault (rather than as a
  # GitHub secret) since the public half must already be there before main.bicep deploys the VM
  # (services-virtual-machine.bicep reads it via keyVault.getSecret()), and generating it here keeps
  # both halves alongside the rest of the bundle's Key Vault secrets.
  PROVISION_SERVICES_VM=$(jq -r '.parameters.provisionServicesVM.value // false' $1)
  if [ "${PROVISION_SERVICES_VM}" = true ]; then
    SERVICES_VM_PUBLIC_KEY_SECRET_NAME=$(jq -r '.parameters.servicesVmPublicKeyKeyVaultSecretName.value // "services-vm-public-key"' $1)
    SERVICES_VM_PRIVATE_KEY_SECRET_NAME="services-vm-private-key"
    set +e
    echo Checking for existence of secret $SERVICES_VM_PUBLIC_KEY_SECRET_NAME in Key Vault...
    az keyvault secret show \
      --vault-name $KEY_VAULT_NAME \
      --name $SERVICES_VM_PUBLIC_KEY_SECRET_NAME \
      --output none
    returnCode=$?
    set -e
    if [ $returnCode -ne 0 ]; then
      echo Generating services VM SSH keypair...
      SERVICES_VM_KEY_DIR=$(mktemp -d)
      ssh-keygen -t ed25519 -N "" -C "" -f "$SERVICES_VM_KEY_DIR/services-vm-key" -q
      echo Setting secret $SERVICES_VM_PUBLIC_KEY_SECRET_NAME...
      az keyvault secret set \
        --vault-name $KEY_VAULT_NAME \
        --name $SERVICES_VM_PUBLIC_KEY_SECRET_NAME \
        --file <(printf '%s' "$(cat "$SERVICES_VM_KEY_DIR/services-vm-key.pub")") \
        --output none
      echo Setting secret $SERVICES_VM_PRIVATE_KEY_SECRET_NAME...
      az keyvault secret set \
        --vault-name $KEY_VAULT_NAME \
        --name $SERVICES_VM_PRIVATE_KEY_SECRET_NAME \
        --file <(printf '%s' "$(cat "$SERVICES_VM_KEY_DIR/services-vm-key")") \
        --output none
      rm -rf "$SERVICES_VM_KEY_DIR"
    else
      echo Secret $SERVICES_VM_PUBLIC_KEY_SECRET_NAME already exists in Key Vault!
    fi
  fi

  # TODO interactively prompt for other secrets
fi