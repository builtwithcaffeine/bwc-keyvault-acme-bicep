using namespace System.Management.Automation.Language

BeforeAll {
  $scriptPath = Join-Path $PSScriptRoot '..\Invoke-KeyVaultCertRenewal.ps1'
  $tokens = $null
  $parseErrors = $null
  $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path $scriptPath),
    [ref]$tokens,
    [ref]$parseErrors
  )

  if ($parseErrors.Count -gt 0) {
    throw "Script parse failed: $($parseErrors -join '; ')"
  }

  $functionsToLoad = @(
    'Invoke-IisRenewal', 'Invoke-RenewalRun', 'Assert-RenewalBudget', 'Close-RenewalRun'
    'Initialize-RenewalHost', 'Initialize-RenewalLog', 'Write-RenewalSummary', 'Write-Emit', 'Step'
    'Invoke-Az', 'Invoke-CliLauncher', 'Invoke-Native', 'Connect-AzureManagedIdentity'
    'Get-PersistedPath', 'Get-RefreshedPath', 'Get-AzureCliVersion', 'Invoke-AzureCliInstaller'
    'Get-ServedThumbprint', 'Assert-ServedCertificate', 'Set-RenewalOwnership', 'Remove-ExpiredRenewalCertificate'
    'ConvertTo-PlainText', 'Get-PfxThumbprint', 'Clear-PfxBuffer', 'Assert-TlsLeaf', 'Assert-RenewalPfx', 'Get-RenewalChain'
    'Get-BindingThumbprint', 'Read-DerLength', 'Get-DnsNamesFromSanData', 'Get-CertificateDnsName', 'Test-CertificateCoversHost'
    'Get-IisHostBinding', 'Get-IisHostSummary', 'Get-MatchedCertificate', 'Get-IisCertificateProvider'
    'Get-StaleCertificateHostname', 'Get-ExactBinding', 'Restore-IisCertificateBinding', 'Invoke-Rollback'
  )

  foreach ($functionName in $functionsToLoad) {
    $definition = $scriptAst.Find(
      { param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName },
      $true
    )
    if (-not $definition) {
      throw "Expected function '$functionName' was not found in the renewal script"
    }
    # Retain the source file and line numbers for Pester coverage.
    Set-Item -LiteralPath "Function:\$functionName" -Value $definition.Body.GetScriptBlock()
  }

  function Get-Website {
    $script:mockWebsites
  }

  function Get-WebCentralCertProvider {
    [CmdletBinding()]
    param()
    if ('NullReference' -eq $script:providerError) { throw [System.NullReferenceException]::new() }
    if ($script:providerError) { throw 'Provider query failed' }
    $script:provider
  }

  function Get-WindowsFeature {
    [CmdletBinding()]
    param([string]$Name)
    if ($Name -ne 'Web-CertProvider') { throw 'Unexpected feature lookup' }
    $script:ccsFeature
  }

  function Get-WebBinding {
    param($Name, $Protocol, $HostHeader)
    if (!$Name -and $Protocol -eq 'https') { return $script:liveBindings }
    if ($Name -ne 'API' -or $Protocol -ne 'https' -or $HostHeader -ne 'api.contoso.com') {
      throw 'Unexpected IIS lookup'
    }
    if ($script:failReadback -and $script:liveBindings[0].certificateHash -eq $script:newThumb) {
      $script:failReadback = $false
      throw 'Injected verification failure'
    }
    $script:liveBindings
  }

  $script:cliAttempts = 3
  $script:cliTimeout = 30
  $script:retryDelay = 5
  $script:tlsTimeout = 1
  $script:runTimer = [Diagnostics.Stopwatch]::StartNew()
  $script:runLimitSeconds = 3300

  function Invoke-AzProcess {
    param([string[]]$ArgumentList)
    $script:mockAzCalls += ,@($ArgumentList)
    if ($ArgumentList[0] -eq 'version') {
      if ($ArgumentList -contains '--query') { throw 'Quoted JMESPath keys are not portable to Windows PowerShell' }
      return @{ Success = $true; Text = '{"azure-cli":"2.94.1","azure-cli-core":"2.90.0"}' }
    }
    if ($ArgumentList[0] -eq 'login') {
      if ($script:mockLoginResults.Count -gt 0) {
        $result = $script:mockLoginResults[0]
        $script:mockLoginResults = @($script:mockLoginResults | Select-Object -Skip 1)
        return $result
      }
      return [PSCustomObject]@{ Success = $true; Error = ''; Text = ''; ExitCode = 0; Output = @() }
    }
    if ($ArgumentList[1] -eq 'list') {
      return @{ Success = !$script:vaultError; Output = $script:vaultNames; Error = 'Forbidden'; ExitCode = 1 }
    }
    if ($ArgumentList[1] -eq 'secret') {
      if ($script:secretTimeout) {
        $script:secretTimeout = $false
        return @{ Success = $false; Error = 'timed out private diagnostic'; ExitCode = -1 }
      }
      return @{ Success = !$script:secretError; Text = $script:secretValue; Error = 'private diagnostic'; ExitCode = 1 }
    }

    $certificateNameIndex = [Array]::IndexOf($ArgumentList, '--name') + 1
    $certificateName = $ArgumentList[$certificateNameIndex]
    if ($script:firstLookupFailure -and $certificateName -eq $script:firstLookupFailure.Name) {
      $failure = $script:firstLookupFailure
      $script:firstLookupFailure = $null
      return $failure
    }
    if ($script:mockCertificates.ContainsKey($certificateName)) {
      $sid = "https://test-vault.vault.azure.net/secrets/$certificateName/0123456789abcdef0123456789abcdef"
      if ($null -ne $script:sidOverride) { $sid = $script:sidOverride }
      return [PSCustomObject]@{
        Success  = $true
        Text     = @{ cer = $script:mockCertificates[$certificateName]; sid = $sid } | ConvertTo-Json
        Error    = ''
        ExitCode = 0
        Output   = @($script:mockCertificates[$certificateName])
      }
    }
    [PSCustomObject]@{
      Success  = $false
      Text     = ''
      Error    = $script:lookupError
      ExitCode = 1
      Output   = @()
    }
  }

  function Warn { param($Message) $null = $Message }
  function Info { param($Message) $null = $Message }
  function Detail { param($Message) $null = $Message }
  function Success { param($Message) $null = $Message }
  function Fail { param($Message) throw $Message }

  function Get-TestSecureString {
    param([Parameter(Mandatory)][string]$Text)
    $secureString = [System.Security.SecureString]::new()
    foreach ($character in $Text.ToCharArray()) {
      $secureString.AppendChar($character)
    }
    $secureString.MakeReadOnly()
    $secureString
  }

  function Get-TestCertificate {
    param([Parameter(Mandatory)][string[]]$DnsName, [int]$StartDay = -1, [int]$EndDay = 30,
      [System.Security.Cryptography.X509Certificates.X509Extension]$Extension)
    $key = [System.Security.Cryptography.RSA]::Create()
    try {
      $key.KeySize = 2048
      $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        'CN=renewal-test',
        $key,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
      )
      $sanBuilder = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
      foreach ($name in $DnsName) { $sanBuilder.AddDnsName($name) }
      $request.CertificateExtensions.Add($sanBuilder.Build())
      if ($Extension) { $request.CertificateExtensions.Add($Extension) }
      $request.CreateSelfSigned((Get-Date).AddDays($StartDay), (Get-Date).AddDays($EndDay))
    } finally {
      $key.Dispose()
    }
  }
}

Describe 'Windows renewal schedule' {
  BeforeAll {
    [xml]$definition = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\KeyVaultCertRenewal.xml') -Raw
    $task = $definition.Task
  }

  It 'schedules eight daily local windows three hours apart with independent jitter' {
    $task.Triggers.ChildNodes.Where({ $_.NodeType -eq 'Element' }).Count | Should -Be 8
    $starts = foreach ($trigger in $task.Triggers.CalendarTrigger) {
      $trigger.Enabled | Should -Be 'true'
      $trigger.ScheduleByDay.DaysInterval | Should -Be '1'
      $trigger.RandomDelay | Should -Be 'PT30M'
      $trigger.SelectSingleNode("*[local-name()='Repetition' or local-name()='EndBoundary']") | Should -BeNullOrEmpty
      $trigger.StartBoundary | Should -Match 'T\d{2}:00:00$'
      ([datetime]$trigger.StartBoundary).Hour
    }
    ($starts | Sort-Object) | Should -Be @(0, 3, 6, 9, 12, 15, 18, 21)
  }

  It 'keeps catch-up and failure retries without allowing overlapping renewals' {
    $task.Settings.StartWhenAvailable | Should -Be 'true'
    $task.Settings.RunOnlyIfNetworkAvailable | Should -Be 'true'
    $task.Settings.MultipleInstancesPolicy | Should -Be 'IgnoreNew'
    $task.Settings.ExecutionTimeLimit | Should -Be 'PT1H'
    $task.Settings.RestartOnFailure.Interval | Should -Be 'PT1H'
    $task.Settings.RestartOnFailure.Count | Should -Be '3'
  }

  It 'runs the renewal script as SYSTEM with exit codes and event reporting' {
    $task.Principals.Principal.UserId | Should -Be 'S-1-5-18'
    $task.Actions.Context | Should -Be $task.Principals.Principal.id
    $task.Actions.Exec.Command | Should -Be 'powershell.exe'
    $task.Actions.Exec.Arguments | Should -Match '-File "C:\\CertRenewal\\Invoke-KeyVaultCertRenewal\.ps1"'
    $task.Actions.Exec.Arguments | Should -Match '\s-UseExitCodes\b'
    $task.Actions.Exec.Arguments | Should -Match '\s-EventLog\b'
    $task.Actions.Exec.Arguments | Should -Not -Match '\s-DryRun\b'
  }
}

Describe 'Offline IIS renewal workflow' {
  BeforeAll {
    foreach ($name in 'Info', 'Warn', 'Detail', 'Success', 'Fail') {
      $node = $scriptAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
      Set-Item -LiteralPath "Function:\$name" -Value $node.Body.GetScriptBlock()
    }
    $script:fixture = Get-TestCertificate 'api.contoso.com'
    $script:oldFixture = Get-TestCertificate 'api.contoso.com'
    $script:newThumb = $script:fixture.Thumbprint
    $script:ccsKey = Get-TestSecureString 'fixture-only'
    $script:SslFlagSni = 1
    $script:SslFlagCcs = 2
    $script:ExpiryWarningDays = 14

    function Get-RenewalChain {
      $chain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
      $chain.ChainPolicy.TrustMode = 'CustomRootTrust'
      $null = $chain.ChainPolicy.CustomTrustStore.Add($script:trustedFixture)
      $chain
    }

    function Get-MachineStore {
      param($Name)
      $script:stores[$Name]
    }
    function Get-ServedThumbprint {
      param($Address, $Port, $DnsName, $TimeoutMs, [switch]$UseTls12)
      $script:probes += "${Address}:$port $DnsName"
      $binding = $script:liveBindings | Where-Object { $_.bindingInformation.EndsWith(":${Port}:$DnsName") }
      if ($script:badPort -eq $Port -and ($script:badRollback -or $binding.certificateHash -eq $script:newThumb)) { return 'WRONG' }
      if ($binding.sslFlags -band 2) {
        return Get-PfxThumbprint (Join-Path $script:LogDir "$DnsName.pfx") $script:ccsKey
      }
      $binding.certificateHash
    }
    function Import-MachinePfx {
      param($Collection, $Data)
      if ($script:importDenied) { throw 'Machine import denied' }
      $Collection.Import($Data, [string]::Empty, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
      if ($script:includeChain) {
        $key = [Security.Cryptography.RSA]::Create(2048)
        try {
          $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=fixture-intermediate', $key, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
          $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
          $issuer = [Security.Cryptography.X509Certificates.X509SignatureGenerator]::CreateForRSA($key, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
          $chainCert = $request.Create($script:fixture.SubjectName, $issuer, (Get-Date).AddDays(-1), (Get-Date).AddDays(10), [byte[]](1, 2))
          $null = $Collection.Add($chainCert)
        } finally { $key.Dispose() }
      }
    }
    function Set-WebBinding {
      [CmdletBinding(SupportsShouldProcess)]
      param($Name, $BindingInformation, $PropertyName, $Value)
      if ($Name -ne 'API' -or $PropertyName -ne 'sslFlags') { throw 'Unexpected IIS change' }
      if (!$PSCmdlet.ShouldProcess($BindingInformation, 'Update fixture flags')) { return }
      foreach ($binding in $script:liveBindings) {
        if ($binding.bindingInformation -eq $BindingInformation) { $binding.sslFlags = $Value }
      }
    }
    function Invoke-Native {
      param($FilePath, $ArgumentList)
      if ($FilePath -eq 'icacls') { return @{ Success = !$script:denyAcl } }
      if ($FilePath -ne 'iisreset' -or $ArgumentList[0] -ne '/noforce') { throw 'Unexpected executable' }
      $script:restarts++
      @{ Success = !$script:restartFailed; Error = 'simulated restart failure' }
    }
    function Invoke-Fixture {
      param([switch]$JsonLog, [switch]$EventLog, [switch]$Initialize, [switch]$NoBindingCreate)
      if (!$Initialize) {
        function Initialize-RenewalHost {
          $script:logReady = $true
          $script:options.ServiceStatus
        }
      }
      function Import-Module {
        param($Name, $ErrorAction)
        if ($Name -ne 'WebAdministration') { throw "Unexpected module $Name" }
      }
      Invoke-RenewalRun -Options $script:options -RunTimer ([Diagnostics.Stopwatch]::StartNew()) `
        -Mutex ([Threading.Mutex]::new($false)) -JsonLog:$JsonLog -EventLog:$EventLog -NoBindingCreate:$NoBindingCreate 6>$null
    }
    function Get-RenewalEventLog {
      $script:eventSourceLog
    }
    function Register-RenewalEventSource {
      $script:registrations++
      $script:eventSourceLog = 'Application'
    }
    function Write-RenewalEvent {
      param($Message, $Id, $Type)
      $script:event = @{ Message = $Message; Id = $Id; Type = $Type }
      $script:events += $script:event
    }
  }

  BeforeEach {
    $script:report = $null
    $script:renewalVersion = '2.1.0'
    $script:event = $null
    $script:events = @()
    $script:eventSourceLog = $null
    $script:registrations = 0
    $script:LogDir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString()))).FullName
    $script:LogFile = Join-Path $script:LogDir 'run.log'
    $script:originalTestPath = $env:Path
    Set-Content (Join-Path $script:LogDir 'az.cmd') '@exit /b 99' -Encoding ascii
    $env:Path = "$script:LogDir;$env:Path"
    $script:options = @{
      AppHostConfig = Join-Path $script:LogDir 'active.config'
      BackupRoot = Join-Path $script:LogDir 'backups'
      ServiceStatus = 'Running'
    }
    Set-Content -LiteralPath $script:options.AppHostConfig -Value 'baseline'
    $script:providerError = $false
    $script:provider = @{ Enabled = $false; CertStoreLocation = $script:LogDir }
    $script:denyAcl = $false
    $script:mockLoginResults = @()
    $script:lookupError = 'CertificateNotFound'
    $script:vaultNames = @('test-vault')
    $script:vaultError = $false
    $script:mockAzCalls = @()
    $script:mockCertificates = @{ 'api-contoso-com' = [Convert]::ToBase64String($script:fixture.RawData) }
    $script:trustedFixture = $script:fixture
    $script:firstLookupFailure = $null
    $script:sidOverride = $null
    $bytes = $script:fixture.Export('Pkcs12', [string]::Empty)
    try { $script:secretValue = [Convert]::ToBase64String($bytes) }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
    $script:secretError = $false
    $script:secretTimeout = $false
    $script:runTimer = [Diagnostics.Stopwatch]::StartNew()
    $script:runLimitSeconds = 3300
    $script:probes = @()
    $script:badPort = 0
    $script:badRollback = $false
    $script:importDenied = $false
    $script:includeChain = $false
    $script:failReadback = $false
    $script:restartFailed = $false
    $script:restarts = 0
    $script:stores = @{}
    foreach ($name in 'My', 'CA') {
      $store = [pscustomobject]@{ Certificates = @() }
      $store | Add-Member ScriptMethod Open { }
      $store | Add-Member ScriptMethod Close { }
      $store | Add-Member ScriptMethod Add {
        $this.Certificates += [pscustomobject]@{
          Thumbprint = $args[0].Thumbprint
          HasPrivateKey = $args[0].HasPrivateKey
          FriendlyName = $args[0].FriendlyName
        }
      }
      $store | Add-Member ScriptMethod Remove {
        $removed = $args[0].Thumbprint
        $this.Certificates = @($this.Certificates | Where-Object { $_.Thumbprint -ne $removed })
      }
      $script:stores[$name] = $store
    }
    $script:stores.My.Add($script:oldFixture)
    $script:liveBindings = @(foreach ($port in 443, 8443) {
      $binding = [pscustomobject]@{
        protocol = 'https'; bindingInformation = "*:${port}:api.contoso.com"; sslFlags = 1
        certificateHash = $script:oldFixture.Thumbprint; certificateStoreName = 'My'
      }
      $binding | Add-Member ScriptMethod AddSslCertificate {
        $this.certificateHash = $args[0]
        $this.certificateStoreName = $args[1]
      }
      $binding
    })
    $script:mockWebsites = @(@{ Name = 'API'; bindings = @{ Collection = $script:liveBindings } })
  }

  AfterEach {
    $script:report = $null
    $env:Path = $script:originalTestPath
    $script:secretValue = $null
    $script:sidOverride = $null
  }
  AfterAll {
    $script:fixture.Dispose()
    $script:oldFixture.Dispose()
    $script:ccsKey.Dispose()
  }

  It 'pins the <secretName> secret to the certificate response version' -ForEach @(
    @{ secretName = 'api-contoso-com' }
    @{ secretName = 'star-contoso-com' }
  ) {
    $script:options.WildcardCertificateName = 'star-contoso-com'
    $script:mockCertificates = @{ $secretName = [Convert]::ToBase64String($script:fixture.RawData) }
    Invoke-Fixture
    $call = $script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }
    ($call -join ' ') | Should -Match "--name $secretName --version 0123456789abcdef0123456789abcdef "
  }

  It 'recovers from <problem> on <lookupName> without changing the selected name' -ForEach @(
    @{ lookupName = 'api-contoso-com'; problem = '' }
    @{ lookupName = 'star-contoso-com'; problem = 'Read timed out' }
  ) {
    Mock Start-Sleep {}
    $script:options.WildcardCertificateName = 'star-contoso-com'
    $script:mockCertificates = @{ $lookupName = [Convert]::ToBase64String($script:fixture.RawData) }
    $script:firstLookupFailure = @{ Name = $lookupName; Success = $false; Error = $problem; ExitCode = 1 }
    Invoke-Fixture
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'certificate' -and $_ -contains $lookupName }).Count | Should -Be 2
    $script:liveBindings[0].certificateHash | Should -Be $script:newThumb
  }

  It 'reports repeated silent CLI failures rather than a missing certificate' {
    Mock Start-Sleep {}
    $script:mockCertificates = @{}
    $script:lookupError = ''
    $script:options.WildcardCertificateName = 'star'
    { Invoke-Fixture } | Should -Throw '*attempt 3/3, CLI exit 1,*ms*no stderr*'
    @($script:mockAzCalls | Where-Object { $_ -contains 'api-contoso-com' }).Count | Should -Be 3
    Should -Invoke Start-Sleep -Exactly -Times 1 -ParameterFilter { $Seconds -eq 5 }
    Should -Invoke Start-Sleep -Exactly -Times 1 -ParameterFilter { $Seconds -eq 10 }
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'does not treat a missing vault as a missing certificate' {
    $script:mockCertificates = @{}
    $script:lookupError = 'VaultNotFound: vault not found'
    $script:options.WildcardCertificateName = 'star'
    { Invoke-Fixture } | Should -Throw '*Certificate lookup failed*VaultNotFound*'
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'certificate' }).Count | Should -Be 1
  }

  It 'rejects invalid secret identifier <sid> before secret access' -ForEach @(
    @{ sid = '' }
    @{ sid = 'https://test-vault.vault.azure.net/secrets/api-contoso-com' }
    @{ sid = 'https://test-vault.vault.azure.net/secrets/other/0123456789abcdef0123456789abcdef' }
  ) {
    $script:sidOverride = $sid
    { Invoke-Fixture } | Should -Throw '*versioned secret identifier*'
    $script:mockAzCalls | Where-Object { $_[1] -eq 'secret' } | Should -BeNullOrEmpty
  }

  It 'rejects an untrusted chain before backups or publication for CCS=<ccs>' -ForEach @(
    @{ ccs = $true }
    @{ ccs = $false }
  ) {
    $script:trustedFixture = $script:oldFixture
    if ($ccs) {
      $script:provider.Enabled = $true
      $script:options.CentralCertStorePassword = $script:ccsKey
    }
    { Invoke-Fixture } | Should -Throw '*chain validation failed*'
    Test-Path $script:options.BackupRoot | Should -BeFalse
    Test-Path (Join-Path $script:LogDir 'api.contoso.com.pfx') | Should -BeFalse
  }

  It 'rejects a PFX with an unrelated public certificate before installation' {
    $extra = [Security.Cryptography.X509Certificates.X509Certificate2]::new($script:oldFixture.RawData)
    try {
      $bag = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
      $null = $bag.Add($script:fixture)
      $null = $bag.Add($extra)
      $bytes = $bag.Export('Pkcs12', [string]::Empty)
      $script:secretValue = [Convert]::ToBase64String($bytes)
      { Invoke-Fixture } | Should -Throw '*outside the validated chain*'
      Test-Path $script:options.BackupRoot | Should -BeFalse
    } finally {
      if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
      $extra.Dispose()
    }
  }

  It 'accepts an ECDSA signing certificate but not an encipherment-only ECDSA certificate' {
    $key = [Security.Cryptography.ECDsa]::Create([Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    try {
      foreach ($usage in 'DigitalSignature', 'KeyEncipherment') {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
          'CN=ec-test', $key, [Security.Cryptography.HashAlgorithmName]::SHA256)
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $true))
        $cert = $request.CreateSelfSigned((Get-Date).AddDays(-1), (Get-Date).AddDays(1))
        try {
          if ($usage -eq 'DigitalSignature') {
            { Assert-TlsLeaf $cert } | Should -Not -Throw
          } else {
            { Assert-TlsLeaf $cert } | Should -Throw '*key usage*'
          }
        } finally { $cert.Dispose() }
      }
    } finally { $key.Dispose() }
  }

  It 'rejects a CA as a server leaf' {
    $cert = Get-TestCertificate 'api.contoso.com' -Extension ([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
    try { { Assert-TlsLeaf $cert } | Should -Throw '*CA certificate*' }
    finally { $cert.Dispose() }
  }

  It 'accepts RSA key encipherment but rejects certificate signing alone' {
    foreach ($usage in 'KeyEncipherment', 'KeyCertSign') {
      $cert = Get-TestCertificate 'api.contoso.com' -Extension ([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($usage, $true))
      try {
        if ($usage -eq 'KeyEncipherment') {
          { Assert-TlsLeaf $cert } | Should -Not -Throw
        } else {
          { Assert-TlsLeaf $cert } | Should -Throw '*key usage*'
        }
      } finally { $cert.Dispose() }
    }
  }

  It 'rejects a client-only certificate before requesting private material' {
    $oids = [Security.Cryptography.OidCollection]::new()
    $null = $oids.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.2'))
    $cert = Get-TestCertificate 'api.contoso.com' -Extension ([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $true))
    try {
      $script:mockCertificates['api-contoso-com'] = [Convert]::ToBase64String($cert.RawData)
      { Invoke-Fixture } | Should -Throw '*Server Authentication*'
      $script:mockAzCalls | Where-Object { $_[1] -eq 'secret' } | Should -BeNullOrEmpty
    } finally { $cert.Dispose() }
  }

  It 'registers the event source only on first use and writes the first event' {
    $script:options.DryRun = $true
    Invoke-Fixture
    $script:registrations | Should -Be 0
    Invoke-Fixture -EventLog
    $script:registrations | Should -Be 1
    $script:events.Count | Should -Be 1
    Invoke-Fixture -EventLog
    $script:registrations | Should -Be 1
    $script:events.Count | Should -Be 2
  }

  It 'leaves a conflicting event source untouched and preserves JSON reporting' {
    $script:eventSourceLog = 'OtherLog'
    Invoke-Fixture -EventLog -JsonLog
    $script:registrations | Should -Be 0
    $script:events.Count | Should -Be 0
    $record = Get-Content (Join-Path $script:LogDir '*.jsonl') | ConvertFrom-Json
    $record.Warnings | Should -BeGreaterThan 0
    $record.Updated | Should -Be 1
    $record.ExitCode | Should -Be 0
  }

  It 'does not mask a renewal failure when event source registration is denied' {
    function Register-RenewalEventSource { throw 'Registration denied' }
    $script:secretError = $true
    { Invoke-Fixture -EventLog } | Should -Throw '*Failed to read secret*'
    $script:events.Count | Should -Be 0
    $script:report.Warnings | Should -BeGreaterThan 0
    $script:report.ExitCode | Should -Be 4
  }

  It 'shows the run ID only at startup and summary while retaining full file correlation' {
    $script:consoleLines = @()
    Mock Write-Host { $script:consoleLines += [string]$Object }
    Invoke-Fixture
    $id = $script:report.RunId
    $script:consoleLines[0] | Should -Match "Run ID: $id"
    @($script:consoleLines -match $id).Count | Should -Be 2
    ($script:consoleLines -match 'Execution summary') | Should -Match "Run ID: $id"
    ($script:consoleLines -match 'Installing certificates') | Should -Match '\d\d:\d\d:\d\d ==> Installing certificates'
    $lines = Get-Content $script:LogFile
    @($lines -notmatch "\[$id\]").Count | Should -Be 0
    ($lines -match 'applicationHost.config backed up') | Should -Match "-$id$"
  }

  It 'correlates two runs across text, JSON, last-success and Windows event summaries' {
    Invoke-Fixture -JsonLog -EventLog
    $first = $script:event.Message | ConvertFrom-Json
    $script:event.Id | Should -Be 1000
    $first.TlsVerified | Should -Be 2
    $first.KeyVaultName | Should -Be 'test-vault'
    $first.Certificates.Count | Should -Be 1
    $first.Certificates[0].Hostname | Should -Be 'api.contoso.com'
    $first.Certificates[0].Status | Should -Be 'Updated'
    $first.Certificates[0].TlsVerified | Should -BeTrue
    $first.ErrorCategory | Should -BeNullOrEmpty
    $first.Version | Should -Be $script:renewalVersion
    ($first.StageMilliseconds.PSObject.Properties.Value | Measure-Object -Sum).Sum | Should -Be $first.DurationMs
    $first.StageMilliseconds.'Installing certificates' | Should -Not -BeNullOrEmpty
    Invoke-Fixture -JsonLog -EventLog
    $json = Get-Content (Join-Path $script:LogDir '*.jsonl')
    $json.Count | Should -Be 2
    ($json[0] | ConvertFrom-Json).RunId | Should -Be $first.RunId
    $last = Get-Content (Join-Path $script:LogDir 'last-success.json') -Raw | ConvertFrom-Json
    $last.RunId | Should -Not -Be $first.RunId
    $last.RunId | Should -Be ($script:event.Message | ConvertFrom-Json).RunId
    $last.Unchanged | Should -Be 1
    $last.Certificates[0].Status | Should -Be 'Unchanged'
    $last.Certificates[0].TlsVerified | Should -BeFalse
    Get-Content $script:LogFile -Raw | Should -Match $first.RunId
    ($json -join '').Contains($script:secretValue) | Should -BeFalse
  }

  It 'retains the run outcome and expiry event when the full report exceeds the event limit' {
    $script:options.KeyVaultName = 'test-vault'
    Invoke-Fixture
    $script:report.Certificates = @(foreach ($i in 1..400) {
      @{ Hostname = "site-$i.contoso.com"; Status = 'Unchanged'; DaysRemaining = 30; TlsVerified = $false }
    })
    $script:report.Certificates[0].DaysRemaining = 5
    Write-RenewalSummary -Summary $script:report -JsonLog -EventLog 6>$null 3>$null
    $script:events.Id | Should -Be @(1000, 1004)
    $script:events[0].Message.Length | Should -BeLessThan 30001
    ($script:events[0].Message | ConvertFrom-Json).CertificatesOmitted | Should -Be 400
    ($script:events[1].Message | ConvertFrom-Json).Certificate.Hostname | Should -Be 'site-1.contoso.com'
    (Get-Content (Join-Path $script:LogDir '*.jsonl') | ConvertFrom-Json).Certificates.Count | Should -Be 400
  }

  It 'warns for unavailable reporting destinations without reversing a verified update' {
    function Write-RenewalEvent { throw 'event sink unavailable' }
    $daily = "keyvault-cert-renewal-$(Get-Date -Format yyyyMMdd).jsonl"
    foreach ($name in $daily, 'last-success.json') {
      $null = New-Item (Join-Path $script:LogDir $name) -ItemType Directory
    }
    $warnings = (Invoke-Fixture -JsonLog -EventLog 3>&1) -join "`n"
    $warnings | Should -Match 'Could not append renewal JSON'
    $warnings | Should -Match 'Could not record the last successful renewal'
    $warnings | Should -Match 'event sink unavailable'
    Get-ChildItem $script:LogDir -Filter '*.tmp' | Should -BeNullOrEmpty
    $script:report.ExitCode | Should -Be 0
    $script:liveBindings[0].certificateHash | Should -Be $script:newThumb
  }

  It 'reports deprecated binding options and creates the missing log directory on first use' {
    $script:LogDir = Join-Path $script:LogDir 'fresh'
    $script:LogFile = Join-Path $script:LogDir 'run.log'
    Invoke-Fixture -NoBindingCreate -EventLog
    $script:event.Id | Should -Be 1001
    Get-Content $script:LogFile -Raw | Should -Match 'deprecated and ignored'
    $script:options.ContainsKey('Downloaded') | Should -BeFalse
  }

  It 'does not replace the successful run marker on dry runs, failures or pending activation' {
    $last = Join-Path $script:LogDir 'last-success.json'
    Set-Content $last 'previous'
    $script:options.DryRun = $true
    Invoke-Fixture -JsonLog -EventLog
    $script:event.Id | Should -Be 1001
    $script:options.DryRun = $false
    $script:secretError = $true
    { Invoke-Fixture -JsonLog -EventLog } | Should -Throw '*Failed to read secret*'
    $script:event.Id | Should -Be 1002
    ($script:event.Message | ConvertFrom-Json).ExitCode | Should -Be 4
    ($script:event.Message | ConvertFrom-Json).ErrorCategory | Should -Be 'KeyVaultAccessFailed'
    ($script:event.Message | ConvertFrom-Json).Certificates[0].Status | Should -Be 'Failed'
    $script:event.Message | Should -Not -Match 'private diagnostic'
    $script:secretError = $false
    $script:options.ServiceStatus = 'Stopped'
    Invoke-Fixture -JsonLog -EventLog
    (Get-Content $last) | Should -Be 'previous'
    $script:report.Outcome | Should -Be 'Pending activation'
    $script:report.Certificates[0].Status | Should -Be 'PendingActivation'
    $script:report.Certificates[0].TlsVerified | Should -BeFalse
  }

  It 'reports failed authentication before IIS and preserves the original error' {
    $script:mockLoginResults = @(@{ Success = $false; Error = 'identity unavailable' })
    { Invoke-Fixture -Initialize -JsonLog -EventLog } | Should -Throw '*identity unavailable*'
    $record = $script:event.Message | ConvertFrom-Json
    $record.ExitCode | Should -Be 3
    $record.ErrorCategory | Should -Be 'AuthenticationFailed'
    $record.ErrorMessage | Should -Match 'Managed identity'
    $script:event.Message | Should -Not -Match 'identity unavailable'
    $record.Certificates.Count | Should -Be 0
    $record.Stage | Should -Be 'Authenticating to Azure'
    $record.Outcome | Should -Be 'Failed'
    Get-Content $script:LogFile -Raw | Should -Match 'Execution summary'
  }

  It 'reports a prerequisite failure without writing into an unprotected directory' {
    $script:denyAcl = $true
    { Invoke-Fixture -Initialize -JsonLog -EventLog } | Should -Throw '*permissions*'
    ($script:event.Message | ConvertFrom-Json).ExitCode | Should -Be 2
    Test-Path $script:LogFile | Should -BeFalse
    Get-ChildItem $script:LogDir -Filter '*.jsonl' | Should -BeNullOrEmpty
  }

  It 'installs once, binds both ports, and makes no secret request or restart on repeat' {
    $script:options.RestartIis = $true
    $script:liveBindings[1].sslFlags = 4
    Invoke-Fixture
    $script:liveBindings.certificateHash | Should -Be @($script:newThumb, $script:newThumb)
    $script:liveBindings[1].sslFlags | Should -Be 5
    $script:stores.My.Certificates.Thumbprint | Should -Be @($script:oldFixture.Thumbprint, $script:newThumb)
    $script:probes | Should -Be @('127.0.0.1:443 api.contoso.com', '127.0.0.1:8443 api.contoso.com')
    Get-Content $script:LogFile -Raw | Should -Match 'Discovered: 1  Updated: 1  Unchanged: 0  Skipped: 0  Failed: 0'
    Invoke-Fixture
    $script:restarts | Should -Be 1
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 1
    (Get-Content $script:LogFile -Raw).Contains($script:secretValue) | Should -BeFalse
  }

  It 'verifies the restored certificate on both ports after a live TLS mismatch' {
    $script:badPort = 8443
    { Invoke-Fixture } | Should -Throw '*rolled back*TLS verification failed*8443*'
    $script:report.ExitCode | Should -Be 8
    $script:report.Rollback | Should -Be 'Completed'
    $script:report.ErrorCategory | Should -Be 'TlsVerificationFailed'
    $script:report.Certificates[0].Status | Should -Be 'RolledBack'
    $script:report.Certificates[0].TlsVerified | Should -BeFalse
    $script:probes.Count | Should -Be 4
    Get-Content $script:LogFile -Raw | Should -Match 'Updated: 0  Unchanged: 0  Skipped: 0  Failed: 1'
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'checks current TLS on request without downloading or rebinding and fails on drift' {
    Invoke-Fixture
    $script:probes = @()
    $script:mockAzCalls = @()
    $script:options.VerifyExistingCertificates = $true
    Invoke-Fixture
    $script:probes.Count | Should -Be 2
    $script:badPort = 8443
    { Invoke-Fixture } | Should -Throw '*TLS verification failed*8443*'
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 0
    $script:liveBindings.certificateHash | Should -Be @($script:newThumb, $script:newThumb)
    Get-Content $script:LogFile -Raw | Should -Match 'Unchanged: 0  Skipped: 0  Failed: 1'
  }

  It 'declines installation before reading secrets if the rollback reserve will not fit' {
    $script:runLimitSeconds = 60
    { Invoke-Fixture } | Should -Throw '*insufficient time*64 seconds*'
    $script:report.ExitCode | Should -Be 10
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 0
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'does not report successful verification of current certificates when IIS is stopped' {
    Invoke-Fixture
    $script:probes = @()
    $script:options.ServiceStatus = 'Stopped'
    $script:options.VerifyExistingCertificates = $true
    { Invoke-Fixture } | Should -Throw '*Cannot verify existing certificates*stopped*'
    $script:probes.Count | Should -Be 0
  }

  It 'leaves a concurrent change to the second binding alone and restores the first' {
    $script:liveBindings[0] | Add-Member ScriptMethod AddSslCertificate {
      $this.certificateHash = $args[0]
      if ($args[0] -eq $script:newThumb) { $script:liveBindings[1].certificateHash = 'ABCD' }
    } -Force
    { Invoke-Fixture } | Should -Throw '*rolled back*changed concurrently*8443*'
    $script:liveBindings.certificateHash | Should -Be @($script:oldFixture.Thumbprint, 'ABCD')
    $script:probes | Should -Be @('127.0.0.1:443 api.contoso.com')
  }

  It 'checks a current CCS binding in preview without publishing another file' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    Invoke-Fixture
    $script:options.VerifyExistingCertificates = $true
    $script:options.DryRun = $true
    $script:mockAzCalls = @()
    $script:probes = @()
    Invoke-Fixture
    $script:probes.Count | Should -Be 2
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 0
  }

  It 'rolls back only the first port if the run deadline approaches during binding changes' {
    $script:liveBindings[0] | Add-Member ScriptMethod AddSslCertificate {
      $this.certificateHash = $args[0]
      $script:runLimitSeconds = 1
    } -Force
    { Invoke-Fixture } | Should -Throw '*rolled back*deadline*'
    $script:liveBindings.certificateHash | Should -Be @($script:oldFixture.Thumbprint, $script:oldFixture.Thumbprint)
    $script:probes | Should -Be @('127.0.0.1:443 api.contoso.com')
  }

  It 'retries only the affected binding with TLS 1.2 after a Schannel algorithm mismatch' {
    Mock Get-ServedThumbprint {
      if ($Port -eq 443 -and !$UseTls12) { throw [ComponentModel.Win32Exception]::new(0x80090331) }
      $script:newThumb
    }
    Invoke-Fixture
    Should -Invoke Get-ServedThumbprint -Exactly -Times 1 -ParameterFilter {
      $UseTls12 -and $Port -eq 443 -and $DnsName -eq 'api.contoso.com' -and $Address -eq '127.0.0.1'
    }
    Should -Invoke Get-ServedThumbprint -Exactly -Times 1 -ParameterFilter { !$UseTls12 -and $Port -eq 8443 }
    $script:report.TlsVerified | Should -Be 2
  }

  It 'retries a failed handshake and connects to the binding IP with the original SNI name' {
    $script:liveBindings[0].bindingInformation = '[::]:443:api.contoso.com'
    $script:liveBindings[1].bindingInformation = '[2001:db8::1]:8443:api.contoso.com'
    $script:attempt = 0
    Mock Start-Sleep {}
    Mock Get-ServedThumbprint {
      $script:attempt++
      if ($script:attempt -eq 1) { throw 'listener starting' }
      $script:newThumb
    }
    Invoke-Fixture
    Should -Invoke Get-ServedThumbprint -Times 2 -Exactly -ParameterFilter { $Address -eq '::1' -and $Port -eq 443 }
    Should -Invoke Get-ServedThumbprint -Times 1 -Exactly -ParameterFilter {
      $Address -eq '2001:db8::1' -and $DnsName -eq 'api.contoso.com' -and $Port -eq 8443
    }
    Should -Invoke Get-ServedThumbprint -Times 0 -Exactly -ParameterFilter { $UseTls12 }
  }

  It 'rejects a binding that selected the right thumbprint in the wrong store' {
    $script:liveBindings[0] | Add-Member ScriptMethod AddSslCertificate {
      $this.certificateHash = $args[0]
      $this.certificateStoreName = if ($args[0] -eq $script:newThumb) { 'WebHosting' } else { $args[1] }
    } -Force
    { Invoke-Fixture } | Should -Throw '*rolled back*does not use LocalMachine*'
    $script:liveBindings[0].certificateStoreName | Should -Be 'My'
  }

  It 'preserves an existing CCS file when its password cannot be verified' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $file = Join-Path $script:LogDir 'api.contoso.com.pfx'
    [IO.File]::WriteAllBytes($file, $script:oldFixture.Export('Pkcs12', 'different-password'))
    $before = (Get-FileHash $file).Hash
    { Invoke-Fixture } | Should -Throw '*Cannot read existing CCS private key*'
    (Get-FileHash $file).Hash | Should -Be $before
  }

  It 'retains the import if restored TLS cannot be verified' {
    $script:badPort = 443
    $script:badRollback = $true
    { Invoke-Fixture -EventLog } | Should -Throw '*Rollback was incomplete*TLS verification failed*'
    $script:event.Id | Should -Be 1005
    $script:event.Type | Should -Be 'Error'
    ($script:event.Message | ConvertFrom-Json).ErrorCategory | Should -Be 'RollbackIncomplete'
    $script:report.Certificates[0].Status | Should -Be 'RollbackIncomplete'
    $script:report.ExitCode | Should -Be 9
    $script:stores.My.Certificates.Thumbprint | Should -Contain $script:newThumb
  }

  It 'retries the pinned secret without logging its diagnostics' {
    Mock Start-Sleep {}
    $script:secretTimeout = $true
    Invoke-Fixture
    $calls = @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' })
    $calls.Count | Should -Be 2
    $calls[0] | Should -Be $calls[1]
    Get-Content $script:LogFile -Raw | Should -Not -Match 'private diagnostic'
  }

  It 'leaves imports unnamed and never treats a blank name alone as cleanup authorization' {
    Invoke-Fixture
    $installed = $script:stores.My.Certificates[-1]
    $installed.FriendlyName | Should -BeNullOrEmpty
    $marker = Join-Path $script:LogDir "managed-$($installed.Thumbprint).txt"
    Get-Content $marker | Should -Be $installed.Thumbprint
    $expired = (Get-Date).AddDays(-40)
    $installed | Add-Member NoteProperty NotAfter $expired
    $script:stores.My.Certificates[0].FriendlyName = $installed.FriendlyName
    $script:stores.My.Certificates[0] | Add-Member NoteProperty NotAfter $expired
    Remove-ExpiredRenewalCertificate -RetentionDays 30 6>$null
    $script:stores.My.Certificates.Count | Should -Be 2
    $script:liveBindings = @()
    Remove-ExpiredRenewalCertificate -RetentionDays 30 6>$null
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
    Test-Path $marker | Should -BeFalse
  }

  It 'clears a managed <label> without changing bindings or admin labels' -ForEach @(
    @{ label = 'legacy marker' }
    @{ label = 'DNS name' }
  ) {
    $script:stores.My.Add($script:fixture)
    $installed = $script:stores.My.Certificates[-1]
    $legacy = "KeyVaultCertRenewal:$($installed.Thumbprint)"
    $marker = Join-Path $script:LogDir "managed-$($installed.Thumbprint).txt"
    if ($label -eq 'DNS name') {
      $legacy = 'api.contoso.com'
      [IO.File]::WriteAllText($marker, $legacy)
    }
    $installed.FriendlyName = $legacy
    foreach ($binding in $script:liveBindings) { $binding.certificateHash = $installed.Thumbprint }
    $script:options.DryRun = $true
    Invoke-Fixture
    $installed.FriendlyName | Should -Be $legacy
    $script:options.DryRun = $false
    Invoke-Fixture
    $installed.FriendlyName | Should -BeNullOrEmpty
    Get-Content $marker | Should -Be $installed.Thumbprint
    $installed.FriendlyName = 'Admin label'
    Invoke-Fixture
    $installed.FriendlyName | Should -Be 'Admin label'
    $script:report.Updated | Should -Be 0
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'only prunes managed, expired and unbound certificates outside retention on opt-in' {
    $script:options.CleanupOldCertificates = $true
    foreach ($id in 'expired','recent','unmanaged') {
      $script:stores.My.Certificates += [pscustomobject]@{
        Thumbprint = $id
        NotAfter = (Get-Date).AddDays($(if ($id -eq 'recent') { -10 } else { -40 }))
        FriendlyName = if ($id -ne 'unmanaged') { "KeyVaultCertRenewal:$id" } else { '' }
      }
    }
    Invoke-Fixture
    $script:stores.My.Certificates.Thumbprint | Should -Not -Contain 'expired'
    $script:stores.My.Certificates.Thumbprint | Should -Contain 'recent'
    $script:stores.My.Certificates.Thumbprint | Should -Contain 'unmanaged'
    $script:options.CertificateRetentionDays = 7
    Invoke-Fixture
    $script:stores.My.Certificates.Thumbprint | Should -Not -Contain 'recent'
  }

  It 'restores both bindings and removes the import on <failure>' -ForEach @(
    @{ failure = 'readback exception'; restart = $false; expected = '*rolled back*verification failure*' }
    @{ failure = 'failed restart'; restart = $true; expected = '*rolled back*restart failure*' }
  ) {
    $script:failReadback = !$restart
    $script:options.RestartIis = $restart
    $script:restartFailed = $restart
    { Invoke-Fixture } | Should -Throw $expected
    $script:report.ExitCode | Should -Be 7
    $script:liveBindings.certificateHash | Should -Be @($script:oldFixture.Thumbprint, $script:oldFixture.Thumbprint)
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'does not read secrets or create backups for <scenario>' -ForEach @(
    @{ scenario = 'dry run'; protocol = 'https' }
    @{ scenario = 'HTTP-only'; protocol = 'http' }
  ) {
    $script:options.DryRun = $protocol -eq 'https'
    foreach ($binding in $script:liveBindings) { $binding.protocol = $protocol }
    Invoke-Fixture
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 0
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'rejects ambiguous vault discovery' {
    $script:vaultNames = 'one', 'two'
    { Invoke-Fixture } | Should -Throw '*exactly one*'
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'does not disclose secret diagnostics on read failure' {
    $script:secretError = $true
    $caught = { Invoke-Fixture } | Should -Throw '*Failed to read secret*' -PassThru
    $caught.Exception.Message | Should -Not -Match 'private diagnostic'
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'rejects the wrong PFX before persistent installation' {
    $bytes = $script:oldFixture.Export('Pkcs12', [string]::Empty)
    try { $script:secretValue = [Convert]::ToBase64String($bytes) }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
    { Invoke-Fixture } | Should -Throw '*expected private-key certificate*'
    $script:report.ExitCode | Should -Be 5
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'uses machine storage after a provider null reference only when the CCS role is absent' {
    $script:providerError = 'NullReference'
    $script:ccsFeature = @{ InstallState = 'Available' }
    Invoke-Fixture
    $script:liveBindings[0].certificateHash | Should -Be $script:newThumb
    $script:liveBindings[0].sslFlags = 3
    { Invoke-Fixture } | Should -Throw '*binding requires CCS*'
  }

  It 'rejects enabled CCS without a password and disabled CCS with CCS flags' {
    $script:provider.Enabled = $true
    { Invoke-Fixture } | Should -Throw '*supply -CentralCertStorePassword*'
    $script:provider.Enabled = $false
    $script:liveBindings[0].sslFlags = 3
    { Invoke-Fixture } | Should -Throw '*requires CCS*'
  }

  It 'publishes an encrypted CCS file, enables SNI and CCS, and skips repeat writes' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.KeyVaultName = 'test-vault'
    $path = Join-Path $script:LogDir 'api.contoso.com.pfx'
    Invoke-Fixture
    Get-PfxThumbprint $path $script:ccsKey | Should -Be $script:newThumb
    $script:liveBindings.sslFlags | Should -Be @(3, 3)
    Invoke-Fixture
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 1
    @(Get-ChildItem $script:LogDir -Force -Filter '*.tmp').Count | Should -Be 0
  }

  It 'restores the previous encrypted CCS file after a failed reload' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    foreach ($binding in $script:liveBindings) { $binding.sslFlags = 3 }
    $path = Join-Path $script:LogDir 'api.contoso.com.pfx'
    [IO.File]::WriteAllBytes($path, $script:oldFixture.Export('Pkcs12', 'fixture-only'))
    $before = (Get-FileHash $path).Hash
    { Invoke-Fixture } | Should -Throw '*rolled back*restart failure*'
    (Get-FileHash $path).Hash | Should -Be $before
  }

  It 'fails before writing logs or contacting Azure when directory protection fails' {
    $script:denyAcl = $true
    { Initialize-RenewalHost } | Should -Throw '*permissions*'
    Test-Path $script:LogFile | Should -BeFalse
    $script:mockAzCalls.Count | Should -Be 0
  }

  It 'rediscovers the installed CLI from a stale parent PATH without reinstalling' {
    Mock Get-PersistedPath { "$env:SystemRoot\System32;$script:LogDir"; $script:LogDir }
    Mock Invoke-WebRequest { throw 'Unexpected installer download' }
    Mock Get-Service { @{ Status = 'Running' } }
    $stalePath = "$TestDrive;$env:SystemRoot\System32"
    foreach ($run in 1, 2) {
      $env:Path = $stalePath
      (Initialize-RenewalHost 6>$null) | Should -Be 'Running'
      $env:Path | Should -Be "$stalePath;$script:LogDir"
    }
    Should -Invoke Invoke-WebRequest -Times 0 -Exactly
  }

  Context 'Startup recovery' {
    It 'stops before authentication when installation does not put az on PATH' {
      $env:Path = "$env:SystemRoot\System32"
      Mock Get-PersistedPath { $env:SystemRoot }
      Mock Invoke-AzureCliInstaller {}
      Mock Invoke-WebRequest { throw 'Unexpected download' }
      { Invoke-Fixture -Initialize } | Should -Throw '*installation could not be verified*'
      Should -Invoke Invoke-AzureCliInstaller -Exactly -Times 1
      $script:mockAzCalls.Count | Should -Be 0
    }

    It 'rotates only dated JSON archives and reports locked log files' {
      $old = (Get-Date).AddDays(-31)
      $archive = Join-Path $script:LogDir "keyvault-cert-renewal-$($old.ToString('yyyyMMdd')).log"
      $dated = Join-Path $script:LogDir 'keyvault-cert-renewal-20200101.jsonl'
      $other = Join-Path $script:LogDir 'keyvault-cert-renewal-custom.jsonl'
      foreach ($file in $archive, $dated, $other, $script:LogFile) {
        Set-Content $file 'old'
        (Get-Item $file).LastWriteTime = $old
      }
      $lock = [IO.File]::OpenRead($archive)
      try { Initialize-RenewalLog 6>$null } finally { $lock.Dispose() }
      Test-Path $dated | Should -BeFalse
      Test-Path $other | Should -BeTrue
      Get-Content $script:LogFile -Raw | Should -Match 'Could not archive'
      Get-Content $script:LogFile -Raw | Should -Match 'Could not remove expired log'
    }
  }

  It 'reports the CLI exit code and diagnostic before attempting login' {
    Mock Invoke-Az { @{ Success = $false; ExitCode = 2; Error = 'invalid CLI argument' } }
    { Initialize-RenewalHost 6>$null } | Should -Throw '*version check failed (exit 2): invalid CLI argument*'
    Should -Invoke Invoke-Az -Exactly -Times 1
  }

  It 'stops before login when CLI version output has no version' {
    Mock Invoke-Az { @{ Success = $true; Text = '{}' } }
    { Initialize-RenewalHost 6>$null } | Should -Throw '*missing azure-cli*'
    Should -Invoke Invoke-Az -Exactly -Times 1
  }

  It 'reports a CLI startup timeout even when the native process provides no diagnostic' {
    Mock Invoke-Az { @{ Success = $false; ExitCode = -1; Error = '' } }
    { Initialize-RenewalHost 6>$null } | Should -Throw '*exit -1*no stderr*'
  }

  It 'archives yesterday before writing a new log and prunes expired archives' {
    Mock Get-Service { @{ Status = 'Running' } } -ParameterFilter { $Name -eq 'W3SVC' }
    $expired = Join-Path $script:LogDir 'keyvault-cert-renewal-20000101.log'
    Set-Content $expired 'expired'
    (Get-Item $expired).LastWriteTime = (Get-Date).AddDays(-31)
    Set-Content $script:LogFile 'yesterday'
    (Get-Item $script:LogFile).LastWriteTime = (Get-Date).AddDays(-1)
    $status = Initialize-RenewalHost 6>$null
    $status | Should -Be 'Running'
    Get-Content $script:LogFile -Raw | Should -Match 'Azure CLI Installed: 2\.94\.1'
    Test-Path $expired | Should -BeFalse
    Get-Content (Join-Path $script:LogDir 'keyvault-cert-renewal-*.log') | Should -Be 'yesterday'
    Get-Content $script:LogFile -Raw | Should -Match 'Authenticated to Azure'
  }

  It 'rejects <condition> before changing the server' -ForEach @(
    @{ condition = 'an unreachable share'; expected = '*not reachable*' }
    @{ condition = 'an empty vault list'; expected = '*No Key Vault*' }
    @{ condition = 'no bindings'; expected = '*No binding*' }
    @{ condition = 'an empty secret'; expected = '*is empty*' }
    @{ condition = 'a missing exact certificate'; expected = '*No certificate in*' }
    @{ condition = 'a missing fallback'; expected = '*Failed to read fallback*' }
    @{ condition = 'an empty fallback'; expected = '*returned no public*' }
    @{ condition = 'a malformed hostname'; expected = '*No certificate in*' }
  ) {
    switch ($condition) {
      'an unreachable share' {
        $script:provider.Enabled = $true
        $script:provider.CertStoreLocation = Join-Path $script:LogDir 'missing'
        $script:options.CentralCertStorePassword = $script:ccsKey
      }
      'an empty vault list' { $script:vaultNames = @() }
      'no bindings' { $script:mockWebsites = @() }
      'an empty secret' { $script:secretValue = '' }
      'a missing exact certificate' { $script:mockCertificates = @{} }
      'a missing fallback' { $script:mockCertificates = @{}; $script:options.WildcardCertificateName = 'star' }
      'an empty fallback' { $script:mockCertificates = @{ star = '' }; $script:options.WildcardCertificateName = 'star' }
      'a malformed hostname' {
        foreach ($binding in $script:liveBindings) { $binding.bindingInformation = '*:443:..\invalid' }
      }
    }
    { Invoke-Fixture } | Should -Throw $expected
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'uses the fallback for a CCS dry run without writing a file' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.DryRun = $true
    $script:options.WildcardCertificateName = 'star'
    $script:mockCertificates = @{ star = [Convert]::ToBase64String($script:fixture.RawData) }
    Invoke-Fixture
    Get-Content $script:LogFile -Raw | Should -Match 'star would be written'
    @(Get-ChildItem $script:LogDir -Filter '*.pfx').Count | Should -Be 0
  }

  It 'rebinds an existing key without reimporting it or restarting stopped IIS' {
    $script:stores.My.Add($script:fixture)
    $script:options.ServiceStatus = 'Stopped'
    $script:options.RestartIis = $true
    Invoke-Fixture
    $script:stores.My.Certificates.Count | Should -Be 2
    $script:probes.Count | Should -Be 0
    $script:restarts | Should -Be 0
    $script:liveBindings[0].certificateHash | Should -Be $script:newThumb
  }

  It 'removes a newly published CCS file if restart fails' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    foreach ($binding in $script:liveBindings) { $binding.sslFlags = 3 }
    { Invoke-Fixture } | Should -Throw '*rolled back*restart failure*'
    Test-Path (Join-Path $script:LogDir 'api.contoso.com.pfx') | Should -BeFalse
  }

  It 'rolls back newly imported intermediates but retains pre-existing CA entries' {
    $script:includeChain = $true
    $script:stores.CA.Add($script:oldFixture)
    $script:failReadback = $true
    { Invoke-Fixture } | Should -Throw '*rolled back*verification failure*'
    $script:stores.CA.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'reports a failed <storeName> removal while still closing the store' -ForEach @(
    @{ storeName = 'My' }
    @{ storeName = 'CA' }
  ) {
    $script:includeChain = $true
    $script:failReadback = $true
    $store = $script:stores[$storeName]
    $store | Add-Member NoteProperty Closed $false
    $store | Add-Member ScriptMethod Remove { $this.Closed = $false; throw 'Removal denied' } -Force
    $store | Add-Member ScriptMethod Close { $this.Closed = $true } -Force
    { Invoke-Fixture } | Should -Throw "*incomplete*LocalMachine\$storeName*Removal denied*"
    $store.Certificates.Thumbprint | Should -Not -BeNullOrEmpty
    $store.Closed | Should -BeTrue
  }

  It 'reports both store close failures during rollback' {
    $script:includeChain = $true
    $script:failReadback = $true
    foreach ($store in $script:stores.Values) {
      $store | Add-Member ScriptMethod Close {
        if ($script:report.Stage -eq 'Applying IIS bindings') { throw 'Close failed' }
      } -Force
    }
    { Invoke-Fixture } | Should -Throw '*Closing LocalMachine\My*Closing LocalMachine\CA*'
    $script:report.ExitCode | Should -Be 9
  }

  It 'warns but keeps a verified deployment when backup retention fails' {
    $old = New-Item -ItemType Directory -Path (Join-Path $script:options.BackupRoot 'expired') -Force
    $old.LastWriteTime = (Get-Date).AddDays(-31)
    Mock Remove-Item { throw 'locked' } -ParameterFilter { $LiteralPath -like '*\backups\expired' }
    Invoke-Fixture
    Get-Content $script:LogFile -Raw | Should -Match 'Could not remove expired backup'
    $script:report.ExitCode | Should -Be 0
    $script:report.Updated | Should -Be 1
  }

  It 'continues after log and backup enumeration failures' {
    Mock Get-ChildItem { throw 'listing denied' } -ParameterFilter {
      $LiteralPath -eq $script:LogDir -or $LiteralPath -eq $script:options.BackupRoot
    }
    Mock Get-Service { @{ Status = 'Running' } }
    Invoke-Fixture -Initialize -EventLog
    $script:event.Id | Should -Be 1001
    $log = Get-Content $script:LogFile -Raw
    $log | Should -Match 'Could not enumerate expired log files'
    $log | Should -Match 'Could not enumerate expired backups'
    $script:report.Updated | Should -Be 1
  }

  It 'reports incomplete rollback if the new CCS file cannot be deleted' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    Mock Remove-Item { throw 'locked file' } -ParameterFilter { $LiteralPath -like '*\api.contoso.com.pfx' }
    { Invoke-Fixture } | Should -Throw '*incomplete*locked file*'
    $script:report.ExitCode | Should -Be 9
  }

  It 'rejects a public certificate without a private key during CCS inspection' {
    $file = Join-Path $script:LogDir 'public.cer'
    [IO.File]::WriteAllBytes($file, $script:fixture.RawData)
    Get-PfxThumbprint $file | Should -Be ''
  }

  It 'fails safely on a machine key import error' {
    $script:importDenied = $true
    { Invoke-Fixture } | Should -Throw '*rolled back*Machine import denied*'
    $script:report.ExitCode | Should -Be 6
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'rolls back when machine import yields <reason>' -ForEach @(
    @{ reason = 'no private key'; expected = '*contains no private key*'; publicOnly = $true }
    @{ reason = 'a different leaf'; expected = '*does not match Key Vault*'; publicOnly = $false }
  ) {
    function Import-MachinePfx {
      param($Collection)
      if ($publicOnly) { $Collection.Import($script:fixture.RawData) }
      else { $null = $Collection.Add([Security.Cryptography.X509Certificates.X509Certificate2]::new($script:oldFixture)) }
    }
    { Invoke-Fixture } | Should -Throw $expected
    $script:report.ExitCode | Should -Be 6
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
  }

  It 'refuses to report success when a binding silently keeps its old certificate' {
    $script:liveBindings[1] | Add-Member ScriptMethod AddSslCertificate { } -Force
    { Invoke-Fixture } | Should -Throw '*rolled back*reports thumbprint*'
    $script:liveBindings[0].certificateHash | Should -Be $script:oldFixture.Thumbprint
  }

  It 'restores the first port without probing a second binding that disappeared before mutation' {
    $script:liveBindings = @($script:liveBindings[0])
    { Invoke-Fixture } | Should -Throw '*rolled back*Expected one HTTPS binding*'
    $script:stores.My.Certificates.Thumbprint | Should -Be $script:oldFixture.Thumbprint
    $script:probes | Should -Be @('127.0.0.1:443 api.contoso.com')
  }

  It 'refuses an unverified CCS file for <reason>' -ForEach @(
    @{ reason = 'invalid PKCS12'; expected = '*Could not import PFX*' }
    @{ reason = 'missing key'; expected = '*contains no private key*' }
    @{ reason = 'different leaf'; expected = '*does not match Key Vault*' }
  ) {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    switch ($reason) {
      'invalid PKCS12' { $script:secretValue = 'AQID' }
      'missing key' { $script:secretValue = [Convert]::ToBase64String($script:fixture.RawData) }
      'different leaf' {
        $bytes = $script:oldFixture.Export('Pkcs12', [string]::Empty)
        try { $script:secretValue = [Convert]::ToBase64String($bytes) }
        finally { [Array]::Clear($bytes, 0, $bytes.Length) }
      }
    }
    { Invoke-Fixture } | Should -Throw $expected
    Test-Path (Join-Path $script:LogDir 'api.contoso.com.pfx') | Should -BeFalse
  }

  It 'deletes temporary files when publishing to CCS fails' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    Mock Move-Item { throw 'Share write failed' } -ParameterFilter { $LiteralPath -like '*.tmp' }
    { Invoke-Fixture } | Should -Throw '*rolled back*Share write failed*'
    @(Get-ChildItem $script:LogDir -Force -Filter '*.tmp').Count | Should -Be 0
  }

  It 'removes encrypted backup copies after success and prunes expired backups' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $path = Join-Path $script:LogDir 'api.contoso.com.pfx'
    [IO.File]::WriteAllBytes($path, $script:oldFixture.Export('Pkcs12', 'fixture-only'))
    $expired = New-Item -ItemType Directory -Path (Join-Path $script:options.BackupRoot '20000101000000') -Force
    $expired.LastWriteTime = (Get-Date).AddDays(-31)
    Invoke-Fixture
    Test-Path $expired.FullName | Should -BeFalse
    @(Get-ChildItem $script:options.BackupRoot -Recurse -Filter '*.pfx').Count | Should -Be 0
    Get-PfxThumbprint $path $script:ccsKey | Should -Be $script:newThumb
  }

  It 'rejects TLS failures without using the fallback or leaking a secret' {
    function Resolve-DnsName { [CmdletBinding()] param($Name) if ($Name) { [pscustomobject]@{ IPAddress = '192.0.2.1' } } }
    $script:lookupError = 'CERTIFICATE_VERIFY_FAILED'
    $script:mockCertificates = @{}
    $script:options.WildcardCertificateName = 'star'
    { Invoke-Fixture } | Should -Throw '*TLS validation failed*'
    @($script:mockAzCalls | Where-Object { $_ -contains 'star' }).Count | Should -Be 0
  }

  It 'refuses a mismatched SAN and an expired certificate in the full workflow' {
    foreach ($cert in (Get-TestCertificate 'wrong.contoso.com'), (Get-TestCertificate 'api.contoso.com' -5 -1)) {
      try {
        $script:mockCertificates['api-contoso-com'] = [Convert]::ToBase64String($cert.RawData)
        { Invoke-Fixture } | Should -Throw '*Certificate*api-contoso-com*'
      } finally { $cert.Dispose() }
    }
    Test-Path $script:options.BackupRoot | Should -BeFalse
  }

  It 'rejects <reason> and deletes the staged installer' -ForEach @(
    @{ reason = 'unsigned download'; status = 'NotSigned'; publisher = ''; expected = '*signature verification*'; calls = 0 }
    @{ reason = 'wrong publisher'; status = 'Valid'; publisher = 'O=Microsoft Corporation Other'; expected = '*signature verification*'; calls = 0 }
    @{ reason = 'MSI failure'; status = 'Valid'; publisher = 'CN=Example, O=Microsoft Corporation, C=US'; expected = '*exit code 1603*'; calls = 1 }
  ) {
    $script:signature = @{ Status = $status; SignerCertificate = @{ Subject = $publisher } }
    Mock Invoke-WebRequest { Set-Content -LiteralPath $OutFile -Value 'offline fixture' }
    Mock Get-AuthenticodeSignature { $script:signature }
    Mock Start-Process {
      $process = [pscustomobject]@{ ExitCode = 1603 }
      $process | Add-Member ScriptMethod Dispose { }
      $process
    }
    { Invoke-AzureCliInstaller 6>$null } | Should -Throw $expected
    Should -Invoke Start-Process -Exactly -Times $calls
    @(Get-ChildItem $script:LogDir -Filter '*.msi').Count | Should -Be 0
  }

  It 'reports inaccessible vault enumeration before certificate lookup' {
    $script:vaultError = $true
    { Invoke-Fixture } | Should -Throw '*keyvault list failed*'
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'counts skipped hosts separately when previewing a machine-store update' {
    $script:options.DryRun = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:mockWebsites += @{ Name = 'Other'; bindings = @{ Collection = @(
      @{ protocol = 'https'; bindingInformation = '*:443:other.contoso.com'; sslFlags = 1 }
      @{ protocol = 'http'; bindingInformation = '*:80:plain.contoso.com'; sslFlags = 0 }
    ) } }
    Invoke-Fixture
    $log = Get-Content $script:LogFile -Raw
    $log | Should -Match 'Discovered: 3  Updated: 0  Unchanged: 0  Skipped: 2  Failed: 0'
    $log | Should -Match 'Would update: 1'
    $script:report.Certificates.Status | Should -Be @('WouldUpdate', 'Skipped', 'Skipped')
    $log | Should -Match 'ignoring -CentralCertStorePassword'
    $script:probes.Count | Should -Be 0
  }

  It 'does not retry denied certificate access or substitute a wildcard' {
    $script:mockCertificates = @{}
    $script:lookupError = 'Forbidden: access denied'
    $script:options.WildcardCertificateName = 'star'
    { Invoke-Fixture } | Should -Throw '*Access denied reading*'
    @($script:mockAzCalls | Where-Object { $_[1] -eq 'certificate' }).Count | Should -Be 1
    Get-Content $script:LogFile -Raw | Should -Match 'Failed: 1'
  }

  It 'stops on invalid provider configuration before reading certificates' {
    $script:provider = $null
    { Invoke-Fixture } | Should -Throw '*Cannot determine*'
    $script:provider = @{ Enabled = $true }
    { Invoke-Fixture } | Should -Throw '*path is missing*'
    $script:mockAzCalls.Count | Should -Be 0
  }

  It 'retains the new certificate if restoring the original association fails for <issue>' -ForEach @(
    @{ issue = 'hash'; expected = '*association was not restored*' }
    @{ issue = 'store'; expected = '*store was not restored*' }
    @{ issue = 'flags'; expected = '*flags were not restored*' }
  ) {
    $script:rollbackIssue = $issue
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    $script:liveBindings[0] | Add-Member ScriptMethod AddSslCertificate {
      if ($args[0] -eq $script:newThumb) {
        $this.certificateHash = $args[0]
        if ($script:rollbackIssue -eq 'flags') { $this.sslFlags = 5 }
      } elseif ($script:rollbackIssue -eq 'store') {
        $this.certificateHash = $args[0]
        $this.certificateStoreName = 'Other'
      }
    } -Force
    { Invoke-Fixture } | Should -Throw $expected
    $script:stores.My.Certificates.Thumbprint | Should -Contain $script:newThumb
  }

  It 'clears a new SNI association on rollback unless it has changed concurrently: <changed>' -ForEach @(
    @{ changed = $false }
    @{ changed = $true }
  ) {
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    $script:liveBindings[0].certificateHash = ''
    $script:liveBindings[0] | Add-Member ScriptMethod RemoveSslCertificate { $this.certificateHash = '' }
    if ($changed) {
      function Invoke-Native {
        $script:liveBindings[0].certificateHash = 'AB'
        @{ Success = $false; Error = 'interrupted' }
      }
      { Invoke-Fixture } | Should -Throw '*refusing to remove*'
      $script:liveBindings[0].certificateHash | Should -Be 'AB'
    } else {
      { Invoke-Fixture } | Should -Throw '*rolled back*restart failure*'
      $script:liveBindings[0].certificateHash | Should -BeNullOrEmpty
    }
  }

  It 'rejects changes to a CCS file between publication and verification' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    foreach ($binding in $script:liveBindings) { $binding.sslFlags = 3 }
    Mock Get-PfxThumbprint { 'AB' }
    { Invoke-Fixture } | Should -Throw '*rolled back*reports thumbprint*'
    Test-Path (Join-Path $script:LogDir 'api.contoso.com.pfx') | Should -BeFalse
  }

  It 'rejects ignored flag updates for CCS=<useCcs>' -ForEach @(
    @{ useCcs = $true; expected = '*not flagged for CCS and SNI*' }
    @{ useCcs = $false; expected = '*not flagged for SNI*' }
  ) {
    $script:provider.Enabled = $useCcs
    if ($useCcs) { $script:options.CentralCertStorePassword = $script:ccsKey }
    $script:liveBindings[0].sslFlags = 0
    Mock Set-WebBinding { }
    { Invoke-Fixture } | Should -Throw $expected
  }

  It 'warns once rather than losing console diagnostics if the log cannot be opened' {
    $script:LogWriteFailureReported = $false
    $script:LogFile = Join-Path $script:LogDir 'missing\run.log'
    $messages = @(& {
      Info 'first message'
      Info 'second message'
    } 3>&1 6>&1)
    @($messages | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count | Should -Be 1
    ($messages -join "`n") | Should -Match 'second message'
  }

  It 'reports expiry at <days> days once per hostname, not per port or preview' -ForEach @(
    @{ days = 7; eventId = 1004; severity = 'Error' }
    @{ days = 8; eventId = 1003; severity = 'Warning' }
    @{ days = 14; eventId = 1003; severity = 'Warning' }
    @{ days = 15; eventId = 0; severity = $null }
  ) {
    $near = Get-TestCertificate 'api.contoso.com' -1 $days
    try {
      $script:mockCertificates['api-contoso-com'] = [Convert]::ToBase64String($near.RawData)
      $script:stores.My.Add($near)
      foreach ($binding in $script:liveBindings) { $binding.certificateHash = $near.Thumbprint }
      $script:options.DryRun = $true
      Invoke-Fixture -EventLog
      $script:events.Count | Should -Be 1
      $script:events = @()
      $script:options.DryRun = $false
      Invoke-Fixture -EventLog -JsonLog
      if (!$eventId) {
        $script:events.Count | Should -Be 1
        $script:event.Id | Should -Be 1000
        return
      }
      $script:events.Id | Should -Be @(1001, $eventId)
      $script:event.Type | Should -Be $severity
      $alert = $script:event.Message | ConvertFrom-Json
      $alert.RunId | Should -Be $script:report.RunId
      $alert.Certificate.DaysRemaining | Should -Be $days
      $alert.Certificate.Hostname | Should -Be 'api.contoso.com'
      ([datetime]$alert.Certificate.ExpiresUtc).ToUniversalTime() | Should -Be $near.NotAfter.ToUniversalTime()
      Get-Content $script:LogFile -Raw | Should -Match 'check the ACME renewal job'
      @($script:mockAzCalls | Where-Object { $_[1] -eq 'secret' }).Count | Should -Be 0
    } finally { $near.Dispose() }
  }

  It 'does not proceed when the requested identity fails both CLI login variants' {
    $script:mockLoginResults = @(@{ Success = $false; Error = 'unrecognized arguments: --client-id' }, @{ Success = $false; Error = 'unavailable' })
    { Connect-AzureManagedIdentity ([guid]::NewGuid().ToString()) 6>$null } | Should -Throw '*login*failed*'
    $script:mockAzCalls.Count | Should -Be 2
  }

  It 'fails on missing IIS before any certificate lookup' {
    Mock Get-Service { $null } -ParameterFilter { $Name -eq 'W3SVC' }
    { Initialize-RenewalHost 6>$null } | Should -Throw '*W3SVC*not installed*'
    @($script:mockAzCalls | Where-Object { $_[0] -eq 'keyvault' }).Count | Should -Be 0
  }

  It 'restores flags on the affected binding without overwriting concurrent IIS edits' {
    $script:liveBindings[0].sslFlags = 4
    $script:liveBindings[0] | Add-Member ScriptMethod RemoveSslCertificate { $this.certificateHash = '' }
    $script:options.RestartIis = $true
    function Invoke-Native {
      Set-Content -LiteralPath $script:options.AppHostConfig -Value 'unrelated site changed'
      @{ Success = $false; Error = 'interrupted' }
    }
    { Invoke-Fixture } | Should -Throw '*rolled back*interrupted*'
    Get-Content $script:options.AppHostConfig | Should -Be 'unrelated site changed'
    $script:liveBindings[0].sslFlags | Should -Be 4
    $script:liveBindings[0].certificateHash | Should -Be $script:oldFixture.Thumbprint
  }

  It 'keeps an encrypted recovery backup if a CCS restore fails' {
    $script:provider.Enabled = $true
    $script:options.CentralCertStorePassword = $script:ccsKey
    $script:options.RestartIis = $true
    $script:restartFailed = $true
    foreach ($binding in $script:liveBindings) { $binding.sslFlags = 3 }
    $path = Join-Path $script:LogDir 'api.contoso.com.pfx'
    [IO.File]::WriteAllBytes($path, $script:oldFixture.Export('Pkcs12', 'fixture-only'))
    $before = (Get-FileHash $path).Hash
    Mock Copy-Item {
      $source = if ($LiteralPath) { @($LiteralPath)[0] } else { @($Path)[0] }
      [IO.File]::Copy($source, $Destination, $true)
    }
    Mock Copy-Item { throw 'Restore denied' } -ParameterFilter { $Destination -like '*.pfx' -and $LiteralPath -like '*\backups\*' }
    { Invoke-Fixture } | Should -Throw '*incomplete*Restore denied*'
    $backup = Get-ChildItem $script:options.BackupRoot -Filter '*.pfx' -Recurse
    (Get-FileHash $backup.FullName).Hash | Should -Be $before
  }
}

Describe 'Offline live-lab TLS probe' {
  BeforeAll {
    # Load only the probe functions, never the live suite's IIS setup or test body.
    $labPath = Join-Path $PSScriptRoot '..\integration\Renewal.Live.Tests.ps1'
    $errors = $null
    $labAst = [Parser]::ParseFile((Resolve-Path $labPath), [ref]$null, [ref]$errors)
    if ($errors) { throw "Lab script parse failed: $($errors -join '; ')" }
    foreach ($name in 'Get-LabTlsThumbprint', 'Get-LabServedThumbprint') {
      $node = $labAst.Find({ param($n) $n -is [FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
      Set-Item -LiteralPath "Function:\$name" -Value $node.Body.GetScriptBlock()
    }
  }

  It 'uses the default handshake without retrying when it succeeds' {
    Mock Get-LabTlsThumbprint { 'AB' }
    Get-LabServedThumbprint -Port 443 -DnsName 'api.contoso.com' | Should -Be 'AB'
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 1 -ParameterFilter { !$UseTls12 }
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 0 -ParameterFilter { $UseTls12 }
  }

  It 'retries a nested Schannel mismatch on the same port and SNI name with explicit TLS 1.2' {
    Mock Get-LabTlsThumbprint {
      if (!$UseTls12) {
        throw [Security.Authentication.AuthenticationException]::new('Handshake failed', [ComponentModel.Win32Exception]::new(0x80090331))
      }
      'CD'
    }
    Get-LabServedThumbprint -Port 8443 -DnsName 'api.contoso.com' | Should -Be 'CD'
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 2
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 1 -ParameterFilter {
      $UseTls12 -and $Port -eq 8443 -and $DnsName -eq 'api.contoso.com'
    }
  }

  It 'propagates a failed fallback without another retry' {
    Mock Get-LabTlsThumbprint {
      if ($UseTls12) { throw 'TLS 1.2 failed' }
      throw [ComponentModel.Win32Exception]::new(0x80090331)
    }
    { Get-LabServedThumbprint -Port 443 -DnsName 'api.contoso.com' } | Should -Throw '*TLS 1.2 failed*'
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 2
  }

  It 'does not retry an untrusted certificate' {
    Mock Get-LabTlsThumbprint { throw [ComponentModel.Win32Exception]::new(0x80090325, 'Untrusted root') }
    { Get-LabServedThumbprint -Port 443 -DnsName 'api.contoso.com' } | Should -Throw '*Untrusted root*'
    Should -Invoke Get-LabTlsThumbprint -Exactly -Times 1
  }
}

Describe 'Bounded local processes and TLS' {
  BeforeAll {
    $bin = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'cli fixture')).FullName
    $launcher = Join-Path $bin 'fixture.cmd'
  }

  It 'captures both CLI streams and the exit code from a launcher containing spaces' {
    Set-Content $launcher @('@echo off', 'echo %*', 'echo diagnostic 1>&2', 'exit /b 7') -Encoding ascii
    $result = Invoke-CliLauncher -Launcher $launcher -ArgumentList @('version', '-o', 'json') -TimeoutSeconds 10
    $result.ExitCode | Should -Be 7
    $result.Text | Should -Be 'version -o json'
    $result.Error | Should -Be 'diagnostic'
    { Invoke-CliLauncher -Launcher $launcher -ArgumentList @('version', 'bad&argument') -TimeoutSeconds 10 } | Should -Throw '*argument format*'
  }

  It 'selects the first Windows CLI launcher when the install also contains an extensionless script' {
    Set-Content $launcher '@echo %*' -Encoding ascii
    $node = $scriptAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-AzProcess' }, $true)
    $result = & {
      function Get-Command {
        param($Name, $CommandType, $ErrorAction)
        @{ Source = $launcher }
        @{ Source = 'unused' }
      }
      & ($node.Body.GetScriptBlock()) -ArgumentList @('version', '-o', 'json')
    }
    $result.Text | Should -Be 'version -o json'
  }

  It 'rejects malformed bindings without making a TLS request' {
    { Assert-ServedCertificate -Binding @{ BindingInformation = 'bad' } -Expected 'AB' } | Should -Throw '*Invalid HTTPS binding*'
  }

  It 'terminates a stalled CLI rather than waiting for its normal exit' {
    Set-Content $launcher '@powershell.exe -NoProfile -NonInteractive -Command "Start-Sleep -Seconds 15"' -Encoding ascii
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-CliLauncher -Launcher $launcher -ArgumentList @('version') -TimeoutSeconds 1
    $result.Error | Should -Match 'timed out'
    $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
    $result.Success | Should -BeFalse
  }

  It 'bounds a stalled loopback handshake with explicit TLS 1.2 = <explicit>' -ForEach @(
    @{ explicit = $false }
    @{ explicit = $true }
  ) {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
      { Get-ServedThumbprint -Address '127.0.0.1' -Port $listener.LocalEndpoint.Port -DnsName 'localhost' -TimeoutMs 500 -UseTls12:$explicit } |
        Should -Throw '*TLS handshake timed out*'
    } finally { $listener.Stop() }
  }
}

Describe 'Certificate and IIS binding helpers' {
  BeforeEach {
    $script:LogFile = Join-Path $TestDrive 'helpers.log'
    $script:mockAzCalls = @()
    $script:mockLoginResults = @()
    $script:mockCertificates = @{}
    $script:lookupError = 'CertificateNotFound'
  }

  It 'parses a long-form SAN sequence with several DNS names' {
    $names = @(1..10 | ForEach-Object { "host$_.contoso.com" })
    $cert = Get-TestCertificate $names
    try { @(Get-CertificateDnsName $cert) | Should -Be $names }
    finally { $cert.Dispose() }
  }

  It 'rejects invalid SAN lengths: <reason>' -ForEach @(
    @{ reason = 'indefinite'; data = 48,128 }
    @{ reason = 'overflow'; data = 48,132,255,255,255,255 }
    @{ reason = 'trailing bytes'; data = 48,0,1 }
    @{ reason = 'truncated tag'; data = 48,2,130,1 }
    @{ reason = 'truncated length'; data = 48,1,130 }
    @{ reason = 'oversize'; data = 48,130,1,0 }
  ) {
    { Get-DnsNamesFromSanData $data } | Should -Throw
  }

  It 'uses the same identity for the legacy login fallback' {
    $script:mockLoginResults = @(@{ Success = $false; Error = 'unrecognized arguments: --client-id' })
    $id = [guid]::NewGuid().ToString()
    Connect-AzureManagedIdentity $id
    ($script:mockAzCalls[1] -join ' ') | Should -Be "login --identity --username $id"
  }

  It 'keeps the original login error without legacy fallback on <reason>' -ForEach @(
    @{ reason = 'Azure CLI timed out' }
    @{ reason = 'identity unavailable' }
  ) {
    $script:mockLoginResults = @(@{ Success = $false; Error = $reason })
    { Connect-AzureManagedIdentity ([guid]::NewGuid().ToString()) } | Should -Throw "*$reason*"
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'does not substitute a wildcard on TLS verification failure' {
    function Resolve-DnsName { [CmdletBinding()] param([string]$Name) if ($Name) { @{ IPAddress = '192.0.2.1' } } }
    $script:lookupError = 'CERTIFICATE_VERIFY_FAILED'
    { Get-MatchedCertificate 'api.contoso.com' 'test-vault' 'star' } | Should -Throw '*TLS validation failed*'
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'stops when system-assigned identity login fails' {
    $script:mockLoginResults = @(@{ Success = $false; Error = 'identity unavailable' })
    { Connect-AzureManagedIdentity } | Should -Throw '*login*failed*'
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'clears outstanding PFX bytes and disposes the mutex when acquired=<owned>' -ForEach @(
    @{ owned = $true }
    @{ owned = $false }
  ) {
    $mutex = [Threading.Mutex]::new($owned)
    $handle = $mutex.SafeWaitHandle
    $bytes = [byte[]](1, 2, 3)
    $buffers = @{ first = $bytes }
    Close-RenewalRun $mutex $owned $buffers
    $buffers.Count | Should -Be 0
    $bytes | Should -Be @(0, 0, 0)
    $handle.IsClosed | Should -BeTrue
  }

  Context 'CCS configuration' {
    BeforeEach {
      $script:providerError = $false
      $script:provider = $null
    }

    It 'allows explicitly disabled CCS' {
      $script:provider = @{ Enabled = $false }
      (Get-IisCertificateProvider).Enabled | Should -BeFalse
    }

    It 'does not switch to store mode on a provider failure' {
      $script:providerError = $true
      { Get-IisCertificateProvider } | Should -Throw '*Provider query failed*'
    }

    It 'stops on a provider null reference if the CCS role is installed or unknown' {
      $script:providerError = 'NullReference'
      $script:ccsFeature = @{ InstallState = 'Installed' }
      { Get-IisCertificateProvider } | Should -Throw '*could not be confirmed absent*'
      $script:ccsFeature = $null
      { Get-IisCertificateProvider } | Should -Throw '*could not be confirmed absent*'
    }

    It 'rejects a missing provider result or missing enabled store path' {
      { Get-IisCertificateProvider } | Should -Throw '*Cannot determine*'
      $script:provider = @{ Enabled = $true; CertStoreLocation = ' ' }
      { Get-IisCertificateProvider } | Should -Throw '*path is missing*'
    }
  }

  Context 'IIS rollback with a disposable config file' {
    BeforeEach {
      $script:SslFlagCcs = 2
      $script:SslFlagSni = 1
      $script:CcsPath = ''
      $script:backupDir = $TestDrive
      $script:appHostConfig = Join-Path $TestDrive 'active.config'
      Set-Content -LiteralPath (Join-Path $TestDrive 'applicationHost.config') -Value 'original'
      Set-Content -LiteralPath $script:appHostConfig -Value 'changed'
      $script:backedUpCcsFiles = @()
      $script:writtenCcsFiles = @()
      $script:importedThumbprints = @()
      $script:importedCaThumbprints = @()
      $script:touchedBindings = @(@{
        Site = 'API'; HostName = 'api.contoso.com'; BindingInformation = '*:8443:api.contoso.com'
        SslFlags = 1; Thumbprint = 'AB'; StoreName = 'WebHosting'; AddedThumbprint = 'CD'
      })
      $script:liveBindings = @(
        [pscustomobject]@{ bindingInformation = '*:443:api.contoso.com'; certificateHash = 'EF' }
        [pscustomobject]@{
          bindingInformation = '*:8443:api.contoso.com'; sslFlags = 1
          certificateHash = 'CD'; certificateStoreName = 'My'
        }
      )
      $script:liveBindings[1] | Add-Member ScriptMethod AddSslCertificate {
        $this.certificateHash = $args[0]
        $this.certificateStoreName = $args[1]
      }
    }

    It 'restores the original certificate and store on the exact port' {
      Invoke-Rollback
      Get-Content -LiteralPath $script:appHostConfig | Should -Be 'changed'
      $script:liveBindings[1].certificateHash | Should -Be 'AB'
      $script:liveBindings[1].certificateStoreName | Should -Be 'WebHosting'
      $script:liveBindings[0].certificateHash | Should -Be 'EF'
    }

    It 'removes a new association if there was originally no certificate' {
      $script:touchedBindings[0].Thumbprint = ''
      $script:liveBindings[1] | Add-Member ScriptMethod RemoveSslCertificate { $this.certificateHash = $null }
      Invoke-Rollback
      $script:liveBindings[1].certificateHash | Should -BeNullOrEmpty
    }

    It 'reports incomplete rollback when HTTP.sys does not retain the original certificate' {
      $script:liveBindings[1].certificateStoreName = 'WebHosting'
      $script:liveBindings[1] | Add-Member ScriptMethod AddSslCertificate { } -Force
      { Invoke-Rollback } | Should -Throw '*incomplete*association was not restored*'
    }

    It 'reports incomplete rollback if only the thumbprint is restored' {
      $script:liveBindings[1] | Add-Member ScriptMethod AddSslCertificate { $this.certificateHash = $args[0] } -Force
      { Invoke-Rollback } | Should -Throw '*incomplete*store was not restored*'
    }

    It 'does not overwrite IIS config on an installation failure before binding changes' {
      $script:touchedBindings = @()
      Invoke-Rollback
      Get-Content -LiteralPath $script:appHostConfig | Should -Be 'changed'
    }
  }

  It 'does not try a wildcard when access is denied' {
    $script:lookupError = 'Forbidden'
    { Get-MatchedCertificate 'api.contoso.com' 'test-vault' 'star-contoso-com' } |
      Should -Throw '*Access denied*'
    $script:mockAzCalls.Count | Should -Be 1
  }

  It 'rejects <reason> rather than substituting the fallback' -ForEach @(
    @{ reason = 'wrong SAN'; dns = 'other.contoso.com'; startDay = -1; endDay = 30; expected = '*DNS SAN*' }
    @{ reason = 'expired certificate'; dns = 'api.contoso.com'; startDay = -10; endDay = -1; expected = '*not currently valid*' }
    @{ reason = 'future certificate'; dns = 'api.contoso.com'; startDay = 1; endDay = 10; expected = '*not currently valid*' }
  ) {
    $cert = Get-TestCertificate $dns $startDay $endDay
    try {
      $script:mockCertificates['api-contoso-com'] = [Convert]::ToBase64String($cert.RawData)
      { Get-MatchedCertificate 'api.contoso.com' 'test-vault' 'star-contoso-com' } | Should -Throw $expected
      $script:mockAzCalls.Count | Should -Be 1
    } finally { $cert.Dispose() }
  }

  It 'reads a shared fallback only once and excludes uncovered hosts' {
    $cert = Get-TestCertificate '*.contoso.com'
    try {
      $script:mockCertificates['star-contoso-com'] = [Convert]::ToBase64String($cert.RawData)
      $names = 'api.contoso.com', 'admin.contoso.com', 'v2.api.contoso.com'
      $matchesByHost = Get-MatchedCertificate $names 'test-vault' 'star-contoso-com'
      @($matchesByHost.Keys | Sort-Object) | Should -Be @('admin.contoso.com', 'api.contoso.com')
      @($script:mockAzCalls | Where-Object { $_ -contains 'star-contoso-com' }).Count | Should -Be 1
    } finally { $cert.Dispose() }
  }

  Context 'Renewal decisions across two HTTPS bindings' {
    BeforeEach {
      $script:SslFlagSni = 1
      $script:SslFlagCcs = 2
      $script:ExpiryWarningDays = 14
      $script:store = [pscustomobject]@{
        Certificates = @([pscustomobject]@{ Thumbprint = 'AB'; HasPrivateKey = $true })
        Closed = $false
      }
      $script:store | Add-Member ScriptMethod Open { if ($args[0] -ne 'ReadOnly') { throw 'Unexpected write' } }
      $script:store | Add-Member ScriptMethod Close { $this.Closed = $true }
      function Get-MachineStore { $script:store }
      $script:wantedByHost = @{ 'api.contoso.com' = @{ Thumbprint = 'AB'; Days = 30 } }
      $script:sites = @(
        @{ HostName = 'api.contoso.com'; Protocol = 'https'; Thumbprint = 'AB'; SslFlags = 1 }
        @{ HostName = 'api.contoso.com'; Protocol = 'https'; Thumbprint = 'AB'; SslFlags = 1 }
        @{ HostName = 'api.contoso.com'; Protocol = 'http'; SslFlags = 0 }
      )
    }

    It 'does nothing when both bindings are current and closes the store' {
      @(Get-StaleCertificateHostname $sites $wantedByHost).Count | Should -Be 0
      $script:store.Closed | Should -BeTrue
    }

    It 'renews for <reason>' -ForEach @(
      @{ reason = 'second binding on old thumbprint'; thumb = 'CD'; flags = 1; hasKey = $true }
      @{ reason = 'second binding missing SNI'; thumb = 'AB'; flags = 0; hasKey = $true }
      @{ reason = 'installed certificate missing its key'; thumb = 'AB'; flags = 1; hasKey = $false }
    ) {
      $sites[1].Thumbprint = $thumb
      $sites[1].SslFlags = $flags
      $script:store.Certificates[0].HasPrivateKey = $hasKey
      @(Get-StaleCertificateHostname $sites $wantedByHost) | Should -Be @('api.contoso.com')
    }

    It 'checks both CCS flags and the file for <reason>' -ForEach @(
      @{ reason = 'current CCS'; flags = 3; disk = 'AB'; countExpected = 0 }
      @{ reason = 'missing SNI'; flags = 2; disk = 'AB'; countExpected = 1 }
      @{ reason = 'missing CCS'; flags = 1; disk = 'AB'; countExpected = 1 }
      @{ reason = 'outdated file'; flags = 3; disk = 'CD'; countExpected = 1 }
    ) {
      $sites[0].SslFlags = 3
      $sites[1].SslFlags = $flags
      $script:diskThumb = $disk
      Mock Get-PfxThumbprint { $script:diskThumb }
      @(Get-StaleCertificateHostname $sites $wantedByHost -CcsPath $TestDrive).Count | Should -Be $countExpected
      Should -Invoke Get-PfxThumbprint -Times 1 -Exactly -ParameterFilter {
        $Path -eq (Join-Path $TestDrive 'api.contoso.com.pfx')
      }
    }
  }

  It 'always authenticates as the system-assigned identity instead of trusting a cached CLI account' {
    Connect-AzureManagedIdentity

    $script:mockAzCalls.Count | Should -Be 1
    ($script:mockAzCalls[0] -join ' ') | Should -Be 'login --identity'
  }

  It 'authenticates with the requested user-assigned identity' {
    Connect-AzureManagedIdentity -ClientId '00000000-0000-0000-0000-000000000001'

    $script:mockAzCalls.Count | Should -Be 1
    ($script:mockAzCalls[0] -join ' ') | Should -Be 'login --identity --client-id 00000000-0000-0000-0000-000000000001'
  }

  It 'captures native stdout and stderr separately and preserves the exit code' {
    $success = Invoke-Native -FilePath $env:ComSpec -ArgumentList @('/d', '/c', 'echo', 'native-output')
    $success.Success | Should -BeTrue
    $success.Text | Should -Be 'native-output'

    $failure = Invoke-Native -FilePath $env:ComSpec -ArgumentList @('/d', '/c', 'echo native-error 1>&2 & exit /b 7')
    $failure.Success | Should -BeFalse
    $failure.ExitCode | Should -Be 7
    $failure.Error | Should -Match 'native-error'
  }

  It 'normalizes byte and string certificate hashes' {
    (Get-BindingThumbprint ([byte[]](0x0A, 0xBC, 0x01))) | Should -Be '0ABC01'
    (Get-BindingThumbprint '0a-bc-01') | Should -Be '0ABC01'
    (Get-BindingThumbprint @(10, 188, 1)) | Should -Be '0ABC01'
    (Get-BindingThumbprint @(256)) | Should -Be ''
    (Get-BindingThumbprint $null) | Should -Be ''
  }

  It 'parses DNS SAN values and rejects malformed DER' {
    $dnsBytes = [Text.Encoding]::ASCII.GetBytes('api.contoso.com')
    $sanData = [byte[]](@(0x30, ($dnsBytes.Length + 2), 0x82, $dnsBytes.Length) + $dnsBytes)
    (Get-DnsNamesFromSanData -Data $sanData) | Should -Contain 'api.contoso.com'
    { Get-DnsNamesFromSanData -Data ([byte[]](0x31, 0x00)) } | Should -Throw
  }

  It 'matches exact and one-label wildcard SANs only' {
    (Test-CertificateCoversHost -DnsNames @('API.Contoso.com') -HostName 'api.contoso.com') | Should -BeTrue
    (Test-CertificateCoversHost -DnsNames @('*.contoso.com') -HostName 'api.contoso.com') | Should -BeTrue
    (Test-CertificateCoversHost -DnsNames @('*.contoso.com') -HostName 'contoso.com') | Should -BeFalse
    (Test-CertificateCoversHost -DnsNames @('*.contoso.com') -HostName 'v2.api.contoso.com') | Should -BeFalse
  }

  It 'keeps IPv6 binding information intact while extracting the host header' {
    $script:mockWebsites = @(
      [PSCustomObject]@{
        Name = 'api'
        bindings = [PSCustomObject]@{
          Collection = @(
            [PSCustomObject]@{
              bindingInformation = '[2001:db8::1]:443:api.contoso.com'
              protocol = 'https'
              sslFlags = 1
              certificateHash = [byte[]](0x01, 0x02)
            }
          )
        }
      }
    )

    $binding = @(Get-IisHostBinding)
    $binding.Count | Should -Be 1
    $binding[0].HostName | Should -Be 'api.contoso.com'
    $binding[0].BindingInformation | Should -Be '[2001:db8::1]:443:api.contoso.com'
    $binding[0].Thumbprint | Should -Be '0102'
  }

  It 'deduplicates HTTPS names, keeps multiple bindings, and skips HTTP-only hosts' {
    $bindings = @(
      [PSCustomObject]@{ HostName = 'api.contoso.com'; Protocol = 'https' }
      [PSCustomObject]@{ HostName = 'api.contoso.com'; Protocol = 'https' }
      [PSCustomObject]@{ HostName = 'api.contoso.com'; Protocol = 'http' }
      [PSCustomObject]@{ HostName = 'admin.contoso.com'; Protocol = 'https' }
      [PSCustomObject]@{ HostName = 'legacy.contoso.com'; Protocol = 'http' }
    )

    $summary = Get-IisHostSummary -Bindings $bindings
    $summary.HttpsHostNames | Should -Be @('admin.contoso.com', 'api.contoso.com')
    $summary.HttpOnlyNames | Should -Be @('legacy.contoso.com')
    (@($bindings | Where-Object { $_.HostName -eq 'api.contoso.com' -and $_.Protocol -eq 'https' })).Count | Should -Be 2
  }

  It 'reads a password-protected PFX with a SecureString and rejects a wrong password' {
    $certificate = Get-TestCertificate -DnsName @('api.contoso.com')
    $securePassword = Get-TestSecureString 'test-only-password'
    $wrongPassword = Get-TestSecureString 'wrong-password'
    $pfxPath = Join-Path $TestDrive 'renewal-test.pfx'
    try {
      $pfx = $certificate.Export(
        [System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12,
        'test-only-password'
      )
      $passwordlessPfx = $certificate.Export(
        [System.Security.Cryptography.X509Certificates.X509ContentType]::Pkcs12,
        [string]::Empty
      )
      [IO.File]::WriteAllBytes($pfxPath, $pfx)

      (Get-PfxThumbprint -Path $pfxPath -SecurePassword $securePassword) | Should -Be $certificate.Thumbprint
      (Get-PfxThumbprint -Path $pfxPath -SecurePassword $wrongPassword) | Should -Be ''
      { Assert-RenewalPfx $passwordlessPfx $certificate.Thumbprint } | Should -Throw '*chain validation failed*'
      { Assert-RenewalPfx $passwordlessPfx ('0' * 40) } | Should -Throw '*does not match*'
      { Assert-RenewalPfx ([byte[]](0x01, 0x02)) $certificate.Thumbprint } | Should -Throw '*Could not import*'
    } finally {
      if ($pfx) { [Array]::Clear($pfx, 0, $pfx.Length) }
      if ($passwordlessPfx) { [Array]::Clear($passwordlessPfx, 0, $passwordlessPfx.Length) }
      $securePassword.Dispose()
      $wrongPassword.Dispose()
      $certificate.Dispose()
    }
  }

  It 'prefers the exact Key Vault certificate and falls back only when it is missing' {
    $exactCertificate = Get-TestCertificate -DnsName @('api.contoso.com')
    $wildcardCertificate = Get-TestCertificate -DnsName @('*.contoso.com')
    $script:mockCertificates = @{
      'api-contoso-com' = [Convert]::ToBase64String($exactCertificate.RawData)
      'star-contoso-com' = [Convert]::ToBase64String($wildcardCertificate.RawData)
    }
    try {
      $exact = Get-MatchedCertificate -ServerNames @('api.contoso.com') -VaultName 'test-vault' -WildcardCertName 'star-contoso-com'
      $exact['api.contoso.com'].CertName | Should -Be 'api-contoso-com'

      $script:mockCertificates.Remove('api-contoso-com')
      $fallback = Get-MatchedCertificate -ServerNames @('api.contoso.com') -VaultName 'test-vault' -WildcardCertName 'star-contoso-com'
      $fallback['api.contoso.com'].CertName | Should -Be 'star-contoso-com'
    } finally {
      $exactCertificate.Dispose()
      $wildcardCertificate.Dispose()
    }
  }
}

Describe 'Offline command-line entry point' {
  BeforeAll {
    # Exercise parameter binding and dispatch without loading any real host or CLI implementations.
    $statements = foreach ($node in $scriptAst.EndBlock.Statements) {
      if ($node -isnot [FunctionDefinitionAst]) { $node.Copy() }
    }
    $body = [StatementBlockAst]::new($scriptAst.Extent, [StatementAst[]]$statements, $null)
    $entry = [ScriptBlockAst]::new($scriptAst.Extent, $scriptAst.ParamBlock.Copy(), $body, $false).GetScriptBlock()
    function Invoke-RenewalRun {
      param($Options, $RunTimer, $ClientId, [switch]$NoBindingCreate, [switch]$JsonLog, [switch]$EventLog)
      if (!$Options.DryRun) { throw 'Expected preview' }
      [pscustomobject]@{
        Options = $Options
        ClientId = $ClientId
        Structured = $JsonLog -and $EventLog
        Budget = $script:runLimitSeconds
        Timeout = $script:cliTimeout
      }
    }
  }

  It 'forwards preview, identity, monitoring and timeout settings to the run' {
    $id = [guid]::NewGuid().ToString()
    $run = & $entry -KeyVaultName test-vault -ClientId $id -DryRun -VerifyExistingCertificates `
      -JsonLog -EventLog -ExecutionTimeoutMinutes 12 -AzureCliTimeoutSeconds 17
    $run.Options.KeyVaultName | Should -Be 'test-vault'
    $run.Options.VerifyExistingCertificates | Should -BeTrue
    $run.ClientId | Should -Be $id
    $run.Structured | Should -BeTrue
    $run.Budget | Should -Be 720
    $run.Timeout | Should -Be 17
  }

  It 'preserves terminating errors for callers not requesting exit codes' {
    { & $entry } | Should -Throw '*Expected preview*'
  }
}
