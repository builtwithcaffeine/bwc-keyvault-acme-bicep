targetScope = 'resourceGroup'

param location string
param displayName string
param workspaceResourceId string
param expectedComputers string[]
param tags object

var renewal = trim(loadTextContent('renewal.kql'))
var expiry = trim(loadTextContent('expiry.kql'))
var missing = replace(trim(loadTextContent('missing.kql')), '__INVENTORY__', base64(string(expectedComputers)))
var filteredRuns = '''
let SelectedRuns = Runs
| where "{Platform}" == "*" or OS == "{Platform}"
| where "{Server}" == "*" or base64_encode_tostring(Computer) == "{Server}";
'''

var statusGrid = {
  visualization: 'table'
  gridSettings: {
    formatters: [
      {
        columnMatch: 'Status'
        formatter: 18
        formatOptions: {
          thresholdsOptions: 'icons'
          thresholdsGrid: [
            { operator: '==', thresholdValue: 'Successful', representation: 'success', text: 'Successful' }
            { operator: '==', thresholdValue: 'Warning', representation: 'warning', text: 'Warning' }
            { operator: 'Default', representation: 'failed', text: '{0}' }
          ]
        }
      }
    ]
  }
}

type panelConfig = {
  title: string
  query: string
  settings: object
  fixedWindow: bool?
  maintenance: bool?
  inventoryOnly: bool?
  definitions: string?
}

var panels panelConfig[] = [
  {
    title: 'Automation overview | all runs in selection'
    query: '''
SelectedRuns
| summarize Clean=countif(Code == 1000), Warn=countif(Code == 1001), Errors=countif(Code in (1002, 1005)) by Computer
| summarize Reporting=count(), Successful=sum(Clean), WithWarnings=sum(Warn), Failed=sum(Errors)
| where Reporting > 0
| extend SuccessRate=round(100.0 * Successful / (Successful + WithWarnings + Failed), 1)
| extend Counts=pack_array(Reporting, Successful, WithWarnings, Failed, SuccessRate),
         Labels=dynamic(["Reporting servers","Successful runs","With warnings","Failed runs","Success (%)"])
| mv-expand Counts, Labels to typeof(string)
| project Metric=Labels, Value=todouble(Counts)
'''
    settings: {
      visualization: 'tiles'
      noDataMessage: 'No renewal summaries. Check the time range, agent, DCR and local schedule.'
      tileSettings: {
        titleContent: { columnMatch: 'Metric', formatter: 1 }
        leftContent: { columnMatch: 'Value', formatter: 12 }
        showBorder: true
        size: 'auto'
      }
    }
  }
  {
    title: 'Run history by outcome | hourly'
    query: '''
SelectedRuns
| summarize Successful=countif(Code == 1000), Warnings=countif(Code == 1001), Failed=countif(Code == 1002), IncompleteRollback=countif(Code == 1005) by bin(TimeGenerated, 1h)
| order by TimeGenerated asc
'''
    settings: { visualization: 'timechart' }
  }
  {
    title: 'Automation metrics by platform | selected runs'
    query: '''
SelectedRuns
| where isnotnull(Payload.DurationMs)
| summarize RunsReported=count(), AvgDurationSeconds=round(avg(todouble(Payload.DurationMs)) / 1000, 1),
            HostUpdates=sum(tolong(Payload.Updated)), TlsChecksPassed=sum(tolong(Payload.TlsVerified)),
            TlsFailures=countif(Category == "TlsVerificationFailed"), CompletedRollbacks=countif(Rollback == "Completed"),
            IncompleteRollbacks=countif(Code == 1005) by OS
'''
    settings: {
      visualization: 'table'
      noDataMessage: 'No runs with duration metrics. Check the selection and renewal script version.'
    }
  }
  {
    title: 'Latest run per reporting server'
    query: '''
SelectedRuns
| summarize arg_max(TimeGenerated, *) by Computer
| order by Code desc, TimeGenerated asc
| extend Status=case(Code == 1000, "Successful", Code == 1001, "Warning", Code == 1005, "Incomplete rollback", "Failed")
| project Status, Computer, OS, LastRun=TimeGenerated, DurationSeconds=round(todouble(Payload.DurationMs) / 1000, 1), Outcome, Stage, Warnings, Skipped,
          Updated=toint(Payload.Updated), NeedsUpdate=toint(Payload.NeedsUpdate),
          TlsChecksPassed=toint(Payload.TlsVerified), AzureCliVersion=tostring(Payload.AzureCliVersion), Rollback, RunId
'''
    settings: statusGrid
  }
  {
    title: 'Azure CLI maintenance | fleet-wide | latest result in 14 days'
    maintenance: true
    query: '''
Renewal
| where Code in (1100, 1103, 1105, 1106, 1108, 1109) or Code between (1201 .. 1205)
| summarize arg_max(TimeGenerated, *) by Computer, OS
| extend Status=case(Code in (1100, 1103), "Successful", Code in (1105, 1108), "Warning", "Failed")
| project Status, Computer, OS, TimeGenerated, Outcome=tostring(Payload.Outcome), Code,
          Installed=tostring(Payload.InstalledVersion), Target=tostring(Payload.TargetVersion),
          Previous=tostring(Payload.PreviousVersion), Authentication=tobool(Payload.AuthenticationVerified),
          VaultAccess=tobool(Payload.KeyVaultAccessVerified), Rollback=tostring(Payload.Rollback), RunId
| order by TimeGenerated desc
'''
    settings: union(statusGrid, {
      noDataMessage: 'No maintenance results in 14 days. Check whether the separate weekly task is enabled.'
    })
  }
  {
    title: 'Missing runs | all expected computers | last 8 hours'
    inventoryOnly: true
    fixedWindow: true
    query: '${missing}\nMissing | extend Status="Missing" | order by Computer asc'
    settings: union(statusGrid, {
      noDataMessage: 'All expected computers reported within 8 hours.'
    })
  }
  {
    title: 'Failure diagnostics'
    query: '''
SelectedRuns
| where Code in (1002, 1005)
| order by TimeGenerated desc
| project Status=iff(Code == 1005, "Incomplete rollback", "Failed"), TimeGenerated, Computer, OS, Stage, ExitCode, Category, Message=tostring(Payload.ErrorMessage), Rollback, RunId
'''
    settings: union(statusGrid, {
      noDataMessage: 'No failures reported in this selection.'
    })
  }
  {
    title: 'Expiry exceptions | fleet-wide | expires within 14 days or expired'
    fixedWindow: true
    definitions: '${expiry}\n'
    query: '''
Expiry
| where ExpiresUtc <= now() + 14d
| extend Status=case(ExpiresUtc <= now(), "Expired", ExpiresUtc <= now() + 7d, "Critical", "Warning")
| order by ExpiresUtc asc
| project Status, Hostname, Computer, OS, ExpiresUtc, LastObserved=TimeGenerated, RunId
'''
    settings: union(statusGrid, {
      noDataMessage: 'No recent expiry events. Check reporting coverage before assuming certificates are healthy.'
    })
  }
]

var inventoryNote = empty(expectedComputers)
  ? 'No expected servers configured. Missing-run detection is off.'
  : 'Missing-run checks cover ${length(expectedComputers)} configured computer names.'
var header = {
  type: 1
  name: 'Scope and interpretation'
  content: {
    json: '## Renewal automation | Windows and Linux\n**Success %** counts runs without warnings or failures. Failed runs include incomplete rollbacks. Previews are excluded.\n\n${inventoryNote} Missing and expiry exceptions ignore all filters and use 48 hours of telemetry. Expiry refers to the vault certificate, not a live TLS check.'
  }
}
var history = {
  type: 9
  name: 'Run filters'
  content: {
    version: 'KqlParameterItem/1.0'
    parameters: [
      {
        id: guid(workspaceResourceId, 'renewal-history')
        name: 'History'
        label: 'Run history'
        type: 4
        isRequired: true
        value: { durationMs: 172800000 }
        typeSettings: { selectableValues: [86400000, 172800000, 604800000, 2592000000] }
      }
      {
        id: guid(workspaceResourceId, 'renewal-platform')
        name: 'Platform'
        label: 'Operating system'
        type: 2
        isRequired: true
        value: '*'
        jsonData: string([
          { value: '*', label: 'All platforms', selected: true }
          { value: 'Windows', label: 'Windows' }
          { value: 'Linux', label: 'Linux' }
        ])
      }
      {
        id: guid(workspaceResourceId, 'renewal-server')
        name: 'Server'
        label: 'Reporting server'
        type: 2
        isRequired: true
        value: '*'
        queryType: 0
        resourceType: 'microsoft.operationalinsights/workspaces'
        crossComponentResources: [workspaceResourceId]
        timeContextFromParameter: 'History'
        query: '${renewal}\n${serverOptions}'
      }
    ]
  }
}
var serverOptions = '''
Runs
| where "{Platform}" == "*" or OS == "{Platform}"
| distinct Computer
| project value=base64_encode_tostring(Computer), label=Computer, selected=false
| union (print value="*", label="All reporting servers", selected=true)
| order by selected desc, label asc
'''
var visiblePanels = filter(panels, panel => !empty(expectedComputers) || !(panel.?inventoryOnly ?? false))
var queries = map(visiblePanels, panel => {
  type: 3
  name: panel.title
  content: union({
    version: 'KqlItem/1.0'
    title: panel.title
    queryType: 0
    resourceType: 'microsoft.operationalinsights/workspaces'
    crossComponentResources: [workspaceResourceId]
    size: 0
    query: '${renewal}\n${(panel.?fixedWindow ?? panel.?maintenance ?? false) ? (panel.?definitions ?? '') : filteredRuns}${trim(panel.query)}'
  }, (panel.?maintenance ?? false) ? { timeContext: { durationMs: 1209600000 } } : (panel.?fixedWindow ?? false) ? { timeContext: { durationMs: 172800000 } } : { timeContextFromParameter: 'History' }, panel.settings)
})

resource workbook 'Microsoft.Insights/workbooks@2023-06-01' = {
  name: guid(workspaceResourceId, 'kvrenewal-workbook')
  location: location
  kind: 'shared'
  tags: tags
  properties: {
    displayName: displayName
    category: 'workbook'
    sourceId: workspaceResourceId
    serializedData: string({
      version: 'Notebook/1.0'
      items: concat([header, history], queries)
      fallbackResourceIds: [workspaceResourceId]
    })
  }
}

output resourceId string = workbook.id
