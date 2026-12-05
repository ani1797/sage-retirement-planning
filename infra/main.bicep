// sage (run): the app's own resources, deployed as a deployment stack into rg-sage-run.
// Two Container Apps (web + api) on the shared environment, one user-assigned identity, one storage account.
// Everything shared (registry, Container Apps environment, Foundry hub) comes from the platform as parameters.
targetScope = 'resourceGroup'

@description('App name, used in resource names.')
param appName string = 'sage'

@allowed(['run', 'demo', 'proof'])
param appClass string = 'run'

param location string = resourceGroup().location

@description('Owner (tag).')
param owner string

@description('run: next review date. demo/proof: expiry date. YYYY-MM-DD.')
param lifecycleDate string

@description('Frontend image, for example myacr.azurecr.io/sage-web:abc1234. Built by scripts/deploy.sh.')
param webImage string

@description('Backend image, for example myacr.azurecr.io/sage-api:abc1234. Built by scripts/deploy.sh.')
param apiImage string

@description('Shared container registry name (platform).')
param acrName string

@description('Resource group of the shared registry (platform).')
param acrResourceGroup string

@description('Resource ID of the shared Container Apps environment (platform).')
param containerAppEnvironmentId string

@description('Default domain of the shared Container Apps environment; app FQDNs are <app name>.<this>.')
param environmentDefaultDomain string

@description('Foundry hub account name (platform).')
param foundryAccountName string = 'aif-hub-eastus2-35a54'

@description('Resource group of the Foundry hub (platform).')
param foundryResourceGroup string = 'rg-hub-eastus2'

@description('Foundry project created by the platform for this app.')
param foundryProjectName string = 'sage'

@description('Model deployment on the hub used by the agent.')
param modelDeploymentName string = 'gpt-5.4-mini'

@description('Monthly budget in USD for this resource group.')
param budgetAmount int = 40

param budgetContactEmail string

@description('First day of the month the budget starts.')
param budgetStartDate string = utcNow('yyyy-MM-01')

var lifecycleTagName = appClass == 'run' ? 'reviewOn' : 'expiresOn'
// SecurityControl=Ignore exempts the resources from the tenant's automatic security remediation, which would
// otherwise flip the storage account to publicNetworkAccess=Disabled (the app reaches it over the internet with Entra).
var tags = {
  app: appName
  class: appClass
  owner: owner
  managedBy: 'bicep'
  '${lifecycleTagName}': lifecycleDate
  SecurityControl: 'Ignore'
}

var webName = 'ca-${appName}-web'
var apiName = 'ca-${appName}-api'
var webFqdn = '${webName}.${environmentDefaultDomain}'
var apiFqdn = '${apiName}.${environmentDefaultDomain}'
var storageName = take('st${appName}${uniqueString(resourceGroup().id)}', 24)
var projectEndpoint = 'https://${foundryAccountName}.services.ai.azure.com/api/projects/${foundryProjectName}'

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${appName}-${appClass}'
  location: location
  tags: tags
}

module acrPull 'modules/acr-pull.bicep' = {
  name: 'acr-pull-${appName}-${appClass}'
  scope: resourceGroup(acrResourceGroup)
  params: {
    acrName: acrName
    principalId: identity.properties.principalId
  }
}

module foundryAccess 'modules/foundry-access.bicep' = {
  name: 'foundry-access-${appName}-${appClass}'
  scope: resourceGroup(foundryResourceGroup)
  params: {
    foundryAccountName: foundryAccountName
    foundryProjectName: foundryProjectName
    principalId: identity.properties.principalId
  }
}

// ── Storage: conversations, saved scenarios, shares, advisor/admin data. Entra only. ──
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  tags: tags
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    publicNetworkAccess: 'Enabled'
    defaultToOAuthAuthentication: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
  properties: {
    deleteRetentionPolicy: { enabled: true, days: 7 }
  }
}

resource userDataContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: 'sage-user-data'
}

var storageBlobDataContributorRoleId = 'ba92f5b4-2d11-453d-a403-e96b0029c9fe'

resource storageRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: storage
  name: guid(storage.id, identity.id, storageBlobDataContributorRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', storageBlobDataContributorRoleId)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// ── Backend (FastAPI) ──
resource api 'Microsoft.App/containerApps@2024-03-01' = {
  name: apiName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppEnvironmentId
    configuration: {
      ingress: {
        external: true
        targetPort: 8172
        transport: 'auto'
      }
      registries: [
        {
          server: '${acrName}.azurecr.io'
          identity: identity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api'
          image: apiImage
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            { name: 'APP_NAME', value: appName }
            { name: 'ENVIRONMENT', value: 'production' }
            { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
            { name: 'PROJECT_ENDPOINT', value: projectEndpoint }
            { name: 'MODEL_DEPLOYMENT_NAME', value: modelDeploymentName }
            { name: 'STORAGE_BACKEND', value: 'azure' }
            { name: 'AZURE_STORAGE_ACCOUNT_URL', value: storage.properties.primaryEndpoints.blob }
            { name: 'CORS_ORIGINS', value: 'https://${webFqdn}' }
            // Optional integrations stay off: SAGE_KB_MCP_URL and FABRIC_* are deliberately unset.
            { name: 'WORKIQ_MODE', value: 'mock' }
          ]
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 2
      }
    }
  }
  dependsOn: [acrPull, foundryAccess, storageRole, userDataContainer]
}

// ── Frontend (Next.js). The backend URL is baked into the image at build time (see scripts/deploy.sh). ──
resource web 'Microsoft.App/containerApps@2024-03-01' = {
  name: webName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: containerAppEnvironmentId
    configuration: {
      ingress: {
        external: true
        targetPort: 3847
        transport: 'auto'
      }
      registries: [
        {
          server: '${acrName}.azurecr.io'
          identity: identity.id
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'web'
          image: webImage
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
        }
      ]
      scale: {
        minReplicas: 0
        maxReplicas: 2
      }
    }
  }
  dependsOn: [acrPull]
}

resource budget 'Microsoft.Consumption/budgets@2023-05-01' = {
  name: 'budget-${appName}-${appClass}'
  properties: {
    category: 'Cost'
    amount: budgetAmount
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: budgetStartDate
    }
    notifications: {
      actual80: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 80
        thresholdType: 'Actual'
        contactEmails: [budgetContactEmail]
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThan'
        threshold: 100
        thresholdType: 'Forecasted'
        contactEmails: [budgetContactEmail]
      }
    }
  }
}

output webUrl string = 'https://${web.properties.configuration.ingress.fqdn}'
output apiUrl string = 'https://${api.properties.configuration.ingress.fqdn}'
output expectedApiUrl string = 'https://${apiFqdn}'
output storageAccountName string = storage.name
output identityPrincipalId string = identity.properties.principalId
