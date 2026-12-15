#!/usr/bin/env fish
# One-time Azure setup for rails-todo. Run from the repo root:  fish infra/azure-setup.fish
# Teardown everything:  az group delete --name rg-rails-todo --yes
# Prereqs: az login, gh auth login, image already pushed to ghcr.io and public.

set -l RG       rg-rails-todo
set -l LOC      westus2
set -l ENV      rails-todo-env
set -l APP      rails-todo
set -l PG       rails-todo-pg-(random 1000 9999)   # must be globally unique
set -l PG_USER  todoadmin
set -l REPO     (gh repo view --json nameWithOwner --jq .nameWithOwner)
set -l IMAGE    ghcr.io/$REPO:latest

# Generated DB password; saved under tmp/ (gitignored) so you can find it later
set -l PG_PASS (openssl rand -base64 32 | tr -d '/+=' | cut -c1-28)
echo $PG_PASS > tmp/azure-db-password
set -l MASTER_KEY (cat config/master.key)

echo "== 1. Providers + resource group"
az extension add --name containerapp --upgrade --only-show-errors
az provider register --namespace Microsoft.App --wait
az provider register --namespace Microsoft.OperationalInsights --wait
az provider register --namespace Microsoft.DBforPostgreSQL --wait
az group create \
  --name $RG \
  --location $LOC \
  --output none

echo "== 2. PostgreSQL Flexible Server (~5 min)"
# 0.0.0.0 = allow connections from Azure services (incl. Container Apps)
az postgres flexible-server create \
  --name $PG \
  --resource-group $RG \
  --location $LOC \
  --tier Burstable \
  --sku-name Standard_B1ms \
  --storage-size 32 \
  --version 17 \
  --admin-user $PG_USER \
  --admin-password $PG_PASS \
  --public-access 0.0.0.0 \
  --yes \
  --output none

echo "== 3. Container Apps environment"
az containerapp env create \
  --name $ENV \
  --resource-group $RG \
  --location $LOC \
  --output none

echo "== 4. Container App"
az containerapp create \
  --name $APP \
  --resource-group $RG \
  --environment $ENV \
  --image $IMAGE \
  --target-port 8080 \
  --ingress external \
  --min-replicas 0 \
  --max-replicas 2 \
  --cpu 0.5 \
  --memory 1Gi \
  --secrets rails-master-key=$MASTER_KEY db-password=$PG_PASS \
  --env-vars \
    RAILS_MASTER_KEY=secretref:rails-master-key \
    DB_HOST=$PG.postgres.database.azure.com \
    DB_USERNAME=$PG_USER \
    DB_PASSWORD=secretref:db-password \
    SOLID_QUEUE_IN_PUMA=true \
  --output none

echo "== 5. GitHub Actions -> Azure login (OIDC, no stored secrets)"
set -l SUB_ID    (az account show --query id -o tsv)
set -l TENANT_ID (az account show --query tenantId -o tsv)
set -l CLIENT_ID (az ad app create --display-name gh-$APP --query appId -o tsv)
az ad sp create --id $CLIENT_ID --output none
az ad app federated-credential create \
  --id $CLIENT_ID \
  --parameters "{\"name\":\"github-main\",\"issuer\":\"https://token.actions.githubusercontent.com\",\"subject\":\"repo:$REPO:ref:refs/heads/main\",\"audiences\":[\"api://AzureADTokenExchange\"]}" \
  --output none
az role assignment create \
  --assignee $CLIENT_ID \
  --role Contributor \
  --scope (az group show --name $RG --query id -o tsv) \
  --output none

gh variable set AZURE_CLIENT_ID       --body $CLIENT_ID
gh variable set AZURE_TENANT_ID       --body $TENANT_ID
gh variable set AZURE_SUBSCRIPTION_ID --body $SUB_ID
gh variable set AZURE_RESOURCE_GROUP  --body $RG
gh variable set AZURE_CONTAINERAPP    --body $APP

echo "== Done"
echo "App URL: https://"(az containerapp show --name $APP --resource-group $RG --query properties.configuration.ingress.fqdn -o tsv)
