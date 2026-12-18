#!/bin/bash

set -e

. ./provisioning-scripts/key-vault-runner-access.sh

RESOURCE_GROUP=$(jq -r '.parameters.resourceGroupName.value' $1)
LOCATION=$(jq -r '.parameters.location.value' $1)

if [ $(az group exists --name $RESOURCE_GROUP) = false ]; then
  echo "Deploying Resource Group..."
  az deployment sub create \
    --location $LOCATION \
    --name $RESOURCE_GROUP-$(date +%s) \
    --template-file ./bicep/resource-group/resource-group.bicep \
    --parameters \
      name=$RESOURCE_GROUP \
      location=$LOCATION
fi

# Provisioning the Key Vault as a first step allows us to deploy some necessary secrets to it before 
# provisioning the other resources
# TODO this may be possible with deployment scripts?
. ./provisioning-scripts/provision-key-vault.sh $1

# Because we need to run some non-Bicep scripts after deploying the Container Registry (but before
# deploying the other resources), we create the Container Registry separately here before running the
# main Bicep file.
# TODO this may be possible with deployment scripts?
. ./provisioning-scripts/provision-container-registry.sh $1
. ./provisioning-scripts/push-container-registry-images.sh $1
. ./provisioning-scripts/purge-container-registry-task.sh $1

echo "Provisioning the Azure environment..."
az deployment group create \
  --resource-group $RESOURCE_GROUP \
  --template-file ./bicep/main.bicep \
  --parameters @$1 \
  --parameters fullProvision=true

PROVISION_SERVICE_PRINCIPAL=$(jq -r '.parameters.provisionServicePrincipal.value' $1) #alternative operator (//) does not work here because "false" makes it always execute
if [ "${PROVISION_SERVICE_PRINCIPAL}" = "null" ] || [ "${PROVISION_SERVICE_PRINCIPAL}" = true ]
then
  SERVICE_PRINCIPAL_NAME=$(jq -r '.parameters.servicePrincipalName.value' $1)
  SERVICE_PRINCIPAL_ID=$(az ad sp list --display-name $SERVICE_PRINCIPAL_NAME --query "[].{spID:id}" --output tsv)
  if [ -z $SERVICE_PRINCIPAL_ID ]
  then
    echo "Creating service principal $SERVICE_PRINCIPAL_NAME..."
    # Store the secret in Key Vault rather than printing it to stdout/CI logs; fail if there is
    # nowhere safe to put it, so the secret is never left in the logs or an orphaned SP behind.
    if [ -z "$KEY_VAULT_NAME" ]; then
      echo "ERROR: KEY_VAULT_NAME is not set; refusing to create a service principal with nowhere to store its secret." >&2
      exit 1
    fi
    # main.bicep redeploys the Key Vault without IP rules, so open it to this runner again, and wait until the
    # runner can reach it before creating a service principal whose only copy of the secret goes there
    grant_temporary_key_vault_secrets_officer
    add_key_vault_runner_rule
    wait_for_key_vault_access
    SP_JSON=$(az ad sp create-for-rbac --display-name $SERVICE_PRINCIPAL_NAME --output json)
    SP_APP_ID=$(echo "$SP_JSON" | jq -r '.appId')
    SP_PASSWORD=$(echo "$SP_JSON" | jq -r '.password')
    SP_PASSWORD_STORED=false
    for attempt in 1 2 3; do
      if az keyvault secret set --vault-name "$KEY_VAULT_NAME" --name "deploy-sp-password" --file <(printf '%s' "$SP_PASSWORD") --output none; then
        SP_PASSWORD_STORED=true
        break
      fi
      if [ $attempt -lt 3 ]; then
        sleep 30
      fi
    done
    if [ "$SP_PASSWORD_STORED" != true ]; then
      unset SP_JSON SP_PASSWORD
      echo "ERROR: failed to store the service principal secret in Key Vault '$KEY_VAULT_NAME'." >&2
      exit 1
    fi
    unset SP_JSON SP_PASSWORD
    echo "Service principal created (appId: $SP_APP_ID). Client secret stored in Key Vault '$KEY_VAULT_NAME' as 'deploy-sp-password'."
    SERVICE_PRINCIPAL_ID=$(az ad sp list --display-name $SERVICE_PRINCIPAL_NAME --query "[].{spID:id}" --output tsv)
  fi

  DATABASE_LONG_TERM_BACKUPS=$(jq -r '.parameters.databaseLongTermBackups.value // empty' $1)
  DATABASE_BACKUPS_STORAGE_ACCOUNT_NAME=$(jq -r '.parameters.databaseBackupsStorageAccountName.value // empty' $1)
  echo "Assigning roles for service principal..."
  az deployment group create \
    --resource-group $RESOURCE_GROUP \
    --template-file ./bicep/service-principal/service-principal-roles.bicep \
    --parameters \
      servicePrincipalId=$SERVICE_PRINCIPAL_ID \
      containerRegistryName=$CONTAINER_REGISTRY_NAME \
      databaseLongTermBackups=$DATABASE_LONG_TERM_BACKUPS \
      databaseBackupsStorageAccountName=$DATABASE_BACKUPS_STORAGE_ACCOUNT_NAME \
      keyVaultName=$KEY_VAULT_NAME \
      keyVaultResourceGroupName=$KEY_VAULT_RESOURCE_GROUP_NAME
fi

echo "Done!"