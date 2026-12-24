# Create deployment

This folder contains the Bicep entrypoint used to deploy the full Acmebot platform and supporting Azure resources.

## What it does

- Creates the resource group, managed identities, storage, Key Vault, observability, and Function App
- Deploys Microsoft Entra resources through the Microsoft Graph Bicep extension
- Deploys the Acmebot package into the Function App using OneDeploy
- Supports three network topologies via `networkTopology`: `standalone`, `hubSpoke` and `existing`
- Optionally creates [renewal monitoring](../monitoring/README.md) in the workload resource group. Set `enableRenewalMonitoring = true` to create the separate `kvrenewal` workspace, shared Windows/Linux DCR and workbook. Supply `renewalActionGroupResourceId` or `renewalAlertEmails` for alerts, and `renewalExpectedComputers` for missing-run checks. VM onboarding is manual. Monitoring defaults to `false`; Acmebot diagnostics and Application Insights keep their original workspace.

For Sev0 (P1) alerts, optionally set `renewalCriticalActionGroupResourceId` or `renewalCriticalAlertEmails`. The existing group ID wins over emails; without either, Sev0 uses the standard group. A critical destination alone enables only Sev0 rules. The effective ID is returned as `renewalCriticalAlertDestinationId`. Deploying monitoring does not enable machine-wide CLI updates on VMs.

## Files

- `main.bicep` — full platform deployment template
- `param.main.bicepparam` — example parameter file for the create flow
- `Invoke-AzDeployment.ps1` — deployment wrapper for validation, what-if, and execution

## Versioning

Use `acmebotReleaseTag` in `param.main.bicepparam` to choose the Acmebot release:

- `latest` — deploy the newest GitHub release asset
- `5.0.0` or `v5.0.0` — deploy a pinned release

The template normalizes the tag and builds the correct package URL automatically.

## Notes

- This is the initial deployment path for the environment.
- The Key Vault uses Access Policies by design to support the Application Gateway certificate scenario.
- The `dependsOn` helpers are intentionally retained as visual guidance for engineers.

---

### Last updated

2026-12-23
