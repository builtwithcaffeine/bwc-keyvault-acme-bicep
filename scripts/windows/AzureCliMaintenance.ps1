# Loaded only by Invoke-KeyVaultCertRenewal.ps1 -MaintainAzureCli.
function Write-MaintenanceAudit {
  param([hashtable]$Audit, [int]$Id, [string]$Outcome)
  $Audit.EventId = $Id
  $Audit.Outcome = $Outcome
  $Audit.DurationMs = $script:runTimer.ElapsedMilliseconds
  $type = if ($Id -in 1105,1108) { 'Warning' } elseif ($Id -in 1100,1101,1102,1103,1200) { 'Information' } else { 'Error' }
  $record = $Audit.Clone()
  $record.Remove('FailureId')
  $json = $record | ConvertTo-Json -Compress
  Info $json
  Write-RenewalEvent -Message $json -Id $Id -Type $type
}

function Get-CliRelease {
  param([string]$Version)
  $path = if ($Version) { "tags/azure-cli-$Version" } else { 'latest' }
  $release = Invoke-RestMethod -Uri "https://api.github.com/repos/Azure/azure-cli/releases/$path" -TimeoutSec 30 -UseBasicParsing
  if ($release.draft -ne $false -or $release.prerelease -ne $false -or
      $release.tag_name -cnotmatch '\Aazure-cli-(\d+\.\d+\.\d+)\z' -or
      ($Version -and $release.tag_name -ne "azure-cli-$Version")) {
    throw 'Invalid stable Azure CLI release metadata.'
  }
  $release
}

function Save-CliMsi {
  param($Release, [string]$Directory, [hashtable]$Audit)
  $name = "$($Release.tag_name)-x64.msi"
  $asset = @($Release.assets | Where-Object name -CEQ $name)
  if ($asset.Count -ne 1) { throw "No unique x64 MSI for $name" }
  $path = Join-Path $Directory $name
  $url = "https://github.com/Azure/azure-cli/releases/download/$($Release.tag_name)/$name"
  Invoke-WebRequest -Uri $url -OutFile $path -TimeoutSec 300 -UseBasicParsing
  $Audit.FailureId = 1109
  $signature = Get-AuthenticodeSignature -FilePath $path
  if ($asset[0].digest -ne "sha256:$((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash)" -or
      $signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(^|,\s*)O=Microsoft Corporation(,|$)') {
    throw "MSI digest or Microsoft signature validation failed for $name"
  }
  $Audit.FailureId = 1108
  $path
}

function Get-CliProduct {
  param([string]$Version)
  Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' |
    Where-Object {
      $_.DisplayName -eq 'Microsoft Azure CLI (64-bit)' -and $_.DisplayVersion -eq $Version -and
      $_.Publisher -eq 'Microsoft Corporation' -and $_.WindowsInstaller -eq 1 -and
      $_.PSChildName -match '^\{[0-9a-f-]{36}\}$'
    } | Select-Object -ExpandProperty PSChildName
}

function Invoke-CliMsi {
  param([ValidateSet('/i','/x')][string]$Action, [string]$Package)
  $proc = Start-Process -FilePath "$env:SystemRoot\System32\msiexec.exe" `
    -ArgumentList @($Action, "`"$Package`"", '/qn', '/norestart') -Wait -PassThru
  try {
    if ($proc.ExitCode -notin 0,3010) { throw "Azure CLI MSI returned $($proc.ExitCode)" }
  } finally { $proc.Dispose() }
}

function Assert-CliHealth {
  param([hashtable]$Audit, [string]$CertificateName, [string]$Expected)
  $Audit.AuthenticationVerified = $false
  $Audit.KeyVaultAccessVerified = $false
  $Audit.FailureId = 1106
  $Audit.InstalledVersion = ''
  $version = Get-AzureCliVersion
  if ($version -notmatch '\A\d+\.\d+\.\d+\z') { throw 'Invalid Azure CLI version.' }
  $Audit.InstalledVersion = $version
  if ($Expected -and $version -ne $Expected) { throw 'Unexpected Azure CLI version.' }
  $Audit.FailureId = 1201
  Connect-AzureManagedIdentity -ClientId $ClientId
  $Audit.AuthenticationVerified = $true
  $Audit.FailureId = 1202
  $probe = Invoke-Az @('keyvault','certificate','show','--vault-name',$KeyVaultName,'--name',$CertificateName,'--query','id','-o','tsv')
  if (!$probe.Success -or !$probe.Text) {
    if ($probe.ExitCode -eq -1) { $Audit.FailureId = 1205 }
    throw 'Key Vault certificate metadata probe failed.'
  }
  $Audit.KeyVaultAccessVerified = $true
}

function Invoke-MachineCliUpgrade {
  param([hashtable]$Audit, [string]$Directory, [string]$CertificateName)
  $pending = Join-Path $LogDir 'cli-upgrade.pending'
  $blocked = Join-Path $LogDir 'cli-upgrade.failed'
  $Audit.FailureId = 1106
  if (Test-Path -LiteralPath $pending) { throw 'Unresolved CLI upgrade. Inspect the previous run before clearing cli-upgrade.pending.' }
  $Audit.FailureId = 1108
  if ($KeyVaultName -notmatch '^[a-zA-Z][a-zA-Z0-9-]{2,23}$' -or $CertificateName -notmatch '^[a-zA-Z0-9-]{1,127}$') {
    throw 'Configure KEY_VAULT_NAME and AZURE_CLI_PROBE_CERTIFICATE before scheduling maintenance.'
  }
  Assert-CliHealth -Audit $Audit -CertificateName $CertificateName
  $Audit.PreviousVersion = $Audit.InstalledVersion
  $Audit.FailureId = 1108
  Write-MaintenanceAudit -Audit $Audit -Id 1200 -Outcome 'PreflightPassed'
  $release = Get-CliRelease
  $target = $release.tag_name.Substring('azure-cli-'.Length)
  $Audit.TargetVersion = $target
  if ([version]$target -le [version]$Audit.PreviousVersion) {
    Write-MaintenanceAudit -Audit $Audit -Id 1100 -Outcome 'Compliant'
    return
  }
  if ((Test-Path -LiteralPath $blocked) -and (Get-Content -LiteralPath $blocked -Raw).Trim() -eq $target) {
    throw 'Previously failed version is quarantined.'
  }
  $launcher = (Get-Command az -CommandType Application | Select-Object -First 1).Source
  if ($launcher -ne "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin\az.cmd" -or
      @(Get-CliProduct $Audit.PreviousVersion).Count -ne 1) { throw 'Expected the machine-wide x64 Microsoft MSI installation.' }
  Write-MaintenanceAudit -Audit $Audit -Id 1101 -Outcome 'Available'
  $previous = Save-CliMsi -Release (Get-CliRelease $Audit.PreviousVersion) -Directory $Directory -Audit $Audit
  $next = Save-CliMsi -Release $release -Directory $Directory -Audit $Audit
  Assert-RenewalBudget -RequiredSeconds 900
  Set-Content -LiteralPath $pending -Value $target
  $Audit.FailureId = 1106
  Write-MaintenanceAudit -Audit $Audit -Id 1102 -Outcome 'Started'
  $failureEvent = 1104
  try {
    Invoke-CliMsi /i $next
    $failureEvent = 1107
    Assert-CliHealth -Audit $Audit -CertificateName $CertificateName -Expected $target
  } catch {
    try { Write-MaintenanceAudit -Audit $Audit -Id $failureEvent -Outcome 'UpgradeFailed' }
    catch { Write-Warning 'Could not audit the failure; proceeding with recovery.' }
    $Audit.Rollback = 'Incomplete'
    $Audit.FailureId = 1106
    $products = @(Get-CliProduct $target)
    if ($products.Count -gt 1) { throw 'Ambiguous MSI identity. Manual recovery required.' }
    if ($products.Count -eq 1) { Invoke-CliMsi /x $products[0] }
    if (!(Get-CliProduct $Audit.PreviousVersion)) { Invoke-CliMsi /i $previous }
    try { Assert-CliHealth -Audit $Audit -CertificateName $CertificateName -Expected $Audit.PreviousVersion }
    catch { $Audit.FailureId = 1106; throw }
    $Audit.Rollback = 'Completed'
    Move-Item -LiteralPath $pending -Destination $blocked -Force
    $Audit.FailureId = 1105
    throw 'Upgrade failed. The previous CLI, identity and Key Vault access were verified.'
  }
  $Audit.FailureId = 1106
  Remove-Item -LiteralPath $pending
  $Audit.FailureId = 1108
  Write-MaintenanceAudit -Audit $Audit -Id 1103 -Outcome 'Upgraded'
}

function Invoke-AzureCliMaintenance {
  param([string]$CertificateName)
  $script:runTimer = [Diagnostics.Stopwatch]::StartNew()
  $script:report = $null
  $audit = @{
    Operation = 'AzureCliUpgrade'; RunId = [guid]::NewGuid().ToString('N')
    Computer = $env:COMPUTERNAME; Rollback = 'Not required'; FailureId = 1108
  }
  $mutex = [Threading.Mutex]::new($false, 'Global\KeyVaultCertRenewal')
  $owned = $false
  $directory = $null
  $protocol = [Net.ServicePointManager]::SecurityProtocol
  try {
    try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (!$owned) { throw 'Renewal lock busy; maintenance deferred.' }
    if (!(Get-RenewalEventLog)) { Register-RenewalEventSource }
    if ((Get-RenewalEventLog) -ne 'Application') { throw 'Renewal event source unavailable.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $null = New-Item -ItemType Directory -Path $LogDir -Force
    Initialize-RenewalLog
    $directory = Join-Path $LogDir "cli-$($audit.RunId)"
    $null = New-Item -ItemType Directory -Path $directory
    Invoke-MachineCliUpgrade -Audit $audit -Directory $directory -CertificateName $CertificateName
  } catch {
    $reason = $_
    $outcome = if ($audit.FailureId -eq 1105) { 'Recovered' } else { 'Failed' }
    try { Write-MaintenanceAudit -Audit $audit -Id $audit.FailureId -Outcome $outcome }
    catch { Write-Warning "Maintenance audit delivery failed (event $($audit.FailureId))." }
    throw $reason
  } finally {
    [Net.ServicePointManager]::SecurityProtocol = $protocol
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
    if ($directory -and (Test-Path -LiteralPath $directory) -and $audit.Rollback -ne 'Incomplete') {
      Remove-Item -LiteralPath $directory -Recurse -Force
    }
  }
}
