param(
  [switch]$AllowLabChanges,
  [string]$ComputerName,
  [string]$DnsName,
  [string]$VaultName,
  [string]$ExpectedThumbprint,
  [string]$ClientId,
  [string]$WildcardCertificateName,
  [string]$CcsShare,
  [securestring]$CcsPassword
)

Describe 'Disposable Windows IIS renewal' -Tag Integration -Skip:(!$AllowLabChanges) -ForEach @(
  @{
    ComputerName = $ComputerName
    DnsName = $DnsName
    VaultName = $VaultName
    ExpectedThumbprint = $ExpectedThumbprint
    ClientId = $ClientId
    WildcardCertificateName = $WildcardCertificateName
    CcsShare = $CcsShare
    CcsPassword = $CcsPassword
  }
) {
  BeforeAll {
    $ErrorActionPreference = 'Stop'
    if (!$AllowLabChanges -or !$ComputerName -or $ComputerName -ne $env:COMPUTERNAME) {
      throw 'Explicit approval and the exact lab computer name are required.'
    }
    if ($PSVersionTable.PSEdition -ne 'Desktop' -or ![Environment]::Is64BitProcess) {
      throw 'Run in elevated 64-bit Windows PowerShell 5.1 with native WebAdministration.'
    }
    if ($DnsName -notmatch '\A[a-z0-9-]+(\.[a-z0-9-]+)+\z' -or
        $VaultName -notmatch '\A[a-z][a-z0-9-]{1,22}[a-z0-9]\z' -or
        $ExpectedThumbprint -notmatch '\A[0-9a-f]{40}\z') {
      throw 'Provide a DNS hostname, vault name and 40-character target certificate thumbprint.'
    }
    if ($ClientId) { $ClientId = [guid]::Parse($ClientId).ToString() }
    Import-Module WebAdministration -ErrorAction Stop
    $null = Get-Command az -CommandType Application -ErrorAction Stop
    $script:renewal = Join-Path $PSScriptRoot '..\Invoke-KeyVaultCertRenewal.ps1'
    $options = @{ KeyVaultName = $VaultName; ClientId = $ClientId }
    if ($WildcardCertificateName) { $options.WildcardCertificateName = $WildcardCertificateName }
    $feature = Get-WindowsFeature -Name Web-CertProvider -ErrorAction Stop
    $provider = if ($feature.InstallState -in 'Available', 'Removed') {
      [PSCustomObject]@{ Enabled = $false }
    } else {
      Get-WebCentralCertProvider -ErrorAction Stop
    }
    if ($provider.Enabled -isnot [bool] -or $provider.Enabled -ne [bool]$CcsShare) {
      throw 'Lab CCS mode does not match the requested mode.'
    }
    $expectedFlags = 1
    if ($CcsShare) {
      if (!$CcsPassword -or $CcsShare -notlike '\\*' -or $provider.CertStoreLocation -ne $CcsShare) {
        throw 'Provide the exact configured lab UNC share and its SecureString password.'
      }
      $options.CentralCertStorePassword = $CcsPassword
      $expectedFlags = 3
      $pfxPath = Join-Path $CcsShare "$DnsName.pfx"
      $script:originalHash = (Get-FileHash -LiteralPath $pfxPath).Hash
    }
    $all = @(WebAdministration\Get-WebBinding -Protocol https)
    if (!$all.Count) { throw 'Configure at least one existing HTTPS binding.' }
    $ports = foreach ($binding in $all) {
      if ($binding.bindingInformation -notmatch '\A\*:(\d+):(.+)\z' -or $Matches[2] -ne $DnsName -or
          ([int]$binding.sslFlags -band 3) -ne $expectedFlags) {
        throw 'Only wildcard-IP HTTPS bindings for the approved lab hostname and mode are permitted.'
      }
      [int]$Matches[1]
    }
    function Get-LabTlsThumbprint {
      param([int]$Port, [string]$DnsName, [switch]$UseTls12)
      $client = [Net.Sockets.TcpClient]::new()
      try {
        $client.Connect('127.0.0.1', $Port)
        $client.ReceiveTimeout = 10000
        $client.SendTimeout = 10000
        $tls = [Net.Security.SslStream]::new($client.GetStream(), $false)
        try {
          if ($UseTls12) {
            $tls.AuthenticateAsClient($DnsName, $null, [Security.Authentication.SslProtocols]::Tls12, $false)
          } else {
            $tls.AuthenticateAsClient($DnsName)
          }
          $tls.RemoteCertificate.GetCertHashString()
        } finally { $tls.Dispose() }
      } finally { $client.Dispose() }
    }
    function Get-LabServedThumbprint {
      param([int]$Port, [string]$DnsName)
      try {
        Get-LabTlsThumbprint -Port $Port -DnsName $DnsName
      } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -isnot [ComponentModel.Win32Exception] -or $cause.NativeErrorCode -ne 0x80090331) { throw }
        # SEC_E_ALGORITHM_MISMATCH: retry once on a fresh connection after disposing the failed stream.
        Get-LabTlsThumbprint -Port $Port -DnsName $DnsName -UseTls12
      }
    }
    $original = @{}
    foreach ($port in $ports) {
      $original[$port] = Get-LabServedThumbprint -Port $port -DnsName $DnsName
      if ($original[$port] -eq $ExpectedThumbprint) { throw 'Lab must start on a different valid certificate.' }
    }
    if ($CcsShare) {
      $current = [Security.Cryptography.X509Certificates.X509Certificate2]::new(
        $pfxPath, $CcsPassword, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
      try {
        if (!$current.HasPrivateKey -or @($original.Values | Where-Object { $_ -ne $current.Thumbprint }).Count) {
          throw 'The existing lab PFX must contain the key for the certificate served on every port.'
        }
      } finally { $current.Dispose() }
    }
    function Assert-ServedCertificate {
      param([int]$Port, [string]$Thumbprint)
      $until = (Get-Date).AddMinutes(3)
      do {
        $actual = Get-LabServedThumbprint -Port $Port -DnsName $DnsName
        if ($actual -eq $Thumbprint) { return }
        Start-Sleep -Seconds 3
      } while ((Get-Date) -lt $until)
      throw "Port $Port served $actual instead of $Thumbprint."
    }
  }

  It 'authenticates, rolls back an interrupted update, renews every port and converges' {
    $preview = (& $script:renewal @options -DryRun 6>&1) -join "`n"
    $preview | Should -Match 'Dry run:'
    $certName = $DnsName.Replace('.', '-')
    if ($WildcardCertificateName -and $preview.Contains("Dry run: $WildcardCertificateName would")) {
      $certName = $WildcardCertificateName
    }
    $cer = & az keyvault certificate show --vault-name $VaultName --name $certName --query cer -o tsv
    if ($LASTEXITCODE -ne 0 -or !$cer) { throw 'Cannot read the public lab certificate.' }
    $target = [Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($cer))
    try { $target.Thumbprint | Should -Be $ExpectedThumbprint }
    finally { $target.Dispose() }

    # Fail only the first verification read. All mutations and rollback calls use real IIS.
    $fault = @{ Armed = $true; Reads = 0 }
    function Get-WebBinding {
      param($Name, $Protocol, $HostHeader)
      if ($fault.Armed -and $Name -and $Protocol -eq 'https' -and $HostHeader -eq $DnsName) {
        $fault.Reads++
        if ($CcsShare -or $fault.Reads -gt $ports.Count) {
          $fault.Armed = $false
          throw 'Lab verification interruption'
        }
      }
      WebAdministration\Get-WebBinding @PSBoundParameters
    }
    { & $script:renewal @options 6>$null } | Should -Throw '*rolled back*Lab verification interruption*'
    $fault.Armed | Should -BeFalse
    if ($CcsShare) { (Get-FileHash -LiteralPath $pfxPath).Hash | Should -Be $script:originalHash }
    foreach ($port in $ports) { Assert-ServedCertificate $port $original[$port] }

    & $script:renewal @options
    if ($CcsShare) {
      (Get-FileHash -LiteralPath $pfxPath).Hash | Should -Not -Be $script:originalHash
    } else {
      (Get-Item -LiteralPath "Cert:\LocalMachine\My\$ExpectedThumbprint").HasPrivateKey | Should -BeTrue
    }
    foreach ($port in $ports) { Assert-ServedCertificate $port $ExpectedThumbprint }
    $repeat = (& $script:renewal @options 6>&1) -join "`n"
    $repeat | Should -Match 'already up to date'
    $repeat | Should -Not -Match 'Downloading certificates'
  }
}
