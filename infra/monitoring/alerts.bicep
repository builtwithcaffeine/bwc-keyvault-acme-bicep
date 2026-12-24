targetScope = 'resourceGroup'

param location string
param nameSuffix string
param workspaceResourceId string
param existingActionGroupResourceId string
param alertEmails string[]
param criticalActionGroupResourceId string = ''
param criticalAlertEmails string[] = []
param expectedComputers string[]
param tags object

var standard = !empty(existingActionGroupResourceId) || !empty(alertEmails)
module notificationGroup 'br/public:avm/res/insights/action-group:0.5.0' = if (empty(existingActionGroupResourceId) && !empty(alertEmails)) {
  name: 'create-ag-${nameSuffix}'
  params: {
    name: 'ag-${nameSuffix}'
    groupShortName: 'kvrenewal'
    location: 'global'
    emailReceivers: [for address in union(map(alertEmails, email => toLower(trim(email))), []): {
      name: 'email-${uniqueString(address)}'
      emailAddress: address
      useCommonAlertSchema: true
    }]
    tags: tags
  }
}

module criticalGroup 'br/public:avm/res/insights/action-group:0.5.0' = if (empty(criticalActionGroupResourceId) && !empty(criticalAlertEmails)) {
  name: 'create-ag-p1-${nameSuffix}'
  params: {
    name: 'ag-${nameSuffix}-critical'
    groupShortName: 'kvrenewal-p1'
    location: 'global'
    emailReceivers: [for address in union(map(criticalAlertEmails, email => toLower(trim(email))), []): {
      name: 'email-${uniqueString(address)}'
      emailAddress: address
      useCommonAlertSchema: true
    }]
    tags: tags
  }
}

var destinationId = empty(existingActionGroupResourceId) && !empty(alertEmails) ? notificationGroup!.outputs.resourceId : existingActionGroupResourceId
var criticalId = !empty(criticalActionGroupResourceId) ? criticalActionGroupResourceId : !empty(criticalAlertEmails) ? criticalGroup!.outputs.resourceId : destinationId
var renewal = trim(loadTextContent('renewal.kql'))
var expiry = trim(loadTextContent('expiry.kql'))
var missing = replace(trim(loadTextContent('missing.kql')), '__INVENTORY__', base64(string(expectedComputers)))
var authFailure = 'Category == "AuthenticationFailed" or (OS == "Linux" and Stage == "Authenticating to Azure")'
var rules = [
  {
    name: 'cli-unavailable'
    description: 'P1: Azure CLI is unusable, recovery failed or an upgrade has no terminal event after one hour.'
    severity: 0
    query: '''
let Unfinished = Renewal
| where Code == 1102 and TimeGenerated < ago(1h)
| join kind=leftanti (Renewal | where Code in (1103, 1105, 1106) | project Computer, RunId) on Computer, RunId
| extend TimeGenerated = now();
union Unfinished, (Renewal
| where TimeGenerated >= ago(15m)
| where Code == 1106 or (Code == 1002 and tostring(Payload.ErrorCategory) == "AzureCliUnavailable"))
'''
    frequency: 'PT5M'
  }
  {
    name: 'cli-integrity'
    description: 'Azure CLI package verification failed. Inspect the package source and signing trust.'
    severity: 1
    query: 'Renewal | where Code == 1109'
    frequency: 'PT5M'
  }
  {
    name: 'cli-maintenance'
    description: 'Azure CLI maintenance recovered or was deferred. Check maintenance logs and version quarantine.'
    severity: 2
    query: 'Renewal | where Code in (1105, 1108)'
    frequency: 'PT5M'
  }
  {
    name: 'cli-preflight'
    description: 'Azure CLI maintenance preflight failed. Check identity, Key Vault access and connectivity.'
    severity: 1
    query: 'Renewal | where Code between (1201 .. 1205)'
    frequency: 'PT5M'
  }
  {
    name: 'rollback'
    description: 'Incomplete renewal rollback. Inspect web server configuration, certificates and backups before retrying.'
    severity: 0
    query: 'Runs | where Code == 1005'
    frequency: 'PT5M'
  }
  {
    name: 'tls'
    description: 'Live certificate verification failed. Check the served thumbprint and rollback result.'
    severity: 1
    query: 'Runs | where Code == 1002 and Category == "TlsVerificationFailed"'
    frequency: 'PT5M'
  }
  {
    name: 'authentication'
    description: 'Managed identity authentication failed. Check the identity assigned to the VM.'
    severity: 1
    query: 'Runs | where Code == 1002 and (${authFailure})'
    frequency: 'PT5M'
  }
  {
    name: 'failure'
    description: 'Renewal failed. Inspect the failed stage and local diagnostics for this run.'
    severity: 1
    query: 'Runs | where Code == 1002 and Category !in ("TlsVerificationFailed", "AzureCliUnavailable") and not(${authFailure})'
    frequency: 'PT5M'
  }
  {
    name: 'warnings'
    description: 'Renewal completed with warnings, skipped hosts or pending activation.'
    severity: 3
    query: 'Runs | where Code == 1001'
    frequency: 'PT1H'
  }
  {
    name: 'expiry-expired'
    description: 'P1: The selected vault certificate has expired. Verify the live endpoint immediately.'
    severity: 0
    query: '${expiry}\nExpiry | where ExpiresUtc <= now()'
    frequency: 'PT5M'
  }
  {
    name: 'expiry-critical'
    description: 'The selected vault certificate expires within seven days.'
    severity: 1
    query: '${expiry}\nExpiry | where ExpiresUtc > now() and ExpiresUtc <= now() + 7d'
    frequency: 'PT1H'
  }
  {
    name: 'expiry-warning'
    description: 'The selected vault certificate expires in more than seven and at most fourteen days.'
    severity: 2
    query: '${expiry}\nExpiry | where ExpiresUtc > now() + 7d and ExpiresUtc <= now() + 14d'
    frequency: 'PT1H'
  }
  {
    name: 'missing'
    description: 'No non-preview renewal summary in 8 hours. Check the schedule, agent and DCR association.'
    severity: 2
    query: '${missing}\nMissing | extend TimeGenerated = now()'
    frequency: 'PT1H'
  }
]

module scheduledRules 'br/public:avm/res/insights/scheduled-query-rule:0.6.0' = [for rule in rules: if ((standard || rule.severity == 0) && (rule.name != 'missing' || !empty(expectedComputers))) {
  name: 'create-${rule.name}-${nameSuffix}'
  params: {
    name: 'alert-${nameSuffix}-${rule.name}'
    alertDescription: rule.description
    location: location
    scopes: [workspaceResourceId]
    severity: rule.severity
    evaluationFrequency: rule.frequency
    windowSize: rule.frequency == 'PT5M' ? 'PT15M' : 'PT1H'
    queryTimeRange: startsWith(rule.name, 'expiry-') || rule.name == 'missing' ? 'P2D' : rule.name == 'warnings' || rule.name == 'cli-unavailable' ? 'PT2H' : 'PT15M'
    autoMitigate: true
    actions: {
      actionGroupResourceIds: [rule.severity == 0 ? criticalId : destinationId]
    }
    criterias: {
      allOf: [
        {
          query: '${renewal}\n${rule.query}'
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          dimensions: [for dimension in (startsWith(rule.name, 'expiry-') ? ['Computer', 'Hostname'] : ['Computer']): {
            name: dimension
            operator: 'Include'
            values: ['*']
          }]
        }
      ]
    }
    tags: tags
  }
}]

output actionGroupResourceId string = destinationId
output criticalDestinationId string = criticalId
