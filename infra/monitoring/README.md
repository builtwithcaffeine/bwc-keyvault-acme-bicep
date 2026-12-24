# Certificate renewal monitoring

[main.bicep](main.bicep) deploys a dedicated Log Analytics workspace (`PerGB2018`, 30-day retention, local authentication disabled), one cross-platform Azure Monitor data collection rule (DCR) and, by default, a shared workbook. Alerts require a notification destination. Acmebot's workspace is unchanged. Azure Monitor Agent (AMA) installation and VM associations are separate.

## Deployment options

- **New platform:** set `param enableRenewalMonitoring = true` in [the create parameters](../create/param.main.bicepparam). This uses the workload resource group and returns `renewalWorkspaceResourceId` and `renewalDataCollectionRuleResourceId`. Both outputs are empty when disabled. Disabling the option later does not delete resources in an incremental deployment.
- **Existing platform:** use this resource-group template directly to avoid redeploying Acmebot. Preview the change in an existing resource group using Azure CLI:

```powershell
az deployment group what-if `
  --resource-group rg-x-bwc-kvacme-dev-weu `
  --template-file .\main.bicep `
  --parameters location=westeurope workspaceName=log-bwc-kvrenewal-dev-weu dataCollectionRuleName=dcr-bwc-kvrenewal-dev-weu
```

Replace the example names and region. The standalone deployment returns `workspaceResourceId` and `dataCollectionRuleResourceId`. Use the latter for VM associations.

The create flow passes resource tags to the monitoring module. For standalone deployments supply `tags` explicitly (for example, `workload: 'kvrenewal'` and `environmentType: 'dev'` in a Bicep parameter object). The standalone default is empty. The renewal workspace is single-region; the template does not configure workspace replication.

### Notification and workbook settings

Example for the [create parameters](../create/param.main.bicepparam):

```bicep
param enableRenewalMonitoring = true
param enableRenewalWorkbook = true
param renewalAlertEmails = ['operations@example.com']
param renewalExpectedComputers = ['iis01.example.com', 'web01']
```

| Create parameter | Standalone parameter | Behaviour |
| --- | --- | --- |
| `enableRenewalWorkbook` | `enableWorkbook` | Defaults to `true` when monitoring is deployed. |
| `renewalActionGroupResourceId` | `existingActionGroupResourceId` | Full resource ID of an existing Action Group. Takes precedence over emails. |
| `renewalAlertEmails` | `alertEmails` | Creates `ag-<workload suffix>` with common alert schema email receivers. |
| `renewalCriticalActionGroupResourceId` | `criticalActionGroupResourceId` | Existing Sev0 destination; takes precedence over critical emails. |
| `renewalCriticalAlertEmails` | `criticalAlertEmails` | Creates a separate critical email group. Without either critical setting, Sev0 uses the standard destination. |
| `renewalExpectedComputers` | `expectedComputers` | Exact AMA `Computer` values, case insensitive. Empty disables the missing-run panel and rule only. Does not associate VMs. |

To reuse a group, replace the email setting with `param renewalActionGroupResourceId = '/subscriptions/<subscription-id>/resourceGroups/<group>/providers/Microsoft.Insights/actionGroups/<name>'`. The create outputs are `renewalAlertDestinationId` and `renewalWorkbookResourceId` (`actionGroupResourceId` and `workbookResourceId` standalone). Disabled features return empty strings. In incremental deployments, removing recipients or inventory does **not** remove old rules. Disable or delete obsolete rules explicitly. Azure Monitor log alerts and ingestion can incur charges.

## Manual VM onboarding

1. Check existing DCRs for overlapping collection. In the Azure portal, open **Monitor > Data Collection Rules** and select the `dcr-...-kvrenewal-...` rule.
2. Choose **Resources > Add**, select the Windows and Linux VMs, then **Apply**. The portal can install AMA when permissions allow. Confirm the managed identity, agent extension and association on each VM.
3. Confirm the Windows scheduled task or Linux systemd **timer** is enabled. The Linux service is a one-shot job and normally becomes inactive between runs. Wait for a non-preview run and verify ingestion below before adding the expected computer names. A configured machine that has never reported can alert on the first evaluation.

| Platform | Source | Destination |
| --- | --- | --- |
| [Windows](../../scripts/windows/README.md#windows-application-events) | `-EventLog`, Application provider `KeyVaultCertRenewal`, IDs 1000-1005, 1100-1109 and 1200-1205 | `Event` |
| [Linux](../../scripts/linux/README.md#syslog-monitoring) | `--syslog`, `local6` info/warning/error, process `KeyVaultCertRenewal` | `Syslog` |

Reserve `local6` for renewal on Linux hosts. AMA forwards the selected facility and levels; the ingestion transformation filters by process name before storage. The rule does not collect the Linux diagnostic file. Use a supported Syslog daemon such as rsyslog or syslog-ng configured for AMA. Journald alone is not a Syslog forwarding configuration.

After onboarding and running a renewal, check both sources in the **renewal** workspace. `isfuzzy=true` tolerates one table not existing yet; at least one must exist.

```kusto
union isfuzzy=true
    (Event
     | where TimeGenerated > ago(24h) and Source == "KeyVaultCertRenewal"
     | project TimeGenerated, Computer, OS="Windows", EventId=toint(EventID), Payload=RenderedDescription),
    (Syslog
     | where TimeGenerated > ago(24h) and ProcessName == "KeyVaultCertRenewal"
     | project TimeGenerated, Computer, OS="Linux", EventId=toint(parse_json(SyslogMessage).EventId), Payload=SyslogMessage)
| order by TimeGenerated desc
```

IDs 1000, 1001 and 1002 represent successful, warning and failed runs; 1003 and 1004 are per-host expiry events. Both platforms use 1005 for incomplete rollback. Do not count expiry events as runs. Linux exit codes are native Bash process results, not Windows stage codes.

## Alert rules

[alerts.bicep](alerts.bicep) deploys 12 stateful rules with a standard destination, or 13 with inventory. A critical destination alone enables only the three Sev0 rules. No destination means no rules. Check `renewalCriticalAlertDestinationId` (`criticalDestinationId` standalone) for the effective P1 route. Rules split by computer, and additionally by hostname for expiry. [Shared queries](renewal.kql) exclude previews and deduplicate summaries by computer and run ID.

The optional [Windows task](../../scripts/windows/README.md#azure-cli-maintenance) and [Linux timer](../../scripts/linux/README.md#azure-cli-maintenance) always request Application or Syslog auditing respectively. Redeploy the DCR before enabling them. `Operation=AzureCliUpgrade` events share a `RunId` and never count as renewals:

- 1200: preflight passed; 1201: managed identity failed; 1202: certificate metadata access failed (including connectivity); 1205: probe timeout. 1203 and 1204 are reserved.
- 1100: compliant; 1101: update available; 1102: installation starting; 1103: upgrade verified.
- 1104: installer failed; 1107: post-install checks failed. These intermediate events do not page while recovery is underway.
- 1105: previous version, login and vault access revalidated; 1106: CLI unavailable, recovery incomplete or pending marker found; 1108: deferred (including source errors, missing packages, lock contention and quarantine); 1109: package verification failed.

| Condition | Severity | Evaluation / lookback |
| --- | --- | --- |
| Incomplete rollback (1005) | Sev0 | 5 min / 15 min |
| CLI unavailable (1106 or renewal `AzureCliUnavailable`), or 1102 without 1103/1105/1106 after one hour | Sev0 | 5 min / 15 min for failures, 2 hours for interrupted runs |
| CLI package integrity (1109) | Sev1 | 5 min / 15 min |
| Maintenance preflight failed (1201-1205) | Sev1 | 5 min / 15 min |
| CLI recovered or maintenance deferred (1105, 1108) | Sev2 | 5 min / 15 min |
| Live TLS verification failed | Sev1 | 5 min / 15 min |
| Authentication failed (Windows category or Linux authentication stage) | Sev1 | 5 min / 15 min |
| Other failures (1002 excluding TLS, CLI unavailability and authentication) | Sev1 | 5 min / 15 min |
| Completed with warnings (1001) | Sev3 | Hourly / 2 hours |
| Expired | Sev0 | 5 min / 48 hours |
| Still valid with at most 7 days remaining | Sev1 | Hourly / 48 hours |
| More than 7 and at most 14 days remaining | Sev2 | Hourly / 48 hours |
| Expected computer without a summary in the last 8 hours | Sev2 | Hourly / 48 hours |

**Rollout order:** upgrade the [Windows task](../../scripts/windows/README.md#running-on-a-schedule) and [Linux timer](../../scripts/linux/README.md#running-on-a-schedule) to three-hourly polling and confirm ingestion before applying the 8-hour rule to those computers. Daily schedules will otherwise trigger false alarms.

The 8-hour threshold allows for two missed three-hourly checks plus scheduling jitter. The workbook shows missing computers on refresh. The rule evaluates hourly, so a previously reporting computer normally triggers an alert 8–9 hours after its last summary. The 48-hour query range is not a grace period. Previews and expiry events do not count as runs.

A failed run counts as reporting. For [missing runs](missing.kql), check the schedule, AMA and DCR before investigating renewal itself. For an incomplete rollback, inspect bindings, web server configuration and backups before retrying. Alert resolution can mean the event aged out, not that the server recovered. A warning summary can accompany an expiry alert because the summary can include other problems.

## Workbook and acceptance checks

Open **Monitor > Workbooks** and select `wb-...-kvrenewal-...` with read access to the workbook and workspace. Filter the [automation workbook](workbook.bicep) by history (default 48 hours), operating system and reporting server. The server list reflects the selected period and platform.

- **Overview and hourly history:** reporting servers are distinct computers. Success percentage is the number of warning-free successes divided by all non-preview runs. The failed tile includes incomplete rollbacks; the chart breaks them out separately.
- **CLI maintenance:** latest terminal event per computer over 14 days, independent of filters. Check version changes, rollback, login and vault access. No event does not prove compliance. The interrupted-upgrade alert requires an ingested start event; it cannot detect a disabled weekly job or total loss of telemetry. Check task/timer health separately.
- **Automation metrics by platform:** average run duration in seconds, hostname updates (not unique certificates), successful TLS checks (IIS bindings or Linux SNI hostnames), TLS failures and completed or incomplete rollbacks. Older Linux summaries without `DurationMs` are excluded from this panel only.
- **Latest run and failure diagnostics:** green means successful, amber means warning, red indicates failure or an urgent exception. Linux `NeedsUpdate` is a count of hosts needing work, not confirmed updates. Use the run ID to correlate events and the computer and timestamp to locate Linux diagnostics.

The optional missing-server panel and [expiry panel](expiry.kql) ignore all filters and always query the entire fleet over the last 48 hours. A newer completed success or warning run supersedes older expiry events on that computer. Expiry is based on the selected Key Vault certificate, **not** a probe of the certificate being served. An empty expiry view is not proof of health.

After deployment, compare each platform's latest run ID and result with its local events. Check that a preview does not change the counts. Test the Action Group from the portal; separately, in a test environment, use a never-reporting computer name to verify missing-run notification and confirm the panel stays visible when history is shortened to one day.
