# Invoke-KeyVaultCertRenewal.ps1

Renews IIS TLS certificates from Azure Key Vault using the VM's managed identity. Handles multiple sites on one host, updates the bindings, and never writes the PFX to disk in the clear. Supports both the machine certificate store and the IIS Central Certificate Store.

## What it does

1. **Ensuring log rotation** - creates `C:\ProgramData\KeyVaultCertRenewal`, restricts it to SYSTEM and Administrators, archives the previous day's log, and prunes archives older than 30 days.
2. **Checking Azure CLI** - if `az` is missing, refreshes the process PATH from machine and user settings without discarding session-only entries. This avoids reinstalling Azure CLI when the parent shell predates installation. Only if `az` is still missing does it verify and install the signed MSI, then refresh PATH again. Reads `az version -o json` directly in PowerShell to avoid Windows PowerShell 5.1 quoting issues.
3. **Authenticating to Azure** - `az login --identity`, using the user-assigned identity when one is supplied. The legacy `--username` syntax is tried only if the CLI explicitly rejects `--client-id` as an unknown argument. Network and identity failures preserve the original diagnostic.
4. **Detecting web server** - confirms `W3SVC` is present, loads the `WebAdministration` module, and detects whether the Central Certificate Store is enabled.
5. **Collecting server names** - reads HTTPS host headers; HTTP-only hosts are reported and skipped.
6. **Locating Key Vault** - uses `-KeyVaultName`, or the single vault the identity can see.
7. **Matching certificates** - looks up an exact-name certificate first, then optionally a configured fallback certificate; verifies SAN coverage and validity.
8. **Checking certificate status** - compares each vault thumbprint against what is installed and against the live binding.
9. **Downloading certificates** - fetches the exact backing secret version identified by the certificate's `sid` and validates all downloaded PFX files in memory before installation.
10. **Installing certificates** - imports into `LocalMachine\My` (intermediates into `LocalMachine\CA`), or writes `<hostname>.pfx` to the Central Certificate Store share.
11. **Applying IIS bindings** - updates every HTTPS binding for each hostname, enables SNI, then reads each one back to verify.
12. **Reloading IIS** - restarts IIS only when requested.
13. **Verifying live TLS** - connects locally to every updated HTTPS binding using SNI and verifies the certificate clients receive. If Windows reports an algorithm mismatch (`0x80090331`) during default negotiation, the probe retries that binding with explicit TLS 1.2 within the original timeout. This also applies to existing-binding and rollback checks. Trust, hostname and thumbprint checks remain in force.
14. **Execution summary** - reports host counts, dry-run changes, verified TLS bindings, rollback status, warnings, elapsed time and exit code.

## Certificate naming

Key Vault names cannot contain dots, so each host name maps to a certificate by replacing them with dashes:

```
iis-site-one.az.builtwithcaffeine.cloud  ->  iis-site-one-az-builtwithcaffeine-cloud
```

The script reads certificates and secrets by name; it does not need data-plane `list` permissions. Supply `-KeyVaultName` to avoid management-plane vault discovery. Without it, the identity must be able to enumerate vaults in the selected subscription and see exactly one.

If no exact-name certificate exists, the optional wildcard fallback is tried. Hosts without a covering certificate are reported and skipped, but the run fails if no HTTPS host matches. An exact-name certificate with a mismatched SAN aborts the run before installation.

Only an explicit `CertificateNotFound` response triggers wildcard fallback or a missing-host warning. By default each CLI process has 30 seconds. Vault discovery, certificate reads and pinned secret reads get up to three attempts on timeouts, transient service errors or an unsuccessful exit without stderr, waiting 5 then 10 seconds. Access denied and certificate validation errors are not retried. Progress is reported every 10 seconds during long calls. Secret output and secret diagnostics are not logged. If a read still fails, renewal stops before installation. `Using Key Vault` identifies the selected vault, not a successful connection to its certificate endpoint.

An optional wildcard fallback can be supplied by Key Vault certificate name:

```powershell
.\Invoke-KeyVaultCertRenewal.ps1 -WildcardCertificateName star-contoso-com
```

The script uses it only when a hostname-specific certificate is not found, and only if its DNS SAN covers that hostname. For example, `*.contoso.com` covers `api.contoso.com`, but not `contoso.com` or `v2.api.contoso.com`. Certificates that are expired or not yet valid abort the run before local changes. The wildcard certificate is installed once in store mode and bound on each matching HTTPS/SNI binding. In CCS mode, the same PFX is written under each covered hostname's `<hostname>.pfx` filename.

## Certificate policy

Exact and wildcard certificates must have a versioned Key Vault secret identifier, an RSA key of at least 2048 bits or an ECDSA key of at least 256 bits, and must not be CA certificates. If present, EKU must include Server Authentication and key usage must permit digital signatures or RSA key encipherment. These checks also run during `-DryRun`.

For both store modes, each downloaded PFX must contain exactly one private-key certificate matching the selected leaf. Windows must build a trusted server-authentication chain using machine trust and the supplied certificates. Unrelated certificates and alternate chains outside the selected path are rejected. Ensure the VM trusts the issuing CA and can reach required revocation endpoints; an offline revocation failure stops installation. Dry runs and already-current hosts do not download a PFX or perform this chain check.

## The PFX never touches disk in the clear

The script decodes the Key Vault secret in memory. Machine-store imports use `MachineKeySet | PersistKeySet` so IIS can use the key after the process exits. The script does not request `Exportable`. Decoded PFX buffers are cleared when installation finishes or during failure cleanup.

Under Central Certificate Store the certificate has to become a file, so it is re-encrypted in memory under the CCS password using `EphemeralKeySet` - the private key never enters a machine key container - and written via a temp name that is then moved into place, so IIS never reads a half-written file.

## Central Certificate Store

CCS is detected automatically via `Get-WebCentralCertProvider`. When enabled, the model changes: certificates are files named `<hostname>.pfx` on the store share, and bindings carry no thumbprint at all - they simply set `sslFlags` bit 2 and IIS resolves the certificate by host header at request time.

On Windows Server, the provider cmdlet can throw `NullReferenceException` when the optional CCS role service is absent. In that case the script uses `LocalMachine\My` only if `Get-WindowsFeature Web-CertProvider` reports `Available` or `Removed`. If the role is installed, its state is unknown, or a managed HTTPS binding requires CCS, renewal stops. Machine-store deployments do not need CCS installed.

Because every PFX in the share must be encrypted with the provider's private key password, and Windows will not hand that password back once configured, you have to supply it:

```powershell
$ccsPassword = Read-Host -AsSecureString 'CCS private key password'
.\Invoke-KeyVaultCertRenewal.ps1 -CentralCertStorePassword $ccsPassword
```

The script refuses to run rather than guess if CCS is enabled and no password is given. Differences in CCS mode:

| | Store mode | CCS mode |
| --- | --- | --- |
| Certificate lives in | `LocalMachine\My` | `<share>\<hostname>.pfx` |
| Staleness check | Store thumbprint + binding thumbprint | File thumbprint + binding `sslFlags` |
| Binding change | Enable SNI and call `AddSslCertificate` for every matching binding | `sslFlags` set to SNI + CCS on every matching binding |
| Verification | Every binding's `certificateHash` and SNI flag read back | File thumbprint and each binding's SNI + CCS flags read back |
| Backup | `applicationHost.config` | `applicationHost.config` + the previous `.pfx` |

CCS backups of `.pfx` files are deleted as soon as the run succeeds - they are private keys, and unlike a config file there is no reason to keep them for a month.

For scheduled CCS runs, use a wrapper that retrieves the password as a `SecureString` from a secret provider under the task identity. Never put passwords in task arguments or the XML. The script stops if provider discovery fails, the enabled provider has no path, or an HTTPS binding requires CCS while the provider is disabled.

## Binding handling

| Existing binding | Action |
| --- | --- |
| One or more https bindings with a different certificate | Rebinds every matching hostname binding to the new thumbprint and enables SNI |
| http binding only | Reports and skips it; no HTTPS binding or certificate is created |
| All https bindings already on the right thumbprint with SNI | Left alone |

`-NoBindingCreate` is retained as a deprecated compatibility switch; HTTP-only hosts are always skipped.

After applying, every matching binding is read back. Store-mode bindings must use `My` with SNI and the expected `certificateHash`; CCS bindings must have both SNI and CCS flags. An unreadable existing CCS file stops replacement: check the password and file before retrying.

When W3SVC is running, the script checks each updated IP and port locally with the binding hostname as SNI. Wildcard addresses use loopback. The normal Windows TLS trust and hostname checks must succeed and the served thumbprint must match. Allow time for HTTP.sys or CCS caching via `-TlsVerificationTimeoutSeconds`. Stopped sites on a running W3SVC must be reachable for verification; stopped W3SVC instead reports pending activation.

Use `-DryRun -VerifyExistingCertificates` after startup to check already-current HTTPS bindings without downloading secrets or applying changes. The opt-in check runs before updates, fails if W3SVC is stopped or the served certificate differs, and does not automatically rebind an unhealthy endpoint. Without the switch, unchanged hosts are not probed.

On failure the script restores only touched bindings and published CCS files. It checks the previous certificate on affected endpoints where one was configured and W3SVC was running. An incomplete rollback retains the new imports for recovery.

## Requirements

- Windows Server with IIS (`W3SVC` and the `WebAdministration` module). SNI requires IIS 8.0 or later.
- A managed identity with **get** on the target vault's certificates and secrets.
- Certificates must be currently valid, include a DNS SAN covering each host, and have an exportable private key in the Key Vault secret.
- If the Central Certificate Store is enabled, its private key password (`-CentralCertStorePassword`) and a store path reachable by the account running the script.
- The vault's data plane must be reachable. With a private endpoint, confirm `<vault>.vault.azure.net` resolves to the endpoint's address - a wrong answer surfaces as a TLS hostname mismatch.
- Must run **as Administrator** - it writes to the machine certificate store and edits `applicationHost.config`.
- Windows PowerShell 5.1 or PowerShell 7+.

## Usage

```powershell
.\Invoke-KeyVaultCertRenewal.ps1 [options]
```

| Parameter | Purpose |
| --- | --- |
| `-KeyVaultName <name>` | Skip vault auto-detection |
| `-WildcardCertificateName <name>` | Optional fallback certificate name used only when an exact hostname certificate is not found |
| `-ClientId <guid>` | Authenticate as a specific user-assigned identity |
| `-CentralCertStorePassword <SecureString>` | Required when IIS Central Certificate Store is enabled |
| `-NoBindingCreate` | Deprecated compatibility switch; HTTP-only hosts are always skipped |
| `-RestartIis` | Run `iisreset /noforce` after applying |
| `-AzureCliTimeoutSeconds` | Per CLI process, default 30 (1-600) |
| `-AzureCliMaxAttempts` | Key Vault attempts including the first, default 3 (1-5) |
| `-RetryDelaySeconds` | Initial retry delay, default 5 (1-60), doubled each retry |
| `-TlsVerificationTimeoutSeconds` | Per binding during activation and rollback, default 30 (1-300) |
| `-VerifyExistingCertificates` | Also probe current HTTPS bindings before changes, including during dry runs |
| `-ExecutionTimeoutMinutes` | Cooperative run budget, default 55 minutes (3-55), including rollback reserve |
| `-CleanupOldCertificates` | Opt in to removing expired managed certificates from `LocalMachine\My` |
| `-CertificateRetentionDays` | Days after expiry before optional cleanup, default 30 (1-3650) |
| `-JsonLog` | Append one structured run summary to the daily JSON Lines file |
| `-EventLog` | Write the run summary and non-preview expiry alerts to the Windows Application log. Automatically register the source on first use. Enabled in the supplied task. |
| `-UseExitCodes` | Return stage-specific process exit codes; enabled in the supplied scheduled task |
| `-DryRun` | Report what would change without installing or binding anything |

`KEY_VAULT_NAME` and `AZURE_CLIENT_ID` work as environment variables too.

### First run on an IIS server

Run from an elevated PowerShell session. Replace the example vault and client ID. For a system-assigned identity, omit `ClientId` and ensure `AZURE_CLIENT_ID` is unset. For CCS, also supply the secure password described above.

```powershell
$renewal = @{
    KeyVaultName = 'kv-renewal-lab'
    ClientId     = '<user-assigned identity GUID>'
}
.\Invoke-KeyVaultCertRenewal.ps1 @renewal -DryRun -VerifyExistingCertificates -JsonLog
```

Preview can create and rotate logs, refresh PATH, install Azure CLI and sign in. It does not download private keys, change certificates or bindings, prune certificates or restart IIS. Only **already-current** bindings are probed in preview. A successful preview does not prove a replacement can be installed or served.

Review the vault, hostnames, skipped hosts and proposed updates before running the next command. It **applies changes**:

```powershell
.\Invoke-KeyVaultCertRenewal.ps1 @renewal -VerifyExistingCertificates -JsonLog
```

Check `Outcome`, `Rollback` and `TlsVerified` in the summary record. Host counts and TLS checks are different: one updated host on two ports can produce two verified bindings. If activation is pending, start IIS when appropriate and repeat the preview with verification.

## Testing and validation

Run both offline suites from `scripts\windows` in a fresh PowerShell 7 session on Windows with Pester 5.7.1 installed. This uses the CI coverage threshold and temporarily removes Azure CLI from the test session's PATH:

```powershell
Import-Module Pester -RequiredVersion 5.7.1 -ErrorAction Stop
$config = New-PesterConfiguration
$config.Run.Path = '.\tests'
$config.Run.PassThru = $true
$config.CodeCoverage.Enabled = $true
$config.CodeCoverage.Path = '.\Invoke-KeyVaultCertRenewal.ps1'
$config.CodeCoverage.CoveragePercentTarget = 90
$config.CodeCoverage.OutputPath = Join-Path $env:TEMP "KeyVaultCertRenewal-Coverage-$PID.xml"
$originalPath = $env:Path
try {
    $env:Path = "$env:SystemRoot\System32;$env:SystemRoot\System32\WindowsPowerShell\v1.0;$PSHOME"
    if (Get-Command az -CommandType Application -ErrorAction SilentlyContinue) {
        throw 'Azure CLI is still on the offline test PATH.'
    }
    $result = Invoke-Pester -Configuration $config
} finally {
    $env:Path = $originalPath
}
if ($result.Result -ne 'Passed' -or !$result.TotalCount -or $result.PassedCount -ne $result.TotalCount) {
    throw 'Offline tests failed, were skipped or did not run'
}
if ($result.CodeCoverage.CoveragePercent -lt 90) { throw 'Renewal command coverage is below 90%' }
```

The offline tests load the workflow and helper functions without executing the
administrative entry point, contacting Azure, or modifying IIS. They cover certificate SAN matching,
mocked managed-identity command selection, Key Vault exact-name/wildcard
selection, PFX thumbprint reading, DER parsing, native command output/exit-code
handling, multi-binding host selection, HTTP-only host skipping, and IPv6 IIS
binding parsing. Mocked store checks cover stale secondary bindings, missing
private keys, and CCS file and flag mismatches. Certificate fixtures exercise
invalid dates, mismatched SANs, and reuse of a shared wildcard.

The [maintenance suite](tests/AzureCliMaintenance.Tests.ps1) simulates GitHub, Azure CLI and MSI operations. It checks digest and publisher rejection, preflight failures, missing rollback material, quarantine, interrupted upgrades, successful upgrades and recovery. It does not install packages or validate a real Microsoft signature.

The 90% CI threshold measures [the renewal script](Invoke-KeyVaultCertRenewal.ps1) only, not [the maintenance helper](AzureCliMaintenance.ps1). To measure both together locally, set `$config.CodeCoverage.Path = '.\Invoke-KeyVaultCertRenewal.ps1', '.\AzureCliMaintenance.ps1'` before running Pester. This produces a combined percentage, not separate coverage figures.

The renewal tests exercise parameter
binding and dispatch with a stubbed run, use temporary directories for log rotation
and success markers, and simulate Event Log writes. No elevation is needed.
The [Windows renewal workflow](../../.github/workflows/validate-windows-renewal.yml)
runs the offline suite on Windows for relevant pull requests and pushes to main.
Missing or failed tests and command coverage below 90% fail the check.
Rollback tests use simulated binding methods and stores, ephemeral keys, real
encrypted PFX files and a disposable configuration file.

### Live integration: disposable IIS VM only

The [live Pester suite](integration/Renewal.Live.Tests.ps1) **changes real bindings,
certificates and CCS files**. It is skipped by default and excluded from CI.
Use a dedicated VM, test vault and isolated share. Snapshot the VM and separately
back up the share. Stop other renewal tasks. A successful run leaves the new
certificate installed and retains the previous machine certificate.
Restore the snapshot and share before repeating or switching modes.

The lab suite independently checks the certificate served before renewal, after rollback and after renewal. Each probe starts with default .NET negotiation. Only a Schannel algorithm mismatch (`0x80090331`) triggers one retry over a fresh TCP connection with explicit TLS 1.2, the same port and the same SNI hostname. Trust and hostname validation remain enabled.

1. Preinstall Azure CLI, Pester 5.7.1 and IIS with native WebAdministration and
   the Central Certificate Store management cmdlets. Enable the lab VM identity
   and grant it certificate and secret **get** on the test vault.
2. Configure only `*:<port>:<lab-hostname>` HTTPS bindings on the VM, e.g. ports
   443 and 8443. Use SNI and a **different, currently valid** initial certificate.
   Both old and new certificates must be trusted on the VM and cover the lab DNS
   name. The test connects to loopback with that SNI name and normal TLS validation.
3. For the first run disable CCS and use `LocalMachine\My`. For a separate run
   enable CCS, set SNI + CCS on every HTTPS binding and seed the dedicated share
   with the previous encrypted `<hostname>.pfx`. The test account needs share
   read/write/delete access. Do not share this store with another server.
4. In elevated **64-bit Windows PowerShell 5.1**, from this directory, replace
   the placeholders below. Pin the **new** certificate's 40-digit thumbprint
   from the test vault (no spaces). Do not derive the approved VM name automatically.

```powershell
Import-Module Pester -RequiredVersion 5.7.1 -ErrorAction Stop
$lab = @{
  AllowLabChanges    = $true
  ComputerName       = 'IIS-LAB-01'
  DnsName            = 'api.lab.contoso.com'
  VaultName          = 'kv-renewal-lab'
  ExpectedThumbprint = '<new certificate thumbprint>'
  # ClientId = '<user-assigned identity GUID>'  # otherwise system-assigned
  # WildcardCertificateName = 'star-lab-contoso-com'
}
# For the separate CCS run only, uncomment both lines:
# $lab.CcsShare = '\\lab-files\isolated-ccs'
# $lab.CcsPassword = Read-Host 'Lab CCS password' -AsSecureString
try {
  $container = New-PesterContainer -Path .\integration\Renewal.Live.Tests.ps1 -Data $lab
  $result = Invoke-Pester -Container $container -Output Detailed -PassThru
  if ($result.Result -ne 'Passed' -or $result.PassedCount -ne 1) { throw 'Live renewal check failed or skipped' }
} finally {
  if ($lab.CcsPassword) { $lab.CcsPassword.Dispose() }
}
```

The test runs a dry run, checks the public certificate, injects one readback
exception after applying changes, and checks the original TLS certificate on
every port after rollback. It then renews normally, verifies the new served
certificate and checks that a repeat run skips the secret download. CCS file
restoration is checked byte-for-byte. On failure, inspect the log and current
bindings before restoring the lab; a failed test does not guarantee rollback.

## Running on a schedule

The supplied task uses `-UseExitCodes -EventLog` and registers the Application event source automatically on first run. For an existing task, add `-EventLog` to its action while preserving the vault and identity settings. Replacing the script alone does not update the task. Remove `-EventLog` if local event reporting is not wanted.

[KeyVaultCertRenewal.xml](KeyVaultCertRenewal.xml) runs `powershell.exe` as LOCAL SYSTEM and expects **`C:\CertRenewal\Invoke-KeyVaultCertRenewal.ps1`**. If you use a different folder, update both `-File` and `WorkingDirectory` before importing.

ACMEbot renews certificates in Key Vault independently. Windows polls at **00:00, 03:00, 06:00, 09:00, 12:00, 15:00, 18:00 and 21:00** server local time, each with up to 30 minutes of random delay. A certificate published at 01:00 should be detected at 03:00-03:30. Under normal conditions, allow up to 3.5 hours between scheduled starts, plus processing time. Updates can occur during business hours; there is no maintenance window.

Eight scheduled checks per day increase Key Vault metadata requests and log volume compared with daily polling. When everything is current, the script skips private-key downloads, configuration backups and IIS updates. The task requires network availability, catches up after downtime, ignores overlapping starts and requests up to three retries one hour apart after failure. Retries can coincide with the next scheduled check.

The task limit is one hour. Update existing tasks separately; replacing the script does not change a previously imported ten-minute limit. The script checks its budget between operations. Before installation it requires 60 seconds for recovery plus two full TLS passes (activation and rollback) across the targeted bindings when IIS is running. If time runs short during changes, it attempts rollback without applying the deadline to recovery itself. This does not interrupt an in-flight IIS or filesystem operation. Size the task for the number of bindings and configured TLS timeout.

```powershell
New-Item -ItemType Directory -Path C:\CertRenewal -Force
Copy-Item .\Invoke-KeyVaultCertRenewal.ps1 C:\CertRenewal\

# Import the task. The managed identity is assigned to the VM.
Register-ScheduledTask -TaskName 'KeyVaultCertRenewal' `
  -Xml (Get-Content .\KeyVaultCertRenewal.xml -Raw)
```

Or with `schtasks`:

```powershell
schtasks /create /tn "KeyVaultCertRenewal" /xml "KeyVaultCertRenewal.xml"
```

If the VM has more than one managed identity, add `-ClientId <guid>` to the `<Arguments>` line in the XML before importing, or set `AZURE_CLIENT_ID` as a machine environment variable.

**Upgrading an existing task:** copying the XML to disk does not change registered triggers. Export the current task, review its action and preserve any custom paths, vault, identity or CCS wrapper in the new XML before replacing the definition. Run from an elevated PowerShell session:

```powershell
Export-ScheduledTask -TaskName 'KeyVaultCertRenewal' |
  Set-Content -LiteralPath .\KeyVaultCertRenewal.previous.xml -Encoding Unicode
# After reviewing and merging local settings:
Register-ScheduledTask -TaskName 'KeyVaultCertRenewal' `
  -Xml (Get-Content .\KeyVaultCertRenewal.xml -Raw) -Force
```

Verify the eight triggers and next run. The optional manual start performs a real renewal check and can update IIS:

```powershell
(Get-ScheduledTask -TaskName 'KeyVaultCertRenewal').Triggers |
  Select-Object StartBoundary, RandomDelay, Enabled
Get-ScheduledTaskInfo -TaskName 'KeyVaultCertRenewal'   # next run time, last result
Start-ScheduledTask -TaskName 'KeyVaultCertRenewal'     # run now
Get-Content C:\ProgramData\KeyVaultCertRenewal\keyvault-cert-renewal.log -Tail 50
```

The supplied task uses `-UseExitCodes`. Update existing tasks to pick up that argument as well as the one-hour limit. Without the switch, failures still throw PowerShell exceptions. With it, `LastTaskResult` identifies the failed stage:

| Code | Meaning |
| --- | --- |
| 0 | Completed, dry run, or pending activation. Check `Outcome`, `Warnings` and `Skipped` before assuming every endpoint is live. |
| 1 | Unclassified failure |
| 2 | Prerequisites, configuration or overlapping run |
| 3 | Managed identity authentication |
| 4 | Key Vault discovery or certificate/secret retrieval |
| 5 | Certificate or PFX validation |
| 6 | Installation or CCS publication |
| 7 | IIS binding, readback or restart |
| 8 | Live TLS verification |
| 9 | Incomplete rollback. Inspect affected bindings, stores and backups before retrying. |
| 10 | Deadline reached or insufficient time for safe recovery |

PowerShell startup and parameter errors can occur before the script can report a stage.

## Azure CLI maintenance

This optional job updates the **machine-wide** Microsoft x64 MSI, not a private copy. Do not enable it alongside another CLI updater. It runs as SYSTEM on Sundays at 01:00 local time with up to 15 minutes of jitter, catches up after downtime and shares the renewal mutex. It does not renew certificates or request a reboot.

1. Use a supported Microsoft x64 MSI installation with `az.cmd` under `C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin` on the machine PATH. Allow HTTPS to the GitHub API, GitHub release downloads and redirects, Microsoft trust services and Key Vault. Both current and target releases must offer x64 MSIs with GitHub SHA-256 digests and valid Microsoft signatures.
2. Place [the renewal script](Invoke-KeyVaultCertRenewal.ps1) and [maintenance helper](AzureCliMaintenance.ps1) together in `C:\CertRenewal`. Restrict writes to Administrators and SYSTEM. Set machine variables `KEY_VAULT_NAME` and `AZURE_CLI_PROBE_CERTIFICATE` (an existing certificate name, not a hostname). Optionally set `AZURE_CLIENT_ID` for a user-assigned identity. Alternatively append `-KeyVaultName kv-example -ProbeCertificateName site-example-com` and optionally `-ClientId <guid>` to the maintenance XML action. Confirm SYSTEM sees the settings.
3. After pilot approval, register the [separate task](KeyVaultCertMaintenance.xml) from an elevated PowerShell session in this directory:

```powershell
Register-ScheduledTask -TaskName 'KeyVaultCertMaintenance' -Xml (Get-Content .\KeyVaultCertMaintenance.xml -Raw) -Force
```

`-MaintainAzureCli` is a live operation, incompatible with `-DryRun`. It checks the CLI version, managed identity login and certificate metadata read (no secret download), stages both verified packages, upgrades only to a newer stable version and repeats the checks. A failed upgrade attempts recovery to the previous version and rechecks access. Only compliant or upgraded runs return success. Check Application events from `KeyVaultCertRenewal` and the [alert guide](../../infra/monitoring/README.md#alert-rules).

Under `C:\ProgramData\KeyVaultCertRenewal`, `cli-upgrade.failed` quarantines the recovered target until a different release appears. `cli-upgrade.pending` blocks all further upgrades. Disable maintenance, inspect the run and retained MSI directory, repair the approved CLI if necessary, and verify version, managed identity and certificate access as SYSTEM before clearing a pending marker. Clear a quarantine manually only for an approved retry. The [offline tests](tests/AzureCliMaintenance.Tests.ps1) mock MSI, GitHub and Azure interactions; pilot a real upgrade and rollback before fleet rollout.

## Safety behaviour

- **Idempotent.** Current bindings are not rewritten or restarted. New machine certificates have no friendly name. A non-preview run clears legacy `KeyVaultCertRenewal:<thumbprint>` labels and recorded script-assigned DNS labels on matched machine certificates. Administrator labels are preserved.
- **Verified before trusted.** The imported thumbprint is checked against Key Vault, and the resulting binding is read back and compared.
- **Rollback.** The script checks for binding changes before writing, restores individual flags and certificate associations on failure, and never automatically copies the full IIS snapshot over live configuration. Unexpected flags or a conflicting thumbprint can require manual recovery. Avoid simultaneous edits to managed bindings or CCS files.
- **Single instance.** A global mutex prevents overlapping runs. Normal exits and exceptions release it and clear decoded PFX buffers. Forced process termination cannot guarantee cleanup.
- **Retention.** Old machine certificates are kept by default. Keep `managed-<thumbprint>.txt` files in the protected log directory: they record the thumbprints of managed certificates. A blank friendly name alone never authorizes deletion. With `-CleanupOldCertificates`, successful running-IIS store runs (including already-current runs) prune only certificates with a matching ownership record or legacy marker, past their expiry retention period and not bound to IIS. This cannot detect non-IIS consumers such as WinRM or RDP. Leave cleanup off on shared hosts. Dry runs do not prune.
- **Expiry alerting.** A selected Key Vault certificate within 14 days of expiry raises a warning even when it is about to be installed. Check ACME issuance separately. The renewal script deploys certificates; it does not issue replacements.

## Backups

`applicationHost.config` is copied to `C:\ProgramData\KeyVaultCertRenewal\backups\<timestamp>-<RunId>\` before any binding is touched. This snapshot alone does not restore HTTP.sys certificate associations. After a manual restore, check the certificate served on each affected hostname and port. Backups older than 30 days are pruned automatically.

Only restore the full snapshot after reviewing intervening IIS changes. This overwrites the entire live configuration, including unrelated edits. Substitute the affected run's actual backup directory:

```powershell
Copy-Item C:\ProgramData\KeyVaultCertRenewal\backups\20260827221955-34fa11b06ca44275a0db582f55655de9\applicationHost.config `
          $env:windir\system32\inetsrv\config\applicationHost.config -Force
```

## Logging

The console shows the run ID only at startup and in the execution summary. The text log at `C:\ProgramData\KeyVaultCertRenewal\keyvault-cert-renewal.log` keeps it on every line and includes the full backup path:

```
2026-08-27 22:19:52 [34fa11b06ca44275a0db582f55655de9] ==> Matching certificates
2026-08-27 22:19:54 [34fa11b06ca44275a0db582f55655de9] OK  Matched 1 of 1 host(s)
```

The console separates stages with a blank line and uses cyan for stages (`==>`), gray for information, dark gray for details, green for success (`OK`), yellow for warnings (`!!`) and red for failures (`XX`). The timestamped log stays plain text without extra blank lines. The log directory is ACL'd to SYSTEM and Administrators only, since it names every host and vault the machine touches.

Version 2.1.0 uses the same `RunId` in text logs, structured records and backup names. File logging starts only after directory permissions are set. Structured records include the version, computer, UTC start and finish, `DurationMs`, `StageMilliseconds`, last stage, outcome, exit code, rollback status and counters. They omit CLI output, exceptions, passwords and certificate material.

- `last-success.json` is written even without `-JsonLog`. It records the latest completed run with at least one updated or unchanged host, not necessarily a new installation or a live TLS check. Skipped hosts and warnings can coexist with success. Failed, empty, dry-run and pending-activation runs leave the previous record intact.
- `-JsonLog` appends one record per run to `keyvault-cert-renewal-yyyyMMdd.jsonl`. Dated JSON and text archives older than 30 days are pruned at startup.

### Structured run records

JSON Lines, the success marker and the summary event share these additional fields:

| Field | Meaning |
| --- | --- |
| `KeyVaultName` | Explicit or discovered vault, null if not yet known. |
| `ErrorCategory`, `ErrorMessage` | Stable category and sanitised description based on the exit code, null on success. Use `Stage` and `RunId` to find local diagnostics. Incomplete rollback takes precedence over the triggering failure. |
| `Certificates` | One record per discovered hostname, not per port. Empty if discovery did not run. |
| `Certificates[].Hostname`, `Status` | Host and result, e.g. `Updated`, `Unchanged`, `WouldUpdate`, `PendingActivation`, `Skipped`, `Failed`, `RolledBack` or `RollbackIncomplete`. `NotChecked` or `Matched` can remain when processing stops early. |
| `Certificates[].ExpiresUtc`, `DaysRemaining` | Expiry of the selected **Key Vault** certificate in UTC and remaining days rounded up, or null when unavailable. This is not the expiry of a restored certificate after rollback. |
| `Certificates[].TlsVerified` | True only after live verification completes for the applicable bindings. False can mean the check was not requested, not completed or failed. Top-level `TlsVerified` counts successful binding checks. |

### Windows Application events

The script writes locally, without a workspace ID, ingestion credential or dependency on Azure CLI login for event delivery. **This does not configure Azure Monitor or send notifications.** The optional [cross-platform DCR and renewal workspace](../../infra/monitoring/README.md) collect all six IDs from the `KeyVaultCertRenewal` source in the Application log once Azure Monitor Agent is installed and the VM is associated with the rule.

| ID | Windows level | Meaning |
| --- | --- | --- |
| 1000 | Information | Run completed without warnings or skips |
| 1001 | Warning | Warnings, skipped hosts or pending activation |
| 1002 | Error | Failed run, except incomplete rollback |
| 1003 | Warning | Selected certificate expires in more than 7 and at most 14 days |
| 1004 | Error | Selected certificate expires within 7 days or is already expired |
| 1005 | Error | Incomplete rollback (exit 9); inspect the server before retrying |

Count only **1000, 1001, 1002 and 1005** as run summaries. Ignore `DryRun: true` for scheduled-run monitoring. A non-preview run can also emit one expiry event per affected hostname, including for an unchanged certificate. These events carry `Computer`, `Version`, `RunId`, `KeyVaultName` and a single `Certificate` object. They can recur on each run; a shared wildcard may generate events for multiple hostnames. Expiry events do not change the renewal exit code.

For summaries longer than 30,000 characters the Windows event retains the run fields and reports `CertificatesOmitted` with an empty `Certificates` array. Enable `-JsonLog` to retain the complete local record. Reporting failures warn without reversing a verified deployment or masking a renewal failure.

No manual registration is required. With `-EventLog`, the elevated script checks for `KeyVaultCertRenewal` at startup, including during a dry run. It creates the source in Application if missing and reuses it thereafter. If registration fails or the source belongs to another log, the script warns and skips event reporting for that run without changing the existing source or interrupting renewal. Without `-EventLog`, it does not check or create the source.

Preview reporting and inspect the latest record:

```powershell
.\Invoke-KeyVaultCertRenewal.ps1 -DryRun -JsonLog -EventLog
$daily = "C:\ProgramData\KeyVaultCertRenewal\keyvault-cert-renewal-$(Get-Date -Format yyyyMMdd).jsonl"
$run = Get-Content -LiteralPath $daily -Tail 1 | ConvertFrom-Json
$run.Certificates | Format-Table Hostname, Status, ExpiresUtc, DaysRemaining, TlsVerified
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'KeyVaultCertRenewal' } -MaxEvents 20 |
    Where-Object { $_.Properties[0].Value -like "*$($run.RunId)*" } |
    Select-Object TimeCreated, Id, LevelDisplayName, Message
```

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `TLS validation failed reaching <vault>.vault.azure.net` | Check private endpoint DNS, certificate trust and any TLS-inspecting proxy. |
| Repeated Key Vault timeouts | From the VM, check `Resolve-DnsName <vault>.vault.azure.net` and `Test-NetConnection <vault>.vault.azure.net -Port 443`. Verify the resolved address, effective routes, NSGs and firewall rules. A timeout is not a missing certificate. |
| `TLS algorithm mismatch` on `127.0.0.1` or `::1` | This is the local IIS probe, not Key Vault. Look for `TLS verified` after the TLS 1.2 retry. If it still fails, check Schannel events, enabled protocols and cipher suites, and the SNI binding. |
| `Access denied reading '<cert>'` | The identity lacks **get** on certificates/secrets, or the access policy targets a different identity. |
| `no certificate named '<cert>'` | No vault certificate matches that host name's dashed name. |
| `No binding with a host name found in IIS` | Every binding uses a blank or `*` host header. Add a host name in IIS Manager or via `New-WebBinding`. |
| `Binding for <host> on site ... reports thumbprint ...` | IIS readback differs from the expected certificate. Check the rollback result and the certificate actually served before retrying. |
| `IIS Central Certificate Store is enabled` | Supply `-CentralCertStorePassword`, the provider's private key password. |
| `Central Certificate Store path is not reachable` | The share is offline, or SYSTEM cannot reach it. A UNC store needs a provider account with access. |
| `not flagged for CCS and SNI` | IIS did not retain both required flags. Check the binding and rollback result. |
| `W3SVC is not running` | IIS is stopped. Certificates and bindings are set and apply on next start. |
