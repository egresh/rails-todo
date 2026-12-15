#!/usr/bin/env fish
# Azure setup for rails-todo. Safe to re-run: each step skips what already exists.
# Run from the repo root:  fish infra/azure-setup.fish
# Teardown (app + DB):     az group delete --name rg-rails-todo --yes
# Prereqs: az login, gh auth login, image pushed to ghcr.io and public.

# Subscription limits found so far:
#  - only 1 Container Apps environment per subscription -> reuse the existing one
#  - Postgres Flexible Server is restricted in westus2/eastus2 -> use the env's region (westus)
set -l RG        rg-rails-todo
set -l ENV_NAME  aca-demo-3
set -l ENV_RG    rg-aca-demo
set -l APP       rails-todo
set -l PG_USER   todoadmin
set -l SUB_ID    (az account show --query id -o tsv)
set -l TENANT_ID (az account show --query tenantId -o tsv)
set -l PG        rails-todo-pg-(string sub -l 8 $SUB_ID)   # globally unique, stable across runs
set -l REPO      (gh repo view --json nameWithOwner --jq .nameWithOwner)
set -l IMAGE     ghcr.io/$REPO:latest

function die
    echo "✗ $argv" >&2
    exit 1
end

# Reuse the DB password from a previous run, otherwise generate one (tmp/ is gitignored)
if test -s tmp/azure-db-password
    set PG_PASS (cat tmp/azure-db-password)
else
    set PG_PASS (openssl rand -base64 32 | tr -d '/+=' | cut -c1-28)
    echo $PG_PASS > tmp/azure-db-password
end
set -l MASTER_KEY (cat config/master.key); or die "config/master.key missing"

echo "== 1. Providers, resource group, existing environment"
az extension add --name containerapp --upgrade --only-show-errors
for ns in Microsoft.App Microsoft.OperationalInsights Microsoft.DBforPostgreSQL
    az provider register --namespace $ns --wait; or die "provider $ns"
end
set -l ENV_ID (az containerapp env show \
    --name $ENV_NAME \
    --resource-group $ENV_RG \
    --query id -o tsv); or die "environment $ENV_NAME not found"
set -l LOC (az containerapp env show \
    --name $ENV_NAME \
    --resource-group $ENV_RG \
    --query location -o tsv)
echo "Using environment $ENV_NAME in $LOC"
if test (az group exists --name $RG) = false
    az group create \
        --name $RG \
        --location $LOC \
        --output none; or die "resource group"
end

echo "== 2. PostgreSQL Flexible Server $PG (~5 min on first run)"
if az postgres flexible-server show --name $PG --resource-group $RG --output none 2>/dev/null
    echo "exists, skipping"
else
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
        --output none; or die "postgres server"
end
# Rails' schema.rb runs `enable_extension "plpgsql"`; Azure rejects that unless allow-listed
az postgres flexible-server parameter set \
    --server-name $PG \
    --resource-group $RG \
    --name azure.extensions \
    --value plpgsql \
    --output none; or die "allow-list plpgsql"

echo "== 3. Container App $APP"
if az containerapp show --name $APP --resource-group $RG --output none 2>/dev/null
    echo "exists, skipping"
else
    az containerapp create \
        --name $APP \
        --resource-group $RG \
        --environment $ENV_ID \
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
        --output none; or die "container app"
end

echo "== 4. GitHub Actions -> Azure login (OIDC, no stored secrets)"
set -l CLIENT_ID (az ad app list --display-name gh-$APP --query '[0].appId' -o tsv)
if test -z "$CLIENT_ID"
    set CLIENT_ID (az ad app create --display-name gh-$APP --query appId -o tsv); or die "ad app"
end
az ad sp show --id $CLIENT_ID --output none 2>/dev/null
or az ad sp create --id $CLIENT_ID --output none
or die "service principal"
# GitHub's token subject; newer repos use immutable IDs (repo:owner@123/name@456), so ask GitHub
set -l SUBJECT (gh api repos/$REPO/actions/oidc/customization/sub --jq .sub_claim_prefix):ref:refs/heads/main
set -l FED_CRED "{\"name\":\"github-main\",\"issuer\":\"https://token.actions.githubusercontent.com\",\"subject\":\"$SUBJECT\",\"audiences\":[\"api://AzureADTokenExchange\"]}"
if test (az ad app federated-credential list --id $CLIENT_ID --query "length([?name=='github-main'])" -o tsv) = 0
    az ad app federated-credential create \
        --id $CLIENT_ID \
        --parameters $FED_CRED \
        --output none; or die "federated credential"
else
    az ad app federated-credential update \
        --id $CLIENT_ID \
        --federated-credential-id github-main \
        --parameters $FED_CRED \
        --output none; or die "federated credential"
end
az role assignment create \
    --assignee $CLIENT_ID \
    --role Contributor \
    --scope (az group show --name $RG --query id -o tsv) \
    --output none; or die "role assignment"

gh variable set AZURE_CLIENT_ID       --body $CLIENT_ID
gh variable set AZURE_TENANT_ID       --body $TENANT_ID
gh variable set AZURE_SUBSCRIPTION_ID --body $SUB_ID
gh variable set AZURE_RESOURCE_GROUP  --body $RG
gh variable set AZURE_CONTAINERAPP    --body $APP

echo "== Done"
echo "App URL: https://"(az containerapp show \
    --name $APP \
    --resource-group $RG \
    --query properties.configuration.ingress.fqdn -o tsv)
