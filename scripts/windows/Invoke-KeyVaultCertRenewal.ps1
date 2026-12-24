<#
.SYNOPSIS
    Renews IIS TLS certificates from Azure Key Vault using the VM's managed identity.

.DESCRIPTION
    Collects the host names bound in IIS, looks up a matching certificate for each in
    Key Vault, and installs any that have changed. The PFX is never written to disk in
    the clear - it is imported straight from memory into the LocalMachine store, or
    re-encrypted in memory before being written to the Central Certificate Store.

.PARAMETER KeyVaultName
    Skips vault auto-detection.

.PARAMETER WildcardCertificateName
    Optional Key Vault certificate name used when an exact hostname certificate is
    not found. The certificate SAN must cover the hostname.

.PARAMETER ClientId
    Client ID of a user-assigned managed identity to authenticate with.

.PARAMETER CentralCertStorePassword
    The IIS Central Certificate Store private key password. Required only when CCS is
    enabled, because every PFX in the store share is encrypted with it.

.PARAMETER NoBindingCreate
    Deprecated compatibility switch. HTTP-only hosts are always skipped; HTTPS
    bindings are updated in place and the script never creates bindings.

.PARAMETER RestartIis
    Run iisreset after applying. Not normally needed - binding changes take effect
    immediately - but available for sites that cache certificates in-process.

.PARAMETER MaintainAzureCli
  Run the separate machine-wide Azure CLI maintenance job instead of renewing certificates.
.PARAMETER ProbeCertificateName
  Existing Key Vault certificate name for maintenance access checks (AZURE_CLI_PROBE_CERTIFICATE).
.PARAMETER DryRun
    Report what would change without installing or binding anything.

.PARAMETER AzureCliTimeoutSeconds
    Maximum duration of each Azure CLI process.
.PARAMETER AzureCliMaxAttempts
    Maximum attempts for transient Key Vault read failures.
.PARAMETER RetryDelaySeconds
    Initial delay between attempts, doubled on each retry.
.PARAMETER TlsVerificationTimeoutSeconds
    Time allowed per binding for the expected certificate to be served.
.PARAMETER VerifyExistingCertificates
    Also check live TLS for already-current bindings before making changes.
.PARAMETER ExecutionTimeoutMinutes
    Cooperative run budget including time reserved for rollback.
.PARAMETER CleanupOldCertificates
    Opt in to pruning expired, unbound machine certificates marked by this script.
.PARAMETER CertificateRetentionDays
    Minimum number of days to retain managed certificates after expiry.
.PARAMETER JsonLog
    Append one structured run summary to the daily JSON Lines log.
.PARAMETER EventLog
    Write the run summary and non-preview expiry alerts to the Windows Application
    log. The KeyVaultCertRenewal source is registered automatically on first use.
.PARAMETER UseExitCodes
    Return a stage-specific process exit code instead of rethrowing a failure.
.PARAMETER MaintainAzureCli
    Run the separate machine-wide Azure CLI maintenance workflow instead of IIS renewal.
.PARAMETER ProbeCertificateName
    Key Vault certificate name used for read-only maintenance checks.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
  [string]$KeyVaultName = $env:KEY_VAULT_NAME,
  [ValidatePattern('^[A-Za-z0-9-]{1,50}$')]
  [string]$WildcardCertificateName,
  [string]$ClientId = $env:AZURE_CLIENT_ID,
  [System.Security.SecureString]$CentralCertStorePassword,
  [switch]$NoBindingCreate,
  [switch]$RestartIis,
  [ValidateRange(1, 600)][int]$AzureCliTimeoutSeconds = 30,
  [ValidateRange(1, 5)][int]$AzureCliMaxAttempts = 3,
  [ValidateRange(1, 60)][int]$RetryDelaySeconds = 5,
  [ValidateRange(1, 300)][int]$TlsVerificationTimeoutSeconds = 30,
  [switch]$VerifyExistingCertificates,
  [ValidateRange(3, 55)][int]$ExecutionTimeoutMinutes = 55,
  [switch]$CleanupOldCertificates,
  [ValidateRange(1, 3650)][int]$CertificateRetentionDays = 30,
  [switch]$JsonLog,
  [switch]$EventLog,
  [switch]$MaintainAzureCli,
  [string]$ProbeCertificateName = $env:AZURE_CLI_PROBE_CERTIFICATE,
  [switch]$UseExitCodes,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
# Native commands (az, iisreset) signal failure via exit code, not stderr - checked
# explicitly throughout this script, so don't let a non-zero exit code also throw a
# terminating error (PowerShell 7.3+ default behavior).
$PSNativeCommandUseErrorActionPreference = $false

# Prevent overlapping runs (e.g. a slow run still executing when the scheduled task fires again)
function Close-RenewalRun {
  param([Threading.Mutex]$Mutex, [bool]$Acquired, [hashtable]$Buffers)
  try {
    Clear-PfxBuffer $Buffers
  } finally {
    try {
      if ($Acquired) { $Mutex.ReleaseMutex() }
    } finally {
      $Mutex.Dispose()
    }
  }
}

function Clear-PfxBuffer {
  param([hashtable]$Buffers)
  foreach ($bytes in $Buffers.Values) {
    [Array]::Clear($bytes, 0, $bytes.Length)
  }
  $Buffers.Clear()
}

# ---- Logging helpers --------------------------------------------------------

function Write-Emit {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Colour and stage spacing are console-only; the log stays plain text.')]
  [CmdletBinding()]
  param(
    [string]$Tag,
    [string]$Text,
    [ConsoleColor]$Color,
    [string]$ConsoleText = $Text
  )
  $now = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
  $prefix = if ($script:report) { "$now [$($script:report.RunId)]" } else { $now }
  $line = '{0} {1,-3} {2}' -f $prefix, $Tag, $Text
  try {
    if (!$script:report -or $script:logReady) {
      Add-Content -LiteralPath $LogFile -Value $line -ErrorAction Stop
    }
  } catch {
    if (-not $script:LogWriteFailureReported) {
      $script:LogWriteFailureReported = $true
      Write-Warning "Could not write to log '$LogFile'; continuing with console output only: $($_.Exception.Message)"
    }
  }
  if ($Tag -eq '==>') { Write-Host '' }
  Write-Host ('{0} {1,-3} {2}' -f $now, $Tag, $ConsoleText) -ForegroundColor $Color
}

function Step {
  param([string]$Message, [int]$FailureCode = 1)
  if ($script:report) {
    $elapsed = $script:runTimer.ElapsedMilliseconds
    $script:report.StageMilliseconds[$script:report.Stage] = $elapsed - $script:stageStart
    $script:stageStart = $elapsed
    $script:report.Stage = $Message
    $script:report.ExitCode = $FailureCode
  }
  Write-Emit -Tag '==>' -Text $Message -Color Cyan
}
function Info { param($Message) Write-Emit -Tag '' -Text $Message -Color Gray }
function Detail { param($Message) Write-Emit -Tag '' -Text "  $Message" -Color DarkGray }
function Success { param($Message) Write-Emit -Tag 'OK' -Text $Message -Color Green }
function Warn {
  param($Message)
  if ($script:report) { $script:report.Warnings++ }
  Write-Emit -Tag '!!' -Text $Message -Color Yellow
}
function Fail { param($Message) Write-Emit -Tag 'XX' -Text $Message -Color Red; throw $Message }

# Runs a native command without letting stderr output become a terminating
# error under $ErrorActionPreference = 'Stop' - checks $LASTEXITCODE explicitly.
function Invoke-Native {
  param(
    [Parameter(Mandatory)][string]$FilePath,
    [Parameter(Mandatory)][string[]]$ArgumentList
  )
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    # Native stderr is represented as ErrorRecord objects in both supported
    # PowerShell hosts; classify after capturing both streams in memory.
    $capturedLines = & $FilePath @ArgumentList 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prevEap
  }
  $stdoutArr = @($capturedLines | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } |
    ForEach-Object { "$_" })
  $stderrArr = @($capturedLines | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } |
    ForEach-Object { $_.ToString() })
  [PSCustomObject]@{
    Output   = $stdoutArr
    Text     = ($stdoutArr -join "`n").Trim()
    Error    = ($stderrArr -join ' ').Trim()
    ExitCode = $exitCode
    Success  = ($exitCode -eq 0)
  }
}

function Assert-RenewalBudget {
  param([int]$RequiredSeconds = 0)
  if ($script:runTimer.Elapsed.TotalSeconds + $RequiredSeconds -ge $script:runLimitSeconds) {
    if ($script:report) { $script:report.ExitCode = 10 }
    throw "Renewal deadline reached or insufficient time remaining for the next operation and recovery ($RequiredSeconds seconds required)."
  }
}

function Invoke-AzProcess {
  param([Parameter(Mandatory)][string[]]$ArgumentList)
  $launcher = (Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
  Invoke-CliLauncher -Launcher $launcher -ArgumentList $ArgumentList -TimeoutSeconds $script:cliTimeout
}

function Invoke-CliLauncher {
  param([string]$Launcher, [string[]]$ArgumentList, [int]$TimeoutSeconds)
  # az.cmd runs through cmd.exe. Only pass the simple, single-token CLI arguments used here.
  foreach ($argument in $ArgumentList) {
    if ($argument -notmatch '\A[a-zA-Z0-9_.\[\]-]+\z') { throw 'Unsupported Azure CLI argument format.' }
  }
  $process = [Diagnostics.Process]::new()
  $clock = $null
  try {
    $start = $process.StartInfo
    $start.UseShellExecute = $false
    $start.EnvironmentVariables['AZURE_AUTO_UPGRADE_ENABLE'] = 'false'
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.FileName = $launcher
    $start.Arguments = $ArgumentList -join ' '
    if ($launcher -match '\.(cmd|bat)$') {
      $start.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
      $start.Arguments = '/d /s /c ""{0}" {1}"' -f $launcher, $start.Arguments
    }
    $null = $process.Start()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $limit = $TimeoutSeconds * 1000
    while (!$process.WaitForExit([int][Math]::Min(10000L, [Math]::Max(0L, $limit - $clock.ElapsedMilliseconds)))) {
      if ($clock.ElapsedMilliseconds -ge $limit) {
        return @{ Success = $false; ExitCode = -1; Error = "Azure CLI timed out after $TimeoutSeconds seconds" }
      }
      Detail "Waiting for Azure CLI ($([int]$clock.Elapsed.TotalSeconds)s of ${TimeoutSeconds}s)"
    }
    $text = $stdout.GetAwaiter().GetResult().Trim()
    [PSCustomObject]@{
      Success = $process.ExitCode -eq 0
      ExitCode = $process.ExitCode
      Text = $text
      Output = $text -split '\r?\n'
      Error = $stderr.GetAwaiter().GetResult().Trim()
    }
  } finally {
    try {
      if ($clock -and !$process.HasExited) {
        if ($PSVersionTable.PSVersion.Major -ge 7) {
          $process.Kill($true)
        } else {
          # Windows PowerShell lacks Kill(entireProcessTree); az.cmd starts a Python child.
          try {
            foreach ($child in Get-CimInstance Win32_Process -Filter "ParentProcessId=$($process.Id)" -ErrorAction Stop) {
              if (!$process.HasExited) { Stop-Process -Id $child.ProcessId -Force -ErrorAction Stop }
            }
          } finally {
            if (!$process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction Stop }
          }
        }
        if (!$process.WaitForExit(5000)) { throw 'Azure CLI did not exit after termination.' }
      }
    } finally { $process.Dispose() }
  }
}

function Invoke-Az {
  param([Parameter(Mandatory)][string[]]$ArgumentList)
  if ($ArgumentList[0] -ne 'keyvault') {
    Assert-RenewalBudget -RequiredSeconds $script:cliTimeout
    return Invoke-AzProcess $ArgumentList
  }
  $operation = $ArgumentList[1]
  $label = if ($operation -eq 'list') { 'vault discovery' } else {
    "$operation '$($ArgumentList[[array]::IndexOf($ArgumentList, '--name') + 1])'"
  }
  $delay = $script:retryDelay
  for ($attempt = 1; $attempt -le $script:cliAttempts; $attempt++) {
    Assert-RenewalBudget -RequiredSeconds $script:cliTimeout
    Detail "Reading $label (attempt $attempt/$script:cliAttempts, timeout ${script:cliTimeout}s)"
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-AzProcess $ArgumentList
    $elapsed = $timer.ElapsedMilliseconds
    if ($result.Success) {
      Detail "Retrieved $label in $elapsed ms"
      return $result
    }
    $reason = $result.Error
    $emptyError = [string]::IsNullOrWhiteSpace($reason)
    $transient = $emptyError -or $reason -match 'timed out|timeout|connection reset|temporarily unavailable|temporary failure in name resolution|TooManyRequests|ServiceUnavailable|BadGateway|GatewayTimeout|\b(429|500|502|503|504)\b'
    if ($reason -match 'CertificateNotFound|Forbidden|AccessDenied|not authorized|does not have|CERTIFICATE_VERIFY_FAILED|SSLError|certificate verify failed') {
      $transient = $false
    }
    if ($operation -eq 'secret') {
      $reason = if ($result.ExitCode -eq -1) { 'Azure CLI timed out' } else { 'secret diagnostics withheld' }
    } elseif ($emptyError) { $reason = 'Azure CLI returned no stderr' }
    $result.Error = "attempt $attempt/$script:cliAttempts, CLI exit $($result.ExitCode), $elapsed ms: $reason"
    if (!$transient -or $attempt -eq $script:cliAttempts) { return $result }
    Warn "Failed to read $label ($($result.Error)); retrying in $delay seconds"
    Assert-RenewalBudget -RequiredSeconds ($delay + $script:cliTimeout)
    Start-Sleep -Seconds $delay
    $delay *= 2
  }
}

function Get-AzureCliVersion {
  # Windows PowerShell 5.1 strips the quotes required by JMESPath for azure-cli.
  $result = Invoke-Az @('version', '-o', 'json')
  if (!$result.Success) {
    $reason = if ($result.Error) { $result.Error } else { 'Azure CLI returned no stderr' }
    Fail "Azure CLI version check failed (exit $($result.ExitCode)): $reason"
  }
  $version = ($result.Text | ConvertFrom-Json -ErrorAction Stop).'azure-cli'
  if ([string]::IsNullOrWhiteSpace($version)) { Fail 'Azure CLI version response is missing azure-cli.' }
  $version
}

function Connect-AzureManagedIdentity {
  param([string]$ClientId)

  if ($ClientId) {
    # Older CLI releases rejected --client-id. Do not hide identity or transport failures.
    $login = Invoke-Az @('login', '--identity', '--client-id', $ClientId)
    if (!$login.Success -and $login.Error -match '(?:unrecognized arguments?|unknown option|no such option):?\s+--client-id\b') {
      $login = Invoke-Az @('login', '--identity', '--username', $ClientId)
    }
    if (-not $login.Success) { Fail "az login --identity for $ClientId failed: $($login.Error)" }
    Info "Using user-assigned identity: $ClientId"
  } else {
    # Never trust a cached CLI account; it may be a user identity rather than this VM.
    $login = Invoke-Az @('login', '--identity')
    if (-not $login.Success) { Fail "az login --identity failed: $($login.Error)" }
    Info 'Using system-assigned identity'
  }
}

function ConvertTo-PlainText {
  param([System.Security.SecureString]$Secure)
  if (-not $Secure) { return '' }
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
  try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# Reads a PFX purely to compare thumbprints - the key is never persisted
function Get-PfxThumbprint {
  param([string]$Path, [System.Security.SecureString]$SecurePassword)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  $password = ConvertTo-PlainText $SecurePassword
  $cert = $null
  try {
    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $Path, $password, $flags
    if ($cert.HasPrivateKey) { $cert.Thumbprint } else { '' }
  } catch {
    return ''
  } finally {
    if ($cert) { $cert.Dispose() }
    $password = $null
  }
}

function Assert-TlsLeaf {
  param([System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)

  $rsa = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate)
  $ec = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($Certificate)
  try {
    if (-not (($rsa -and $rsa.KeySize -ge 2048) -or ($ec -and $ec.KeySize -ge 256))) {
      throw 'TLS certificate requires RSA >= 2048 bits or ECDSA >= 256 bits'
    }
    foreach ($extension in $Certificate.Extensions) {
      switch ($extension.Oid.Value) {
        '2.5.29.19' {
          if ($extension.CertificateAuthority) { throw 'TLS leaf must not be a CA certificate' }
        }
        '2.5.29.37' {
          if ($extension.EnhancedKeyUsages.Value -notcontains '1.3.6.1.5.5.7.3.1') {
            throw 'Certificate EKU does not permit Server Authentication'
          }
        }
        '2.5.29.15' {
          $allowed = [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature
          if ($rsa) { $allowed = $allowed -bor [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyEncipherment }
          if (-not ($extension.KeyUsages -band $allowed)) { throw 'Certificate key usage does not permit TLS' }
        }
      }
    }
  } finally {
    if ($rsa) { $rsa.Dispose() }
    if ($ec) { $ec.Dispose() }
  }
}

function Get-RenewalChain {
  [System.Security.Cryptography.X509Certificates.X509Chain]::new($true)
}

function Assert-RenewalPfx {
  param(
    [Parameter(Mandatory)][byte[]]$PfxData,
    [Parameter(Mandatory)][string]$ExpectedThumbprint
  )

  $collection = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
  try {
    try {
      $collection.Import($PfxData, $null, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    } catch {
      throw "Could not import PFX for $ExpectedThumbprint"
    }
    $leaves = @($collection | Where-Object { $_.HasPrivateKey })
    if (!$leaves.Count) { throw 'PFX contains no private key' }
    if ($leaves.Count -ne 1 -or $leaves[0].Thumbprint -ne $ExpectedThumbprint) {
      throw 'PFX does not match Key Vault: require exactly one expected private-key certificate'
    }
    $chain = Get-RenewalChain
    try {
      $chain.ChainPolicy.ExtraStore.AddRange($collection)
      $chain.ChainPolicy.UrlRetrievalTimeout = [TimeSpan]::FromSeconds(10)
      $null = $chain.ChainPolicy.ApplicationPolicy.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
      if (!$chain.Build($leaves[0])) {
        throw "TLS certificate chain validation failed for ${ExpectedThumbprint}: $($chain.ChainStatus.Status -join ', ')"
      }
      $path = @($chain.ChainElements | ForEach-Object { $_.Certificate.Thumbprint })
      foreach ($item in $collection) {
        if ($path -notcontains $item.Thumbprint) { throw "PFX contains a certificate outside the validated chain: $($item.Thumbprint)" }
      }
    } finally {
      $chain.Dispose()
    }
  } finally {
    foreach ($certificate in $collection) {
      $certificate.Dispose()
    }
  }
}

# IIS binding.certificateHash can be either byte[] or an already formatted string,
# depending on provider/cmdlet path. Normalize both into uppercase hex with no dashes.
function Get-BindingThumbprint {
  param($CertificateHash)

  if ($null -eq $CertificateHash) { return '' }
  Write-Verbose "Normalizing IIS certificateHash value of runtime type '$($CertificateHash.GetType().FullName)'"

  if ($CertificateHash -is [byte[]]) {
    return [BitConverter]::ToString($CertificateHash).Replace('-', '')
  }

  if ($CertificateHash -is [string]) {
    return ($CertificateHash -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
  }

  try {
    return [BitConverter]::ToString([byte[]]$CertificateHash).Replace('-', '')
  } catch {
    return ''
  }
}

function Read-DerLength {
  param(
    [Parameter(Mandatory)][byte[]]$Data,
    [Parameter(Mandatory)][int]$Offset
  )

  if ($Offset -ge $Data.Length) { throw 'Unexpected end of DER data while reading length' }
  $first = [int]$Data[$Offset]
  $Offset++
  if ($first -lt 0x80) {
    return [PSCustomObject]@{ Length = $first; NextOffset = $Offset }
  }

  $lengthBytes = $first -band 0x7F
  if ($lengthBytes -eq 0 -or $lengthBytes -gt 4 -or ($Offset + $lengthBytes) -gt $Data.Length) {
    throw 'Invalid DER length encoding'
  }

  $length = 0
  for ($i = 0; $i -lt $lengthBytes; $i++) {
    $length = ($length -shl 8) -bor [int]$Data[$Offset]
    $Offset++
  }
  if ($length -gt $Data.Length) { throw 'DER length exceeds the encoded data size' }
  [PSCustomObject]@{ Length = $length; NextOffset = $Offset }
}

function Get-CertificateDnsName {
  param(
    [Parameter(Mandatory)]
    [System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
  )

  $san = $Certificate.Extensions |
  Where-Object { $_.Oid.Value -eq '2.5.29.17' } |
  Select-Object -First 1
  if (-not $san) { return @() }

  Get-DnsNamesFromSanData -Data ([byte[]]$san.RawData)
}

function Get-DnsNamesFromSanData {
  param([Parameter(Mandatory)][byte[]]$Data)

  if ($Data.Length -lt 2 -or $Data[0] -ne 0x30) {
    throw 'Malformed Subject Alternative Name data'
  }

  $sequence = Read-DerLength -Data $Data -Offset 1
  $offset = $sequence.NextOffset
  $end = $offset + $sequence.Length
  if ($end -ne $Data.Length) {
    throw 'Malformed Subject Alternative Name length'
  }

  $dnsNames = @()
  while ($offset -lt $end) {
    $tag = [int]$Data[$offset]
    $offset++
    $item = Read-DerLength -Data $Data -Offset $offset
    $offset = $item.NextOffset
    if (($offset + $item.Length) -gt $end) {
      throw 'Truncated Subject Alternative Name data'
    }

    if ($tag -eq 0x82 -and $item.Length -gt 0) {
      $dnsNames += [Text.Encoding]::ASCII.GetString($Data, $offset, $item.Length)
    }
    $offset += $item.Length
  }
  $dnsNames
}

function Test-CertificateCoversHost {
  param(
    [Parameter(Mandatory)][string[]]$DnsNames,
    [Parameter(Mandatory)][string]$HostName
  )

  $hostToCheck = $HostName.TrimEnd('.')
  foreach ($dnsName in $DnsNames) {
    $nameToCheck = $dnsName.TrimEnd('.')
    if ([string]::Equals($nameToCheck, $hostToCheck, [StringComparison]::OrdinalIgnoreCase)) {
      return $true
    }
    if ($nameToCheck.StartsWith('*.', [StringComparison]::OrdinalIgnoreCase)) {
      $suffix = $nameToCheck.Substring(1)
      if ($hostToCheck.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) {
        $leftmostLabel = $hostToCheck.Substring(0, $hostToCheck.Length - $suffix.Length)
        if ($leftmostLabel.Length -gt 0 -and $leftmostLabel.IndexOf('.') -lt 0) {
          return $true
        }
      }
    }
  }
  return $false
}

function Get-MachineStore {
  param([ValidateSet('My', 'CA')][string]$Name)
  [System.Security.Cryptography.X509Certificates.X509Store]::new($Name, 'LocalMachine')
}

function Import-MachinePfx {
  param([System.Security.Cryptography.X509Certificates.X509Certificate2Collection]$Collection, [byte[]]$Data)
  $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::MachineKeySet -bor
  [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet
  $Collection.Import($Data, [string]::Empty, $flags)
}

function Get-PersistedPath {
  [Environment]::GetEnvironmentVariable('Path', 'Machine')
  [Environment]::GetEnvironmentVariable('Path', 'User')
}

function Get-RefreshedPath {
  # A parent shell opened before MSI installation still passes its old PATH to each child.
  $entries = @($env:Path -split ';')
  foreach ($entry in ((Get-PersistedPath) -split ';')) {
    if ($entry -and $entry -notin $entries) { $entries += $entry }
  }
  $entries -join ';'
}

function Initialize-RenewalLog {
  # ---- Ensuring log rotation --------------------------------------------------

  # ProgramData is readable by any authenticated user by default, and the log names
  # every host and vault this machine touches
  $acl = Invoke-Native -FilePath 'icacls' -ArgumentList @($LogDir, '/inheritance:r', '/grant:r', 'SYSTEM:(OI)(CI)F', 'BUILTIN\Administrators:(OI)(CI)F')
  if (-not $acl.Success) { throw 'Could not restrict log and backup directory permissions.' }
  $script:logReady = $true

  if ((Test-Path $LogFile) -and ((Get-Item $LogFile).LastWriteTime.Date -ne (Get-Date).Date)) {
    $archiveName = 'keyvault-cert-renewal-{0:yyyyMMdd}.log' -f (Get-Item $LogFile).LastWriteTime
    try {
      Rename-Item -LiteralPath $LogFile -NewName $archiveName -ErrorAction Stop
    } catch {
      Warn "Could not archive the previous log file: $($_.Exception.Message)"
    }
  }

  try {
    $expiredLogs = Get-ChildItem -LiteralPath $LogDir -File -Filter 'keyvault-cert-renewal-*' -ErrorAction Stop |
      Where-Object { $_.Name -match '^keyvault-cert-renewal-\d{8}\.(log|jsonl)$' -and $_.LastWriteTime -lt (Get-Date).AddDays(-30) }
    foreach ($expiredLog in $expiredLogs) {
      try {
        Remove-Item -LiteralPath $expiredLog.FullName -Force -ErrorAction Stop
      } catch {
        Warn "Could not remove expired log '$($expiredLog.FullName)': $($_.Exception.Message)"
      }
    }
  } catch {
    Warn "Could not enumerate expired log files: $($_.Exception.Message)"
  }

  Info "Key Vault certificate renewal v$script:renewalVersion on $env:COMPUTERNAME"
  Success "Log rotation configured: $LogDir (30 days)"

}

function Invoke-AzureCliInstaller {
  $installer = Join-Path $LogDir "AzureCLI-$([guid]::NewGuid()).msi"
  $proc = $null
  try {
    Invoke-WebRequest -Uri 'https://aka.ms/installazurecliwindows' -OutFile $installer -UseBasicParsing -TimeoutSec 120
    $signature = Get-AuthenticodeSignature -FilePath $installer
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(^|,\s*)O=Microsoft Corporation(,|$)') {
      Fail "Azure CLI installer failed signature verification (status: $($signature.Status)); refusing to run it"
    }
    $msiLog = Join-Path $LogDir 'AzureCLI-install.log'
    $proc = Start-Process msiexec.exe -ArgumentList @('/I', "`"$installer`"", '/quiet', '/norestart', '/L*V', "`"$msiLog`"") -Wait -PassThru
    if ($proc.ExitCode -ne 0) {
      Fail "Azure CLI install failed with exit code $($proc.ExitCode). See $msiLog for details."
    }
  } finally {
    if ($proc) { $proc.Dispose() }
    try {
      if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer -Force -ErrorAction Stop }
    } catch {
      Warn "Could not remove Azure CLI installer '$installer': $($_.Exception.Message)"
    }
  }
}

function Initialize-RenewalHost {
  param([string]$ClientId)
  Initialize-RenewalLog
  Step 'Checking Azure CLI' -FailureCode 2
  if ($script:report) { $script:report.CliUnavailable = $true }
  if (-not (Get-Command az -CommandType Application -ErrorAction SilentlyContinue)) {
    Detail 'Azure CLI not on the current PATH; refreshing from machine and user settings'
    $env:Path = Get-RefreshedPath
    if (-not (Get-Command az -CommandType Application -ErrorAction SilentlyContinue)) {
      Warn 'Azure CLI not found after PATH refresh, installing...'
      Invoke-AzureCliInstaller
      $env:Path = Get-RefreshedPath
      if (-not (Get-Command az -CommandType Application -ErrorAction SilentlyContinue)) {
        Fail 'Azure CLI installation could not be verified. Install manually and re-run.'
      }
    }
  }
  $azVersion = Get-AzureCliVersion
  if ($script:report) {
    $script:report.CliUnavailable = $false
    $script:report.AzureCliVersion = $azVersion
  }
  Success "Azure CLI Installed: $azVersion"

  # ---- Authenticating to Azure ------------------------------------------------

  Step 'Authenticating to Azure' -FailureCode 3
  Connect-AzureManagedIdentity -ClientId $ClientId
  Success 'Authenticated to Azure'

  # ---- Detecting web server ---------------------------------------------------

  Step 'Detecting web server' -FailureCode 2
  if (-not (Get-Service -Name W3SVC -ErrorAction SilentlyContinue)) {
    Fail 'IIS (W3SVC) is not installed on this host'
  }
  $w3svc = Get-Service -Name W3SVC
  Success "Detected web server: IIS (W3SVC $($w3svc.Status))"
  return $w3svc.Status
}

function Get-ServedThumbprint {
  param([string]$Address, [int]$Port, [string]$DnsName, [int]$TimeoutMs, [switch]$UseTls12)
  $ip = [Net.IPAddress]::Parse($Address)
  $client = [Net.Sockets.TcpClient]::new($ip.AddressFamily)
  $clock = [Diagnostics.Stopwatch]::StartNew()
  try {
    if (!$client.ConnectAsync($ip, $Port).Wait($TimeoutMs)) { throw "TCP connect timed out at ${Address}:$Port" }
    $tls = [Net.Security.SslStream]::new($client.GetStream(), $false)
    try {
      # The target name drives both SNI and platform certificate validation.
      $remaining = [int][Math]::Max(1L, $TimeoutMs - $clock.ElapsedMilliseconds)
      $handshake = if ($UseTls12) {
        $tls.AuthenticateAsClientAsync($DnsName, $null, [Security.Authentication.SslProtocols]::Tls12, $false)
      } else {
        $tls.AuthenticateAsClientAsync($DnsName)
      }
      if (!$handshake.Wait($remaining)) { throw "TLS handshake timed out for $DnsName" }
      $tls.RemoteCertificate.GetCertHashString()
    } finally { $tls.Dispose() }
  } finally { $client.Dispose() }
}

function Assert-ServedCertificate {
  param($Binding, [string]$Expected)
  if ($Binding.BindingInformation -notmatch '^(.+):(\d+):[^:]+$') { throw "Invalid HTTPS binding: $($Binding.BindingInformation)" }
  $address = $Matches[1].Trim('[', ']')
  $port = [int]$Matches[2]
  if ($address -in '*', '0.0.0.0') { $address = '127.0.0.1' }
  if ($address -eq '::') { $address = '::1' }
  $label = "$($Binding.HostName):$port ($address)"
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $budget = $script:tlsTimeout * 1000
  $useTls12 = $false
  do {
    try {
      $remaining = [int][Math]::Max(1L, $budget - $clock.ElapsedMilliseconds)
      $actual = Get-ServedThumbprint -Address $address -Port $port -DnsName $Binding.HostName -TimeoutMs $remaining -UseTls12:$useTls12
      if ($actual -eq $Expected) {
        Success "TLS verified: $label $actual"
        return
      }
      $reason = "served '$actual'"
    } catch {
      $cause = $_.Exception.GetBaseException()
      $reason = $cause.Message
      # SEC_E_ALGORITHM_MISMATCH: Windows PowerShell can inherit legacy .NET protocol defaults.
      if (!$useTls12 -and $cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 0x80090331) {
        $useTls12 = $true
        Detail "TLS algorithm mismatch on $label; retrying with TLS 1.2"
        continue
      }
    }
    $remaining = $budget - $clock.ElapsedMilliseconds
    if ($remaining -gt 0) {
      Detail "Waiting for TLS on ${label}: $reason"
      Start-Sleep -Milliseconds ([int][Math]::Min(2000L, $remaining))
    }
  } while ($clock.ElapsedMilliseconds -lt $budget)
  throw "TLS verification failed for ${label}: $reason, expected '$Expected'"
}

function Set-RenewalOwnership {
  [CmdletBinding(SupportsShouldProcess)]
  param([hashtable]$Matched, [string[]]$Imported = @())
  $store = Get-MachineStore 'My'
  try {
    $store.Open('ReadWrite')
    foreach ($cert in $store.Certificates) {
      if ($cert.Thumbprint -notin $Matched.Values.Thumbprint) { continue }
      $marker = Join-Path $LogDir "managed-$($cert.Thumbprint).txt"
      if ($cert.FriendlyName) {
        if ($cert.FriendlyName -ne "KeyVaultCertRenewal:$($cert.Thumbprint)" -and
            (![IO.File]::Exists($marker) -or [IO.File]::ReadAllText($marker) -ne $cert.FriendlyName)) { continue }
      } elseif ($cert.Thumbprint -notin $Imported) { continue }
      if (!$PSCmdlet.ShouldProcess($cert.Thumbprint, 'Record ownership and clear managed label')) { continue }
      [IO.File]::WriteAllText($marker, $cert.Thumbprint)
      if ($cert.FriendlyName) { $cert.FriendlyName = '' }
    }
  } catch {
    Warn "Could not record certificate ownership or clear the managed label: $($_.Exception.Message)"
  } finally { $store.Close() }
}

function Remove-ExpiredRenewalCertificate {
  [CmdletBinding(SupportsShouldProcess)]
  param([int]$RetentionDays)
  $bound = @(Get-WebBinding -Protocol https -ErrorAction Stop | ForEach-Object { Get-BindingThumbprint $_.certificateHash })
  $cutoff = (Get-Date).AddDays(-$RetentionDays)
  $store = Get-MachineStore 'My'
  $store.Open('ReadWrite')
  try {
    foreach ($cert in $store.Certificates) {
      if (!$cert.NotAfter -or $cert.NotAfter -gt $cutoff -or $bound -contains $cert.Thumbprint) { continue }
      $marker = Join-Path $LogDir "managed-$($cert.Thumbprint).txt"
      if ($cert.FriendlyName -ne "KeyVaultCertRenewal:$($cert.Thumbprint)") {
        $expectedMarker = if ($cert.FriendlyName) { $cert.FriendlyName } else { $cert.Thumbprint }
        if (![IO.File]::Exists($marker) -or [IO.File]::ReadAllText($marker) -ne $expectedMarker) { continue }
      }
      if ($PSCmdlet.ShouldProcess($cert.Thumbprint, 'Remove expired managed IIS certificate')) {
        $store.Remove($cert)
        [IO.File]::Delete($marker)
        Info "Removed expired managed certificate $($cert.Thumbprint)"
      }
    }
  } finally { $store.Close() }
}

function Invoke-IisRenewal {
  param(
    [Parameter(Mandatory)][string]$AppHostConfig,
    [Parameter(Mandatory)][string]$BackupRoot,
    [Parameter(Mandatory)][hashtable]$Downloaded,
    [Parameter(Mandatory)][string]$ServiceStatus,
    [string]$KeyVaultName,
    [string]$WildcardCertificateName,
    [securestring]$CentralCertStorePassword,
    [switch]$RestartIis,
    [switch]$DryRun,
    [switch]$VerifyExistingCertificates,
    [switch]$CleanupOldCertificates,
    [int]$CertificateRetentionDays = 30,
    [hashtable]$Summary = @{}
  )
  $ErrorActionPreference = 'Stop'

  # With CCS, certificates are files named <hostname>.pfx on a share and bindings carry
  # no thumbprint at all, so the install and verify paths are entirely different
  $CcsPath = ''
  $CcsSecurePassword = $null
  function Get-IisCertificateProvider {
    try {
      $provider = Get-WebCentralCertProvider -ErrorAction Stop
    } catch [System.NullReferenceException] {
      # WebAdministration can expose the cmdlet even when the CCS role service is absent.
      if (Get-Command Get-WindowsFeature -ErrorAction SilentlyContinue) {
        $feature = Get-WindowsFeature -Name Web-CertProvider -ErrorAction Stop
        if ($feature.InstallState -in 'Available', 'Removed') {
          Info 'IIS Central Certificate Store role service is not installed; using LocalMachine\My.'
          return [PSCustomObject]@{ Enabled = $false }
        }
      }
      throw 'Get-WebCentralCertProvider returned a null-reference error and CCS could not be confirmed absent. Check Get-WindowsFeature Web-CertProvider and IIS Central Certificate Store configuration.'
    }
    if ($provider.Enabled -isnot [bool]) { throw 'Cannot determine whether IIS Central Certificate Store is enabled.' }
    if ($provider.Enabled -and [string]::IsNullOrWhiteSpace($provider.CertStoreLocation)) {
      throw 'IIS Central Certificate Store is enabled but the store path is missing.'
    }
    $provider
  }
  $ccsProvider = Get-IisCertificateProvider
  if ($ccsProvider -and $ccsProvider.Enabled) {
    $CcsPath = $ccsProvider.CertStoreLocation
    if (-not $CentralCertStorePassword) {
      Fail "IIS Central Certificate Store is enabled ($CcsPath) - supply -CentralCertStorePassword so certificates can be written in the format CCS expects"
    }
    $CcsSecurePassword = $CentralCertStorePassword
    if (-not (Test-Path -LiteralPath $CcsPath)) {
      Fail "Central Certificate Store path is not reachable: $CcsPath"
    }
    Info "Central Certificate Store: $CcsPath"
  } elseif ($CentralCertStorePassword) {
    Warn 'Central Certificate Store is not enabled - ignoring -CentralCertStorePassword'
  }

  # Only HTTPS hostnames are in scope. This script renews certificates for existing
  # TLS bindings; it does not enable HTTPS on HTTP-only sites.
  function Get-IisHostBinding {
    $result = @()
    foreach ($site in Get-Website) {
      foreach ($binding in $site.bindings.Collection) {
        $bindingInformation = [string]$binding.bindingInformation
        $lastColon = $bindingInformation.LastIndexOf([char]':')
        if ($lastColon -le 0) { continue }
        $portColon = $bindingInformation.LastIndexOf([char]':', $lastColon - 1)
        if ($portColon -lt 0) { continue }
        $hostHeader = $bindingInformation.Substring($lastColon + 1)
        if (-not $hostHeader -or $hostHeader -eq '*') { continue }
        $sslFlags = 0
        if ($null -ne $binding.sslFlags) { $sslFlags = [int]$binding.sslFlags }
        $result += [PSCustomObject]@{
          Site               = $site.Name
          Protocol           = $binding.protocol
          HostName           = $hostHeader
          BindingInformation = $bindingInformation
          SslFlags           = $sslFlags
          Thumbprint         = Get-BindingThumbprint $binding.certificateHash
          StoreName          = [string]$binding.certificateStoreName
          AddedThumbprint    = $null
        }
      }
    }
    $result
  }

  function Get-IisHostSummary {
    param([object[]]$Bindings)

    $allServerNames = @($Bindings | Select-Object -ExpandProperty HostName -Unique | Sort-Object)
    $serverNames = @($Bindings | Where-Object { $_.Protocol -eq 'https' } |
      Select-Object -ExpandProperty HostName -Unique | Sort-Object)
    $httpOnlyNames = @($allServerNames | Where-Object { $_ -notin $serverNames })
    [PSCustomObject]@{
      AllServerNames = $allServerNames
      HttpsHostNames = $serverNames
      HttpOnlyNames  = $httpOnlyNames
    }
  }

  # ---- Collecting server names ------------------------------------------------

  Step 'Collecting server names' -FailureCode 2
  $bindings = @(Get-IisHostBinding)
  if (-not $CcsPath -and ($bindings | Where-Object { $_.Protocol -eq 'https' -and ($_.SslFlags -band $SslFlagCcs) })) {
    Fail 'An HTTPS binding requires CCS but the IIS Central Certificate Store is disabled. Check the provider configuration.'
  }
  $bindingSummary = Get-IisHostSummary -Bindings $bindings
  $allServerNames = $bindingSummary.AllServerNames
  $serverNames = $bindingSummary.HttpsHostNames
  $httpOnlyNames = $bindingSummary.HttpOnlyNames
  $Summary.Discovered = $allServerNames.Count
  $Summary.Skipped = $httpOnlyNames.Count
  $results = @{}
  $Summary.Certificates = @(foreach ($hostName in $allServerNames) {
    $results[$hostName] = @{
      Hostname = $hostName
      Status = if ($hostName -in $httpOnlyNames) { 'Skipped' } else { 'NotChecked' }
      ExpiresUtc = $null
      DaysRemaining = $null
      TlsVerified = $false
    }
    $results[$hostName]
  })
  foreach ($hostName in $httpOnlyNames) {
    Warn "${hostName}: HTTP-only host, skipping; this script does not create HTTPS bindings"
  }
  if ($serverNames.Count -eq 0) {
    if ($allServerNames.Count -gt 0) {
      Step 'Done'
      Success 'No existing HTTPS bindings found, nothing to renew.'
      return
    }
    Fail "No binding with a host name found in IIS. Add a host name to a site binding (e.g. 'example.com') and re-run."
  }
  Success "Found $($serverNames.Count) server name(s)"
  $serverNames | ForEach-Object { Info "- $_" }

  # ---- Locating Key Vault -----------------------------------------------------

  Step 'Locating Key Vault' -FailureCode 4
  if ($KeyVaultName) {
    Info 'Using manual override'
  } else {
    $vaultResult = Invoke-Az @('keyvault', 'list', '--query', '[].name', '-o', 'tsv')
    if (-not $vaultResult.Success) { Fail "az keyvault list failed: $($vaultResult.Error)" }
    $vaults = @($vaultResult.Output | Where-Object { $_ })
    if ($vaults.Count -eq 0) { Fail 'No Key Vault accessible to this managed identity' }
    if ($vaults.Count -gt 1) { Fail "Expected exactly one accessible Key Vault, found $($vaults.Count): $($vaults -join ', ')" }
    $KeyVaultName = $vaults[0]
  }
  $Summary.KeyVaultName = $KeyVaultName
  Success "Using Key Vault: $KeyVaultName"

  function Get-MatchedCertificate {
    param(
      [Parameter(Mandatory)][string[]]$ServerNames,
      [Parameter(Mandatory)][string]$VaultName,
      [string]$WildcardCertName,
      [hashtable]$Results
    )

    $matched = @{}
    $certificateResults = @{}

    function Get-VaultCertificateResult {
      param([string]$Name)

      if ($certificateResults.ContainsKey($Name)) { return $certificateResults[$Name] }
      # Read cer and sid together so rotation cannot change the selected version.
      if ($script:report) { $script:report.ExitCode = 4 }
      $result = Invoke-Az @('keyvault', 'certificate', 'show', '--vault-name', $VaultName, '--name', $Name, '-o', 'json')
      if ($result.Success) {
        $certificateResults[$Name] = $result
        return $result
      }
      $azError = $result.Error
      if ($azError -match '\bCertificateNotFound\b') {
        $certificateResults[$Name] = $null
        return $null
      }
      if ($azError -match 'CERTIFICATE_VERIFY_FAILED|SSLError|certificate verify failed') {
        $resolved = (Resolve-DnsName "$VaultName.vault.azure.net" -ErrorAction SilentlyContinue |
          Where-Object { $_.IPAddress } | Select-Object -ExpandProperty IPAddress) -join ' '
        Info "$VaultName.vault.azure.net resolves to: $resolved"
        Fail "TLS validation failed reaching $VaultName.vault.azure.net - check private endpoint DNS or an intercepting proxy: $azError"
      }
      if ($azError -match 'Forbidden|AccessDenied|not authorized|does not have') {
        Fail "Access denied reading '$Name' in '$VaultName': $azError"
      }
      Fail "Certificate lookup failed for '$Name' in '$VaultName': $azError"
    }

    foreach ($hostName in $ServerNames) {
      $result = if ($Results) { $Results[$hostName] } else { @{} }
      $result.Status = 'Failed'
      # Rejects anything that is not a plain host name
      if ($hostName -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$') {
        $result.Status = 'Skipped'
        Warn "Skipping malformed server name: $hostName"
        continue
      }

      # Key Vault names cannot contain dots, so site.example.com is stored as site-example-com
      $certName = $hostName.Replace('.', '-')

      $cerResult = Get-VaultCertificateResult $certName
      if (!$cerResult) {
        if (!$WildcardCertName) {
          $result.Status = 'Skipped'
          Warn "${hostName}: no certificate named '$certName' in $VaultName"
          continue
        }
        $certName = $WildcardCertName
        $cerResult = Get-VaultCertificateResult $certName
        if (!$cerResult) {
          Fail "Failed to read fallback certificate '$certName' from Key Vault '$VaultName': CertificateNotFound"
        }
      }
      if ($script:report) { $script:report.ExitCode = 5 }
      $metadata = $cerResult.Text | ConvertFrom-Json -ErrorAction Stop
      if (!$metadata.cer) {
        Fail "${hostName}: certificate '$certName' returned no public certificate (cer) data"
      }
      $sidPattern = '^https://' + [regex]::Escape($VaultName) + '\.[a-z0-9.-]+/secrets/' + [regex]::Escape($certName) + '/([0-9a-f]{32})\z'
      if ($metadata.sid -isnot [string] -or $metadata.sid -notmatch $sidPattern) {
        Fail "Certificate '$certName' has no valid versioned secret identifier"
      }
      $secretVersion = $Matches[1]
      $vaultCert = [System.Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($metadata.cer))
      try {
        $dnsNames = @(Get-CertificateDnsName $vaultCert)
        if (-not (Test-CertificateCoversHost -DnsNames $dnsNames -HostName $hostName)) {
          if ($certName -eq $WildcardCertName) {
            $result.Status = 'Skipped'
            Warn "Fallback certificate '$certName' does not cover ${hostName}; skipping this host"
            continue
          }
          Fail "Certificate '$certName' does not contain a DNS SAN covering '$hostName'"
        }
        $now = Get-Date
        $result.ExpiresUtc = $vaultCert.NotAfter.ToUniversalTime().ToString('o')
        $expiryDays = [int][math]::Ceiling(($vaultCert.NotAfter.ToUniversalTime() - $now.ToUniversalTime()).TotalDays)
        $result.DaysRemaining = $expiryDays
        if ($vaultCert.NotBefore -gt $now -or $vaultCert.NotAfter -le $now) {
          Fail "Certificate '$certName' is not currently valid (valid from $($vaultCert.NotBefore) to $($vaultCert.NotAfter))"
        }

        Assert-TlsLeaf $vaultCert
        $result.Status = 'Matched'
        $matched[$hostName] = [PSCustomObject]@{
          CertName      = $certName
          SecretVersion = $secretVersion
          Thumbprint    = $vaultCert.Thumbprint
          NotBefore     = $vaultCert.NotBefore
          NotAfter      = $vaultCert.NotAfter
          Days          = $expiryDays
        }
        Info $hostName
        Detail "$certName, expires $($vaultCert.NotAfter.ToString('yyyy-MM-dd')) ($expiryDays days)"
      } finally {
        $vaultCert.Dispose()
      }
    }

    if ($matched.Count -eq 0) {
      Fail "No certificate in $VaultName matches: $($ServerNames -join ', ')"
    }
    Success "Matched $($matched.Count) of $($ServerNames.Count) host(s)"
    $matched
  }

  # ---- Matching certificates --------------------------------------------------

  Step 'Matching certificates' -FailureCode 4
  $matched = Get-MatchedCertificate -ServerNames $serverNames -VaultName $KeyVaultName `
    -WildcardCertName $WildcardCertificateName -Results $results
  $Summary.Skipped = $Summary.Discovered - $matched.Count

  function Get-StaleCertificateHostname {
    param(
      [Parameter(Mandatory)][object[]]$Bindings,
      [Parameter(Mandatory)][hashtable]$Matched,
      [string]$CcsPath,
      [System.Security.SecureString]$CcsSecurePassword
    )

    $store = Get-MachineStore 'My'
    $store.Open('ReadOnly')
    try {
      $installedThumbprints = @($store.Certificates | Where-Object { $_.HasPrivateKey } |
        ForEach-Object { $_.Thumbprint })
    } finally {
      $store.Close()
    }

    $staleHosts = @()
    foreach ($hostName in ($Matched.Keys | Sort-Object)) {
      $wanted = $Matched[$hostName]
      $httpsBindings = @($Bindings | Where-Object { $_.HostName -eq $hostName -and $_.Protocol -eq 'https' })

      if ($CcsPath) {
        # CCS bindings carry no thumbprint - the certificate is the file, and the binding
        # only has to be flagged to look there
        $present = (Get-PfxThumbprint (Join-Path $CcsPath "$hostName.pfx") $CcsSecurePassword) -eq $wanted.Thumbprint
        $requiredFlags = $SslFlagCcs -bor $SslFlagSni
        $bound = ($httpsBindings.Count -gt 0) -and
        (@($httpsBindings | Where-Object {
            ($_.SslFlags -band $requiredFlags) -ne $requiredFlags
          }).Count -eq 0)
      } else {
        $present = $installedThumbprints -contains $wanted.Thumbprint
        $bound = ($httpsBindings.Count -gt 0) -and
        (@($httpsBindings | Where-Object {
            $_.Thumbprint -ne $wanted.Thumbprint -or
            ($_.StoreName -and $_.StoreName -ne 'My') -or
            ($_.SslFlags -band $SslFlagSni) -ne $SslFlagSni
          }).Count -eq 0)
      }

      if ($bound -and $present) {
        Info "${hostName}: up to date"
      } else {
        $staleHosts += $hostName
        Info "${hostName}: needs update"
      }
      if ($wanted.Days -le $ExpiryWarningDays) {
        Warn "$hostName expires in $($wanted.Days) days - check the ACME renewal job"
      }
    }
    Success "$($staleHosts.Count) of $($Matched.Count) host(s) need a new certificate"
    $staleHosts
  }

  # ---- Checking certificate status --------------------------------------------

  Step 'Checking certificate status' -FailureCode 5
  $staleHosts = @(Get-StaleCertificateHostname -Bindings $bindings -Matched $matched `
      -CcsPath $CcsPath -CcsSecurePassword $CcsSecurePassword)
  $Summary.Unchanged = $matched.Count - $staleHosts.Count
  $Summary.Pending = $staleHosts.Count
  foreach ($hostName in $matched.Keys) {
    $results[$hostName].Status = if ($hostName -notin $staleHosts) { 'Unchanged' }
      elseif ($DryRun) { 'WouldUpdate' } else { 'Pending' }
  }
  $canCleanup = $CleanupOldCertificates -and !$CcsPath -and !$DryRun -and $ServiceStatus -eq 'Running'

  if ($VerifyExistingCertificates -and $Summary.Unchanged) {
    Step 'Verifying existing TLS certificates' -FailureCode 8
    if ($ServiceStatus -ne 'Running') { throw 'Cannot verify existing certificates while W3SVC is stopped.' }
    foreach ($binding in $bindings) {
      if ($binding.Protocol -ne 'https' -or !$matched.ContainsKey($binding.HostName) -or $binding.HostName -in $staleHosts) { continue }
      Assert-RenewalBudget -RequiredSeconds $script:tlsTimeout
      try {
        Assert-ServedCertificate -Binding $binding -Expected $matched[$binding.HostName].Thumbprint
        $Summary.TlsVerified++
      } catch {
        $Summary.Unchanged--
        $results[$binding.HostName].Status = 'Failed'
        throw
      }
    }
    foreach ($record in $Summary.Certificates) {
      if ($record.Status -eq 'Unchanged') { $record.TlsVerified = $true }
    }
  }

  if ($staleHosts.Count -eq 0) {
    if (!$DryRun -and !$CcsPath) { Set-RenewalOwnership -Matched $matched }
    if ($canCleanup) { Remove-ExpiredRenewalCertificate -RetentionDays $CertificateRetentionDays }
    Step 'Done'
    Success 'All certificates and IIS bindings are already up to date, nothing to do.'
    return
  }

  if ($DryRun) {
    foreach ($hostName in $staleHosts) {
      if ($CcsPath) {
        Warn "Dry run: $($matched[$hostName].CertName) would be written to $(Join-Path $CcsPath "$hostName.pfx")"
      } else {
        Warn "Dry run: $($matched[$hostName].CertName) would be installed and bound to $hostName"
      }
    }
    Step 'Done'
    Success 'Dry run complete. No certificates or IIS bindings were modified.'
    return
  }

  # ---- Downloading certificates -----------------------------------------------

  $targets = @($bindings | Where-Object { $_.Protocol -eq 'https' -and $_.HostName -in $staleHosts })
  $verificationSeconds = if ($ServiceStatus -eq 'Running') { $targets.Count * $script:tlsTimeout } else { 0 }
  # Reserve a minute for restoring files and bindings plus one full TLS pass for rollback.
  $recoverySeconds = 60 + $verificationSeconds
  Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
  Step 'Downloading certificates' -FailureCode 4
  # Keyed by certificate name, so one shared by several bindings costs a single secret read
  foreach ($hostName in $staleHosts) {
    $wanted = $matched[$hostName]
    if ($downloaded.ContainsKey($wanted.CertName)) { continue }

    # Certificates are stored as PFX-encoded secrets alongside the certificate object
    $Summary.ExitCode = 4
    $secretResult = Invoke-Az @('keyvault', 'secret', 'show', '--vault-name', $KeyVaultName, '--name', $wanted.CertName, '--version', $wanted.SecretVersion, '--query', 'value', '-o', 'tsv')
    if (-not $secretResult.Success) {
      Fail "Failed to read secret '$($wanted.CertName)' from Key Vault '$KeyVaultName' ($($secretResult.Error))"
    }
    if (-not $secretResult.Text) { Fail "Secret '$($wanted.CertName)' is empty" }

    $Summary.ExitCode = 5
    $downloaded[$wanted.CertName] = [Convert]::FromBase64String($secretResult.Text)
    $secretResult = $null
    Assert-RenewalPfx -PfxData $downloaded[$wanted.CertName] -ExpectedThumbprint $wanted.Thumbprint
    Info "Downloaded: $($wanted.CertName)"
  }
  Success "Downloaded $($downloaded.Count) certificate(s) into memory"

  # ---- Installing certificates ------------------------------------------------

  Step 'Installing certificates' -FailureCode 6
  Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
  $applyNow = Get-Date
  foreach ($hostName in $staleHosts) {
    $wanted = $matched[$hostName]
    if ($wanted.NotBefore -gt $applyNow -or $wanted.NotAfter -le $applyNow) {
      Fail "Certificate '$($wanted.CertName)' for '$hostName' is no longer currently valid (valid from $($wanted.NotBefore) to $($wanted.NotAfter)); no changes were made"
    }
  }
  $backupDir = Join-Path $BackupRoot "$(Get-Date -Format 'yyyyMMddHHmmss')-$($Summary.RunId)"
  New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

  # Keep the full snapshot for manual recovery only. Other sites may change during the run.
  Copy-Item -Path $appHostConfig -Destination (Join-Path $backupDir 'applicationHost.config') -Force
  Write-Emit -Tag '' -Color Gray -Text "applicationHost.config backed up to $backupDir" `
    -ConsoleText "applicationHost.config backed up under $BackupRoot"

  # Tracked so a rollback undoes exactly what this run did, and no more
  $importedThumbprints = @()
  $importedCaThumbprints = @()
  $writtenCcsFiles = @()
  $backedUpCcsFiles = @()
  $touchedBindings = @()
  $previousCcs = @{}

  function Get-ExactBinding {
    param($Original)
    $live = @(Get-WebBinding -Name $Original.Site -Protocol https -HostHeader $Original.HostName |
      Where-Object { $_.bindingInformation -eq $Original.BindingInformation })
    if ($live.Count -ne 1) { throw "Expected one HTTPS binding: $($Original.Site) $($Original.BindingInformation)" }
    $live[0]
  }

  function Restore-IisCertificateBinding {
    param($Original)
    $live = Get-ExactBinding $Original
    $appliedFlags = $Original.SslFlags -bor $SslFlagSni
    if ($CcsPath) { $appliedFlags = $appliedFlags -bor $SslFlagCcs }
    $flags = [int]$live.sslFlags
    if ($flags -ne $Original.SslFlags -and $flags -ne $appliedFlags) {
      throw 'Original SSL flags were not restored: binding changed concurrently'
    }
    $current = Get-BindingThumbprint $live.certificateHash
    if ($current -and $current -ne $Original.Thumbprint -and $current -ne $Original.AddedThumbprint) {
      throw 'Unexpected certificate; refusing to remove or overwrite a concurrent change'
    }
    # Remove a newly introduced SNI association before changing its addressing flags.
    if ($Original.AddedThumbprint -and $current -eq $Original.AddedThumbprint -and
        ($flags -band $SslFlagSni) -and (!($Original.SslFlags -band $SslFlagSni) -or !$Original.Thumbprint)) {
      $live.RemoveSslCertificate()
    }
    if ($flags -ne $Original.SslFlags) {
      Set-WebBinding -Name $Original.Site -BindingInformation $Original.BindingInformation `
        -PropertyName sslFlags -Value $Original.SslFlags -ErrorAction Stop
    }
    $live = Get-ExactBinding $Original
    if ([int]$live.sslFlags -ne $Original.SslFlags) { throw 'Original SSL flags were not restored' }
    if ($Original.SslFlags -band $SslFlagCcs) { return }
    if ($Original.Thumbprint) {
      $storeName = $Original.StoreName
      if (-not $storeName) { $storeName = 'My' }
      $live.AddSslCertificate($Original.Thumbprint, $storeName)
      $live = Get-ExactBinding $Original
      if (($live.certificateStoreName -or $Original.StoreName) -and $live.certificateStoreName -ne $storeName) {
        throw 'Certificate store was not restored'
      }
    }
    if ((Get-BindingThumbprint $live.certificateHash) -ne $Original.Thumbprint) {
      throw 'Original certificate association was not restored'
    }
  }

  function Invoke-Rollback {
    if ($Summary) { $Summary.Rollback = 'Incomplete' }
    Warn 'Rolling back bindings and certificates'
    $rollbackFailures = @()
    foreach ($original in $touchedBindings) {
      try {
        Restore-IisCertificateBinding $original
      } catch {
        $rollbackFailures += "$($original.Site) $($original.BindingInformation): $($_.Exception.Message)"
      }
    }

    foreach ($entry in $backedUpCcsFiles) {
      if ($entry.Target -notin $writtenCcsFiles) { continue }
      try {
        Copy-Item -LiteralPath $entry.Backup -Destination $entry.Target -Force -ErrorAction Stop
      } catch {
        $rollbackFailures += "$($entry.Target): $($_.Exception.Message)"
      }
    }
    foreach ($file in $writtenCcsFiles) {
      if (-not ($backedUpCcsFiles | Where-Object { $_.Target -eq $file })) {
        try {
          Remove-Item -LiteralPath $file -Force -ErrorAction Stop
        } catch {
          $rollbackFailures += "${file}: $($_.Exception.Message)"
        }
      }
    }

    if ($ServiceStatus -eq 'Running' -and ($touchedBindings.Count -or $writtenCcsFiles.Count)) {
      foreach ($binding in $targets) {
        if ($binding -notin $touchedBindings -and
            !($CcsPath -and ($binding.SslFlags -band $SslFlagCcs) -and
              (Join-Path $CcsPath "$($binding.HostName).pfx") -in $writtenCcsFiles)) { continue }
        $prior = if ($binding.SslFlags -band $SslFlagCcs) { $previousCcs[$binding.HostName] } else { $binding.Thumbprint }
        if (!$prior) { continue }
        try {
          Assert-ServedCertificate -Binding $binding -Expected $prior
        } catch {
          $rollbackFailures += $_.Exception.Message
        }
      }
    }
    if ($rollbackFailures.Count) {
      throw "Rollback was incomplete; retained imported certificates for recovery: $($rollbackFailures -join '; ')"
    }
    if ($importedThumbprints.Count -gt 0) {
      $rollbackStore = Get-MachineStore 'My'
      $rollbackStoreOpened = $false
      try {
        $rollbackStore.Open('ReadWrite')
        $rollbackStoreOpened = $true
        foreach ($thumb in $importedThumbprints) {
          foreach ($cert in @($rollbackStore.Certificates | Where-Object { $_.Thumbprint -eq $thumb })) {
            $rollbackStore.Remove($cert)
          }
        }
      } catch {
        $rollbackFailures += "LocalMachine\My certificates: $($_.Exception.Message)"
      } finally {
        if ($rollbackStoreOpened) {
          try { $rollbackStore.Close() } catch {
            $rollbackFailures += "Closing LocalMachine\My store: $($_.Exception.Message)"
          }
        }
      }
    }

    if ($importedCaThumbprints.Count -gt 0) {
      $rollbackCaStore = Get-MachineStore 'CA'
      $rollbackCaStoreOpened = $false
      try {
        $rollbackCaStore.Open('ReadWrite')
        $rollbackCaStoreOpened = $true
        foreach ($thumb in $importedCaThumbprints) {
          foreach ($cert in @($rollbackCaStore.Certificates | Where-Object { $_.Thumbprint -eq $thumb })) {
            $rollbackCaStore.Remove($cert)
          }
        }
      } catch {
        $rollbackFailures += "LocalMachine\CA certificates: $($_.Exception.Message)"
      } finally {
        if ($rollbackCaStoreOpened) {
          try { $rollbackCaStore.Close() } catch {
            $rollbackFailures += "Closing LocalMachine\CA store: $($_.Exception.Message)"
          }
        }
      }
    }

    if ($rollbackFailures.Count -gt 0) {
      throw "Rollback was incomplete: $($rollbackFailures -join '; ')"
    }
    if ($Summary) { $Summary.Rollback = 'Completed' }
    Warn 'Rollback completed'
  }

  try {
    if ($CcsPath) {
      foreach ($hostName in $staleHosts) {
        Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
        $wanted = $matched[$hostName]
        $target = Join-Path $CcsPath "$hostName.pfx"

        if (Test-Path -LiteralPath $target) {
          $previousCcs[$hostName] = Get-PfxThumbprint $target $CcsSecurePassword
          if (!$previousCcs[$hostName]) { throw "Cannot read existing CCS private key for $hostName; check password and file" }
          $backupCopy = Join-Path $backupDir "$hostName.pfx"
          Copy-Item -LiteralPath $target -Destination $backupCopy -Force
          $backedUpCcsFiles += [PSCustomObject]@{ Target = $target; Backup = $backupCopy }
        }

        # EphemeralKeySet keeps the key out of any machine key container - it exists only
        # for the moment needed to re-encrypt under the CCS password
        $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable -bor
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
        $collection = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
        try {
          try {
            $collection.Import($downloaded[$wanted.CertName], $null, $flags)
          } catch {
            throw "Could not import PFX for $($wanted.CertName): $($_.Exception.Message)"
          }

          $leaf = $collection | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
          if (-not $leaf) { throw "PFX for $($wanted.CertName) contains no private key" }
          if ($leaf.Thumbprint -ne $wanted.Thumbprint) {
            throw "Downloaded $($wanted.CertName) thumbprint ($($leaf.Thumbprint)) does not match Key Vault ($($wanted.Thumbprint))"
          }

          # CCS requires every PFX in the share to be encrypted with the provider password
          $ccsPasswordText = ConvertTo-PlainText $CcsSecurePassword
          try {
            $reEncrypted = $collection.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12, $ccsPasswordText)
          } finally {
            $ccsPasswordText = $null
          }
          try {
            # Written via a temp name and moved, so IIS never sees a half-written file
            $temp = Join-Path $CcsPath ".$hostName.$([guid]::NewGuid().ToString('N')).tmp"
            [System.IO.File]::WriteAllBytes($temp, $reEncrypted)
            Move-Item -LiteralPath $temp -Destination $target -Force
            $writtenCcsFiles += $target
          } finally {
            if (Test-Path -LiteralPath $temp) {
              Remove-Item -LiteralPath $temp -Force -ErrorAction Stop
            }
            [Array]::Clear($reEncrypted, 0, $reEncrypted.Length)
          }

          Info $hostName
          Detail "$target ($($wanted.Thumbprint))"
        } finally {
          foreach ($certificate in $collection) {
            $certificate.Dispose()
          }
        }
      }
      Success "Wrote $($writtenCcsFiles.Count) certificate(s) to the Central Certificate Store"
    } else {
      $myStore = Get-MachineStore 'My'
      $myStoreOpened = $false
      $caStore = $null
      $caStoreOpened = $false
      try {
        $myStore.Open('ReadWrite')
        $myStoreOpened = $true
        $caStore = Get-MachineStore 'CA'
        $caStore.Open('ReadWrite')
        $caStoreOpened = $true
        # Refresh in this scope immediately before imports; the status helper's snapshot is function-local.
        $installedThumbprints = @($myStore.Certificates | Where-Object { $_.HasPrivateKey } |
          ForEach-Object { $_.Thumbprint })
        foreach ($certName in @($downloaded.Keys)) {
          Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
          $expected = ($matched.Values | Where-Object { $_.CertName -eq $certName } | Select-Object -First 1).Thumbprint
          if ($installedThumbprints -contains $expected) {
            Info $certName
            Detail 'already in LocalMachine\My'
            continue
          }

          # MachineKeySet so IIS (running as a service) can use the key, PersistKeySet so it
          # survives past this process. Never marked Exportable - the key only needs to be
          # usable, not extractable, and this way it is never written to disk in the clear.
          $collection = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2Collection
          try {
            try {
              Import-MachinePfx $collection $downloaded[$certName]
            } catch {
              throw "Could not import PFX for ${certName}: $($_.Exception.Message)"
            }

            $leaf = $collection | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
            if (-not $leaf) { throw "PFX for $certName contains no private key" }
            if ($leaf.Thumbprint -ne $expected) {
              throw "Imported $certName thumbprint ($($leaf.Thumbprint)) does not match Key Vault ($expected)"
            }

            if ($leaf.FriendlyName) { $leaf.FriendlyName = '' }
            $myStore.Add($leaf)
            $importedThumbprints += $leaf.Thumbprint

            # Intermediates go to the CA store so clients receive a complete chain
            foreach ($chainCert in ($collection | Where-Object { -not $_.HasPrivateKey })) {
              if ($chainCert.Subject -ne $chainCert.Issuer -and
                -not ($caStore.Certificates | Where-Object { $_.Thumbprint -eq $chainCert.Thumbprint })) {
                $caStore.Add($chainCert)
                $importedCaThumbprints += $chainCert.Thumbprint
              }
            }

            Info $certName
            Detail "thumbprint $($leaf.Thumbprint)"
          } finally {
            foreach ($certificate in $collection) {
              $certificate.Dispose()
            }
          }
        }
      } finally {
        if ($myStoreOpened) { $myStore.Close() }
        if ($caStoreOpened) { $caStore.Close() }
      }
      Success "Installed $($importedThumbprints.Count) certificate(s) into LocalMachine\My"
    }
  } catch {
    Invoke-Rollback
    Fail "Certificate installation failed and was rolled back: $($_.Exception.Message)"
  } finally {
    # The decoded PFX must not outlive the install step
    Clear-PfxBuffer $downloaded
  }

  # ---- Applying IIS bindings --------------------------------------------------

  Step 'Applying IIS bindings' -FailureCode 7

  try {
    foreach ($hostName in $staleHosts) {
      $wanted = $matched[$hostName]
      $existingBindings = @($bindings | Where-Object { $_.HostName -eq $hostName -and $_.Protocol -eq 'https' })

      foreach ($existing in $existingBindings) {
        Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
        $requiredFlags = if ($CcsPath) { $SslFlagCcs -bor $SslFlagSni } else { $SslFlagSni }
        $newFlags = $existing.SslFlags -bor $requiredFlags
        if ($CcsPath -and $newFlags -eq $existing.SslFlags) { continue }
        $webBinding = Get-ExactBinding $existing
        if ([int]$webBinding.sslFlags -ne $existing.SslFlags -or
            (Get-BindingThumbprint $webBinding.certificateHash) -ne $existing.Thumbprint -or
            [string]$webBinding.certificateStoreName -ne $existing.StoreName) {
          throw "Binding changed concurrently: $($existing.BindingInformation)"
        }
        $touchedBindings += $existing
        if ($newFlags -ne $existing.SslFlags) {
          Set-WebBinding -Name $existing.Site -BindingInformation $existing.BindingInformation `
            -PropertyName sslFlags -Value $newFlags
        }
        if ($CcsPath) {
          Detail "$($existing.Site) $($existing.BindingInformation) switched to CCS/SNI"
        } else {
          if ($newFlags -ne $existing.SslFlags) { $webBinding = Get-ExactBinding $existing }
          # Bind the certificate on this exact site binding, not an arbitrary matching host.
          $existing.AddedThumbprint = $wanted.Thumbprint
          $webBinding.AddSslCertificate($wanted.Thumbprint, 'my')
          Detail "$($existing.Site) $($existing.BindingInformation) bound with SNI"
        }
      }
      Info "$hostName"
      Detail "updated $($existingBindings.Count) HTTPS binding(s)"
    }

    # The binding is the thing that actually has to be right, so read it back rather
    # than trusting that the change succeeded
    foreach ($hostName in $staleHosts) {
      $wanted = $matched[$hostName]
      $checks = @($bindings | Where-Object { $_.HostName -eq $hostName -and $_.Protocol -eq 'https' })
      if ($checks.Count -eq 0) { throw "No https binding present for $hostName after applying" }

      if ($CcsPath) {
        $onDisk = Get-PfxThumbprint (Join-Path $CcsPath "$hostName.pfx") $CcsSecurePassword
        if ($onDisk -ne $wanted.Thumbprint) {
          throw "Central Certificate Store file for $hostName reports thumbprint '$onDisk', expected '$($wanted.Thumbprint)'"
        }
      }

      foreach ($binding in $checks) {
        $check = Get-ExactBinding $binding

        $flags = if ($null -ne $check.sslFlags) { [int]$check.sslFlags } else { 0 }
        if ($CcsPath) {
          if (($flags -band ($SslFlagCcs -bor $SslFlagSni)) -ne ($SslFlagCcs -bor $SslFlagSni)) {
            throw "Binding for $hostName on site '$($binding.Site)' is not flagged for CCS and SNI (sslFlags $flags)"
          }
        } else {
          if (($flags -band $SslFlagSni) -ne $SslFlagSni) {
            throw "Binding for $hostName on site '$($binding.Site)' is not flagged for SNI (sslFlags $flags)"
          }
          $actual = Get-BindingThumbprint $check.certificateHash
          if ($check.certificateStoreName -ne 'My') { throw "Binding for $hostName does not use LocalMachine\My" }
          if ($actual -ne $wanted.Thumbprint) {
            throw "Binding for $hostName on site '$($binding.Site)' reports thumbprint '$actual', expected '$($wanted.Thumbprint)'"
          }
        }
      }
    }
    Success 'Bindings applied and verified'

    # ---- Reloading IIS ----------------------------------------------------------

    Step 'Reloading IIS' -FailureCode 7
    if ($ServiceStatus -ne 'Running') {
      Warn 'W3SVC is not running, skipping reload - bindings are set and will apply on next start'
    } elseif ($RestartIis) {
      Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $verificationSeconds)
      $reset = Invoke-Native -FilePath 'iisreset' -ArgumentList @('/noforce')
      if (-not $reset.Success) { throw "iisreset failed: $($reset.Error)" }
      Success 'IIS restarted'
    } else {
      # Binding certificate changes are picked up by HTTP.SYS immediately; a restart is
      # only needed for sites that cache the certificate in-process
      Info 'No IIS restart requested'
    }
    if ($ServiceStatus -eq 'Running') {
      Step 'Verifying live TLS certificates' -FailureCode 8
      foreach ($binding in $targets) {
        Assert-RenewalBudget -RequiredSeconds ($recoverySeconds + $script:tlsTimeout)
        Assert-ServedCertificate -Binding $binding -Expected $matched[$binding.HostName].Thumbprint
        $Summary.TlsVerified++
      }
    }
  } catch {
    $failure = $_.Exception.Message
    try { Invoke-Rollback } catch { throw "IIS update failed: $failure. $($_.Exception.Message)" }
    Fail "IIS update failed and was rolled back: $failure"
  }

  $Summary.Updated = $staleHosts.Count
  $Summary.Pending = 0
  foreach ($hostName in $staleHosts) {
    $results[$hostName].Status = if ($ServiceStatus -eq 'Running') { 'Updated' } else { 'PendingActivation' }
    $results[$hostName].TlsVerified = $ServiceStatus -eq 'Running'
  }
  if (!$CcsPath) { Set-RenewalOwnership -Matched $matched -Imported $importedThumbprints }

  # A backed-up CCS file is a private key in a password-protected container - useful for
  # rollback during the run, not something to leave lying around for 30 days afterwards
  foreach ($entry in $backedUpCcsFiles) {
    try {
      Remove-Item -LiteralPath $entry.Backup -Force -ErrorAction Stop
    } catch {
      Warn "Could not delete password-protected CCS backup '$($entry.Backup)': $($_.Exception.Message)"
    }
  }

  try {
    $expiredBackups = Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction Stop |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) }
    foreach ($expiredBackup in $expiredBackups) {
      try {
        Remove-Item -LiteralPath $expiredBackup.FullName -Recurse -Force -ErrorAction Stop
      } catch {
        Warn "Could not remove expired backup '$($expiredBackup.FullName)': $($_.Exception.Message)"
      }
    }
  } catch {
    if (Test-Path -LiteralPath $BackupRoot) {
      Warn "Could not enumerate expired backups: $($_.Exception.Message)"
    }
  }

  # ---- Summary ----------------------------------------------------------------

  Step 'Done'
  Info "Key Vault   $KeyVaultName"
  if ($CcsPath) { Info "Web server  IIS (Central Certificate Store)" } else { Info 'Web server  IIS' }
  Info "Log         $LogFile"
  foreach ($hostName in ($matched.Keys | Sort-Object)) {
    $entry = $matched[$hostName]
    Info $hostName
    Detail "certificate  $($entry.CertName)"
    if ($CcsPath) { Detail "installed    $(Join-Path $CcsPath "$hostName.pfx")" }
    Detail "thumbprint   $($entry.Thumbprint)"
    Detail "expires      $($entry.NotAfter.ToString('yyyy-MM-dd')) ($($entry.Days) days)"
  }
  if ($canCleanup) { Remove-ExpiredRenewalCertificate -RetentionDays $CertificateRetentionDays }
  if ($ServiceStatus -eq 'Running') {
    Success "Updated $($staleHosts.Count) host(s), live TLS verified"
  } else {
    Warn "Installed for $($staleHosts.Count) host(s), pending activation and TLS verification"
  }
}

function Get-RenewalEventLog {
  [Diagnostics.EventLog]::LogNameFromSourceName('KeyVaultCertRenewal', '.')
}

function Register-RenewalEventSource {
  [CmdletBinding(SupportsShouldProcess)]
  param()
  if ($PSCmdlet.ShouldProcess('Application', 'Register KeyVaultCertRenewal event source')) {
    [Diagnostics.EventLog]::CreateEventSource('KeyVaultCertRenewal', 'Application')
  }
}

function Write-RenewalEvent {
  param([string]$Message, [int]$Id, [Diagnostics.EventLogEntryType]$Type)
  [Diagnostics.EventLog]::WriteEntry('KeyVaultCertRenewal', $Message, $Type, $Id)
}

function Write-RenewalSummary {
  param([hashtable]$Summary, [switch]$JsonLog, [switch]$EventLog)
  $Summary.DurationMs = $script:runTimer.ElapsedMilliseconds
  $Summary.StageMilliseconds[$Summary.Stage] = $Summary.DurationMs - $script:stageStart
  $Summary.FinishedUtc = [datetime]::UtcNow.ToString('o')
  if ($Summary.Rollback -eq 'Incomplete') { $Summary.ExitCode = 9 }
  if ($Summary.ExitCode) {
    # Use fixed descriptions only. Exceptions may contain CLI output or secret material.
    $failure = switch ($Summary.ExitCode) {
      2 { 'PrerequisiteFailed', 'Check host configuration, permissions and overlapping runs.' }
      3 { 'AuthenticationFailed', 'Managed identity authentication failed.' }
      4 { 'KeyVaultAccessFailed', 'Key Vault discovery or certificate or secret retrieval failed.' }
      5 { 'CertificateValidationFailed', 'Certificate or PFX validation failed.' }
      6 { 'InstallationFailed', 'Certificate installation or CCS publication failed.' }
      7 { 'IisUpdateFailed', 'IIS binding, readback or restart failed.' }
      8 { 'TlsVerificationFailed', 'The endpoint did not pass live TLS verification.' }
      9 { 'RollbackIncomplete', 'Rollback was incomplete. Inspect bindings, stores and backups before retrying.' }
      10 { 'ExecutionDeadline', 'The execution deadline or recovery reserve was reached.' }
      default { 'RenewalFailed', 'Renewal failed. Check the local log using the run ID.' }
    }
    $Summary.ErrorCategory = $failure[0]
    $Summary.ErrorMessage = $failure[1]
    if ($Summary.CliUnavailable) {
      $Summary.ErrorCategory = 'AzureCliUnavailable'
      $Summary.ErrorMessage = 'Azure CLI installation or version check failed.'
    }
    foreach ($record in $Summary.Certificates) {
      if ($record.Status -eq 'Pending') {
        $record.Status = switch ($Summary.Rollback) {
          'Completed' { 'RolledBack' }
          'Incomplete' { 'RollbackIncomplete' }
          default { 'Failed' }
        }
      }
    }
    $Summary.Skipped = @($Summary.Certificates | Where-Object { $_.Status -eq 'Skipped' }).Count
    $Summary.Failed = $Summary.Discovered - $Summary.Skipped - $Summary.Unchanged - $Summary.Updated
  }

  Write-Emit -Tag '==>' -Text 'Execution summary' -Color Cyan -ConsoleText "Execution summary (Run ID: $($Summary.RunId))"
  Info "Discovered: $($Summary.Discovered)  Updated: $($Summary.Updated)  Unchanged: $($Summary.Unchanged)  Skipped: $($Summary.Skipped)  Failed: $($Summary.Failed)"
  if ($Summary.DryRun) { Info "Would update: $($Summary.Pending)" }
  Info "TLS verified: $($Summary.TlsVerified)  Rollback: $($Summary.Rollback)  Warnings: $($Summary.Warnings)"
  $status = "$($Summary.Outcome) in $([math]::Round($Summary.DurationMs / 1000, 2))s (exit $($Summary.ExitCode))"
  if ($Summary.ExitCode) {
    Write-Emit -Tag 'XX' -Text "$status at $($Summary.Stage)" -Color Red
  } else { Info $status }

  # Only the allowlisted run fields are serialized, never CLI responses, exceptions or options.
  $json = $Summary | ConvertTo-Json -Depth 4 -Compress
  if ($script:logReady -and $JsonLog) {
    try {
      $daily = Join-Path $LogDir "keyvault-cert-renewal-$(Get-Date -Format yyyyMMdd).jsonl"
      [IO.File]::AppendAllText($daily, $json + [Environment]::NewLine)
    } catch { Write-Warning "Could not append renewal JSON: $($_.Exception.Message)" }
  }
  if ($script:logReady -and $Summary.Outcome -eq 'Completed' -and ($Summary.Updated + $Summary.Unchanged) -gt 0) {
    $last = Join-Path $LogDir 'last-success.json'
    $temp = "$last.$($Summary.RunId).tmp"
    try {
      [IO.File]::WriteAllText($temp, $json)
      if ([IO.File]::Exists($last)) { [IO.File]::Replace($temp, $last, [System.Management.Automation.Language.NullString]::Value) }
      else { [IO.File]::Move($temp, $last) }
    } catch {
      Write-Warning "Could not record the last successful renewal: $($_.Exception.Message)"
    } finally {
      if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -ErrorAction Continue }
    }
  }
  if ($EventLog) {
    try {
      # Keep the run outcome available even on hosts with more data than one Windows event can hold.
      if ($json.Length -gt 30000) {
        $compact = $Summary.Clone()
        $compact.CertificatesOmitted = $Summary.Certificates.Count
        $compact.Certificates = @()
        $json = $compact | ConvertTo-Json -Depth 4 -Compress
        Write-Warning 'Renewal summary exceeds the Windows event limit; certificate details omitted from the summary event.'
      }
      if ($Summary.Rollback -eq 'Incomplete') { Write-RenewalEvent -Message $json -Id 1005 -Type Error }
      elseif ($Summary.ExitCode) { Write-RenewalEvent -Message $json -Id 1002 -Type Error }
      elseif ($Summary.Warnings -or $Summary.Skipped -or $Summary.Outcome -eq 'Pending activation') {
        Write-RenewalEvent -Message $json -Id 1001 -Type Warning
      } else { Write-RenewalEvent -Message $json -Id 1000 -Type Information }
    } catch { Write-Warning "Could not write renewal event: $($_.Exception.Message)" }
    if (!$Summary.DryRun) {
      foreach ($record in $Summary.Certificates) {
        if ($null -eq $record.DaysRemaining -or $record.DaysRemaining -gt $ExpiryWarningDays) { continue }
        $alert = @{
          RunId = $Summary.RunId; Version = $Summary.Version; Computer = $Summary.Computer
          KeyVaultName = $Summary.KeyVaultName; Certificate = $record
        } | ConvertTo-Json -Depth 4 -Compress
        try {
          if ($record.DaysRemaining -le 7) { Write-RenewalEvent -Message $alert -Id 1004 -Type Error }
          else { Write-RenewalEvent -Message $alert -Id 1003 -Type Warning }
        } catch { Write-Warning "Could not write certificate expiry event: $($_.Exception.Message)" }
      }
    }
  }
}

function Invoke-RenewalRun {
  param(
    [hashtable]$Options, [Diagnostics.Stopwatch]$RunTimer, [Threading.Mutex]$Mutex,
    [string]$ClientId, [switch]$NoBindingCreate, [switch]$JsonLog, [switch]$EventLog
  )
  $Options = $Options.Clone()
  $script:runTimer = $RunTimer
  $script:LogWriteFailureReported = $false
  $script:stageStart = 0
  $script:logReady = $false
  $script:report = @{
    RunId = [guid]::NewGuid().ToString('N')
    Version = $script:renewalVersion
    Computer = $env:COMPUTERNAME
    StartedUtc = [datetime]::UtcNow.ToString('o')
    DryRun = [bool]$Options.DryRun
    KeyVaultName = $Options.KeyVaultName
    Certificates = @()
    ErrorCategory = $null
    ErrorMessage = $null
    Stage = 'Prerequisites'
    StageMilliseconds = @{}
    ExitCode = 2
    Outcome = 'Failed'
    Rollback = 'Not required'
    Discovered = 0; Updated = 0; Unchanged = 0; Skipped = 0; Pending = 0
    Failed = 0; TlsVerified = 0; Warnings = 0
  }
  $lockAcquired = $false
  $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
  $Options.Downloaded = @{}
  if (!$Mutex) { $Mutex = [Threading.Mutex]::new($false, 'Global\KeyVaultCertRenewal') }
  try {
    Info "Run ID: $($script:report.RunId)"
    try {
      $lockAcquired = $Mutex.WaitOne(0)
    } catch [Threading.AbandonedMutexException] {
      $lockAcquired = $true
      Warn 'Previous renewal ended unexpectedly; check the previous run and backups.'
    }
    if ($EventLog) {
      try {
        $logName = Get-RenewalEventLog
        if (!$logName -and $lockAcquired) {
          Register-RenewalEventSource
          $logName = Get-RenewalEventLog
        }
        if (!$logName) { throw 'The KeyVaultCertRenewal event source is unavailable.' }
        if ($logName -ne 'Application') { throw "KeyVaultCertRenewal is registered in '$logName', not Application." }
      } catch {
        $EventLog = $false
        Warn "Event logging disabled for this run: $($_.Exception.Message)"
      }
    }
    if (!$lockAcquired) { throw 'Another renewal is already in progress.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    if (!(Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $Options.ServiceStatus = Initialize-RenewalHost -ClientId $ClientId
    Import-Module WebAdministration -ErrorAction Stop
    if ($NoBindingCreate) { Warn '-NoBindingCreate is deprecated and ignored; HTTP-only hosts are always skipped' }
    Invoke-IisRenewal @Options -Summary $script:report
    $script:report.Outcome = if ($Options.DryRun) { 'Dry run' } elseif ($Options.ServiceStatus -ne 'Running') { 'Pending activation' } else { 'Completed' }
    $script:report.ExitCode = 0
  } finally {
    try {
      Write-RenewalSummary -Summary $script:report -JsonLog:$JsonLog -EventLog:$EventLog
    } finally {
      [Net.ServicePointManager]::SecurityProtocol = $previousProtocol
      Close-RenewalRun -Mutex $Mutex -Acquired $lockAcquired -Buffers $Options.Downloaded
    }
  }
}

$LogDir = 'C:\ProgramData\KeyVaultCertRenewal'
$script:renewalVersion = '2.1.0'
$LogFile = Join-Path $LogDir 'keyvault-cert-renewal.log'
$BackupRoot = Join-Path $LogDir 'backups'
$ExpiryWarningDays = 14
$script:cliTimeout = $AzureCliTimeoutSeconds
$script:cliAttempts = $AzureCliMaxAttempts
$script:retryDelay = $RetryDelaySeconds
$script:tlsTimeout = $TlsVerificationTimeoutSeconds
$script:runLimitSeconds = $ExecutionTimeoutMinutes * 60
$SslFlagSni = 1
$SslFlagCcs = 2

if ($MaintainAzureCli) {
  if ($DryRun) { throw 'Maintenance cannot run with -DryRun.' }
  . "$PSScriptRoot\AzureCliMaintenance.ps1"
  Invoke-AzureCliMaintenance -CertificateName $ProbeCertificateName
  return
}

try {
  $options = @{
    AppHostConfig = Join-Path $env:windir 'system32\inetsrv\config\applicationHost.config'
    BackupRoot = $BackupRoot
    KeyVaultName = $KeyVaultName
    WildcardCertificateName = $WildcardCertificateName
    CentralCertStorePassword = $CentralCertStorePassword
    RestartIis = $RestartIis
    DryRun = $DryRun
    VerifyExistingCertificates = $VerifyExistingCertificates
    CleanupOldCertificates = $CleanupOldCertificates
    CertificateRetentionDays = $CertificateRetentionDays
  }
  Invoke-RenewalRun -Options $options -RunTimer ([Diagnostics.Stopwatch]::StartNew()) `
    -ClientId $ClientId `
    -NoBindingCreate:$NoBindingCreate -JsonLog:$JsonLog -EventLog:$EventLog
} catch {
  if (!$UseExitCodes) { throw }
  Write-Error -ErrorRecord $_ -ErrorAction Continue
  if ($script:report.ExitCode) { exit $script:report.ExitCode }
  exit 1
}
if ($UseExitCodes) { exit 0 }
