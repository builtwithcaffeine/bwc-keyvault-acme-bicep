BeforeAll {
  . (Join-Path $PSScriptRoot '..\AzureCliMaintenance.ps1')
  function Get-AzureCliVersion { $script:version }
  function Connect-AzureManagedIdentity {
    param($ClientId)
    if ($script:authFailure) { throw 'Authentication failed' }
  }
  function Invoke-Az {
    param([string[]]$ArgumentList)
    if ($ArgumentList[1] -ne 'certificate' -or $ArgumentList[6] -ne 'probe') { throw 'Unexpected vault probe' }
    @{ Success = !$script:vaultFailure; Text = 'certificate-id'; ExitCode = 0 }
  }
  function Assert-RenewalBudget { param($RequiredSeconds) }
  function Info { param($Message) }
  function Write-RenewalEvent {
    param($Message, $Id, $Type)
    $script:records += ($Message | ConvertFrom-Json)
  }
  # No native installer or network access, even if a test misses a mock.
  function Start-Process { throw 'Unexpected native process' }
  function Invoke-WebRequest { param($Uri, $OutFile, $TimeoutSec, [switch]$UseBasicParsing) throw 'Unexpected HTTP call' }
  function Invoke-RestMethod { throw 'Unexpected HTTP call' }
}

Describe 'MSI verification' {
  It 'rejects a bad <check> before installation' -ForEach @(
    @{ check = 'digest'; digest = 'bad'; signer = 'Microsoft Corporation' }
    @{ check = 'publisher'; digest = 'abc'; signer = 'Other' }
  ) {
    $script:publisher = $signer
    Mock Invoke-WebRequest {}
    Mock Get-FileHash { @{ Hash = 'ABC' } }
    Mock Get-AuthenticodeSignature { @{ Status = 'Valid'; SignerCertificate = @{ Subject = "O=$script:publisher" } } }
    $release = @{ tag_name = 'azure-cli-2.91.0'; assets = @(@{ name = 'azure-cli-2.91.0-x64.msi'; digest = "sha256:$digest" }) }
    $audit = @{}
    { Save-CliMsi -Release $release -Directory $TestDrive -Audit $audit } | Should -Throw '*validation failed*'
    $audit.FailureId | Should -Be 1109
  }
}

Describe 'Machine-wide Azure CLI maintenance' {
  BeforeEach {
    $script:runTimer = [Diagnostics.Stopwatch]::StartNew()
    $script:LogDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $LogDir
    $script:KeyVaultName = 'kv-test'
    $script:version = '2.90.0'
    $script:authFailure = $false
    $script:vaultFailure = $false
    $script:records = @()
    $script:audit = @{ Rollback = 'Not required' }
    Mock Get-CliRelease { @{ tag_name = 'azure-cli-2.91.0' } }
    Mock Get-CliProduct { if ($Version -eq $script:version) { 'test-product' } }
    Mock Get-Command { @{ Source = "$env:ProgramFiles\Microsoft SDKs\Azure\CLI2\wbin\az.cmd" } } -ParameterFilter { $Name -eq 'az' }
    Mock Save-CliMsi { $Release.tag_name }
    Mock Invoke-CliMsi { throw 'Unexpected package change' }
  }

  It 'does not downgrade an installed version' {
    $script:version = '2.92.0'
    Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe
    $records[-1].EventId | Should -Be 1100
    Should -Invoke Save-CliMsi -Times 0 -Exactly
  }

  It 'blocks changes with <marker> state' -ForEach @(
    @{ marker = 'failed'; expected = 1108 }
    @{ marker = 'pending'; expected = 1106 }
  ) {
    Set-Content (Join-Path $LogDir "cli-upgrade.$marker") '2.91.0'
    { Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe } | Should -Throw
    $audit.FailureId | Should -Be $expected
    Should -Invoke Invoke-CliMsi -Times 0 -Exactly
  }

  It 'does not upgrade without rollback material' {
    Mock Save-CliMsi { throw 'Missing rollback package' }
    { Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe } | Should -Throw '*Missing rollback*'
    Should -Invoke Invoke-CliMsi -Times 0 -Exactly
  }

  It 'stops before staging on <failure> failure' -ForEach @(
    @{ failure = 'auth'; expected = 1201 }
    @{ failure = 'vault'; expected = 1202 }
  ) {
    $script:authFailure = $failure -eq 'auth'
    $script:vaultFailure = $failure -eq 'vault'
    { Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe } | Should -Throw
    $audit.FailureId | Should -Be $expected
    Should -Invoke Invoke-CliMsi -Times 0 -Exactly
  }

  It 'requires a staged rollback MSI and verified post-upgrade access' {
    Mock Invoke-CliMsi { $script:version = '2.91.0' }
    Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe
    Should -Invoke Save-CliMsi -Times 2 -Exactly
    $records.EventId | Should -Be @(1200,1101,1102,1103)
    $records[-1].KeyVaultAccessVerified | Should -BeTrue
    Test-Path (Join-Path $LogDir 'cli-upgrade.pending') | Should -BeFalse
  }

  It 'reports <expected> after post-upgrade authentication failure with recovery=<recover>' -ForEach @(
    @{ recover = $true; expected = 1105 }
    @{ recover = $false; expected = 1106 }
  ) {
    $script:recover = $recover
    Mock Get-CliRelease { @{tag_name = "azure-cli-$(if ($Version) { $Version } else { '2.91.0' })"} }
    Mock Invoke-CliMsi {
      if ($Action -eq '/x') { $script:version = ''; return }
      $script:version = $Package.Substring(10)
      $script:authFailure = $script:version -eq '2.91.0' -or !$script:recover
    }
    { Invoke-MachineCliUpgrade -Audit $audit -Directory $LogDir -CertificateName probe } | Should -Throw
    $audit.FailureId | Should -Be $expected
    $records[-1].EventId | Should -Be 1107
    Test-Path (Join-Path $LogDir 'cli-upgrade.pending') | Should -Be (!$recover)
    Test-Path (Join-Path $LogDir 'cli-upgrade.failed') | Should -Be $recover
    Should -Invoke Invoke-CliMsi -Times 3 -Exactly
  }
}
