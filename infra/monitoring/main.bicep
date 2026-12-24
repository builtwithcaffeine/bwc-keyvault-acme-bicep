targetScope = 'resourceGroup'

@description('Region shared by the renewal workspace and data collection rule.')
param location string = resourceGroup().location

@description('Name of the dedicated certificate renewal Log Analytics workspace.')
param workspaceName string

@description('Name of the cross-platform certificate renewal data collection rule.')
param dataCollectionRuleName string

@description('Deploy the shared certificate renewal workbook.')
param enableWorkbook bool = true

@description('Existing notification Action Group resource ID. Takes precedence over alertEmails.')
param existingActionGroupResourceId string = ''

@description('Recipients for a new Action Group. No rules are deployed without a notification destination.')
param alertEmails string[] = []

@description('Optional existing Action Group for Sev0 alerts.')
param criticalActionGroupResourceId string = ''

@description('Recipients for a separate Sev0 Action Group when no critical group ID is supplied.')
param criticalAlertEmails string[] = []

@description('AMA Computer names expected to report within 8 hours. Empty disables missing-run detection.')
param expectedComputers string[] = []

@description('Resource tags for the renewal workspace and data collection rule.')
param tags object = {}

var nameSuffix = startsWith(workspaceName, 'log-') ? substring(workspaceName, 4) : workspaceName
var enableAlerts = !empty(existingActionGroupResourceId) || !empty(alertEmails) || !empty(criticalActionGroupResourceId) || !empty(criticalAlertEmails)
var inventory = union(map(expectedComputers, computer => empty(trim(computer)) ? fail('Expected computer names cannot be blank.') : toLower(trim(computer))), [])

module renewalWorkspace 'br/public:avm/res/operational-insights/workspace:0.16.1' = {
  name: 'create-${workspaceName}'
  params: {
    name: workspaceName
    location: location
    dataRetention: 30
    skuName: 'PerGB2018'
    features: {
      disableLocalAuth: true
    }
    tags: tags
  }
}

var destinationName = 'renewalWorkspace'

module renewalRule 'br/public:avm/res/insights/data-collection-rule:0.11.0' = {
  name: 'create-${dataCollectionRuleName}'
  params: {
    name: dataCollectionRuleName
    location: location
    tags: tags
    dataCollectionRuleProperties: {
      kind: 'All'
      description: 'Certificate renewal summaries and expiry events from Windows Application and Linux Syslog.'
      dataSources: {
        windowsEventLogs: [
          {
            name: 'renewalEvents'
            streams: ['Microsoft-Event']
            xPathQueries: [
              'Application!*[System[Provider[@Name=\'KeyVaultCertRenewal\'] and ((EventID >= 1000 and EventID <= 1005) or (EventID >= 1100 and EventID <= 1109) or (EventID >= 1200 and EventID <= 1205))]]'
            ]
          }
        ]
        syslog: [
          {
            name: 'renewalSyslog'
            streams: ['Microsoft-Syslog']
            facilityNames: ['local6']
            logLevels: ['Info', 'Warning', 'Error']
          }
        ]
      }
      destinations: {
        logAnalytics: [
          {
            name: destinationName
            workspaceResourceId: renewalWorkspace.outputs.resourceId
          }
        ]
      }
      dataFlows: [
        {
          streams: ['Microsoft-Event']
          destinations: [destinationName]
        }
        {
          streams: ['Microsoft-Syslog']
          destinations: [destinationName]
          transformKql: 'source | where ProcessName == "KeyVaultCertRenewal"'
          outputStream: 'Microsoft-Syslog'
        }
      ]
    }
  }
}

module alerts './alerts.bicep' = if (enableAlerts) {
  name: 'alerts-${nameSuffix}'
  params: {
    location: location
    nameSuffix: nameSuffix
    workspaceResourceId: renewalWorkspace.outputs.resourceId
    existingActionGroupResourceId: existingActionGroupResourceId
    alertEmails: alertEmails
    criticalActionGroupResourceId: criticalActionGroupResourceId
    criticalAlertEmails: criticalAlertEmails
    expectedComputers: inventory
    tags: tags
  }
}

module workbook './workbook.bicep' = if (enableWorkbook) {
  name: 'workbook-${nameSuffix}'
  params: {
    location: location
    displayName: 'wb-${nameSuffix}'
    workspaceResourceId: renewalWorkspace.outputs.resourceId
    expectedComputers: inventory
    tags: tags
  }
}

@description('Resource ID of the dedicated renewal Log Analytics workspace.')
output workspaceResourceId string = renewalWorkspace.outputs.resourceId

@description('Resource ID of the rule to associate with monitored Windows and Linux VMs.')
output dataCollectionRuleResourceId string = renewalRule.outputs.resourceId

@description('Notification Action Group ID, or empty when alerts are not configured.')
output actionGroupResourceId string = alerts.?outputs.actionGroupResourceId ?? ''

output criticalDestinationId string = alerts.?outputs.criticalDestinationId ?? ''

@description('Shared workbook ID, or empty when disabled.')
output workbookResourceId string = workbook.?outputs.resourceId ?? ''
