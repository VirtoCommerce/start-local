# start.ps1 end to end after the preflight, with the Docker, dotnet and platform calls mocked: the HTTPS path of a Docker
# platform, the exit contract and the note of a skipped platform; and start.ps1 and stop.ps1 in the roles of a services
# stack and of a platform stack (a scratch services folder with a platform folder beside it).
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    function script:New-PrebuiltPlatformFolder {
        $path = Join-Path $TestDrive "platform-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $path
        Set-Content -LiteralPath (Join-Path $path 'VirtoCommerce.Platform.Web.dll') -Value 'x'
        $path
    }

    # A platform that answers every call of start.ps1 and accepts admin with the seeded password. The calls that matter for
    # the order checks are recorded in $global:StartScriptCalls (a global: mock bodies run outside this script scope).
    function script:Mock-StartScriptPlatform {
        $global:StartScriptCalls = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-Preflight { }
        # An argument with a space is recorded in brackets: several services in one argument are an error to Compose.
        Mock Invoke-DockerCompose { $global:StartScriptCalls.Add("compose $(@($args | ForEach-Object { if ("$_" -match ' ') { "[$_]" } else { $_ } }) -join ' ')"); $global:LASTEXITCODE = 0 }
        Mock Invoke-DockerCompose { 'vc-db', 'vc-platform-web', 'vc-frontend'; $global:LASTEXITCODE = 0 } -ParameterFilter { $args -contains '--services' }
        Mock Get-ServiceState { [pscustomobject]@{ Id = 'abc'; RestartCount = 0; Status = 'running'; StartedAt = '2026-12-28T12:00:00Z'; Problem = $null } }
        Mock Get-DockerEngineWarning { }
        Mock Get-UninstalledModuleIds { , [string[]]@() }
        Mock Get-PackageSwitchReport { [pscustomobject]@{ Warnings = [string[]]@(); IsCompared = $false } }
        Mock Set-PackageSwitchReported { }
        Mock Get-ModulesSyncResult { [pscustomobject]@{ Lines = [string[]]@(); Failed = $false } }
        Mock Wait-StartingServers { }
        Mock Watch-Url-Up { $global:StartScriptCalls.Add('platform ready'); $true }
        Mock Start-Sleep { }
        Mock Get-SampleDataState { 'Undefined' }
        Mock Get-AuthToken { if ($Password -ceq 'store') { 'tok' } else { $null } }
        Mock Start-SourcePlatform { 4242 }
        Mock Stop-SourcePlatform { $false }
        Mock Sync-DevCertificate { $global:StartScriptCalls.Add('export'); $false }
        Mock Copy-DevCertificateToVolume { $global:StartScriptCalls.Add("copy $VolumeName $ProjectName") }
        Mock Test-DevCertificateTrusted { $true }
        # The Compose of a platform stack's start (P19), the resolver (S11), the certificate check of start (S11: the mocked
        # export writes nothing) and the CA fingerprint, read in the folder the call runs in (S14).
        Mock Get-ComposeVersion { '2.40.3' }
        Mock Test-HostnameLoopback { $true }
        Mock Test-DevCertificateCoversHostname { $true }
        Mock Get-ElasticsearchCaFingerprint { $global:StartScriptCalls.Add("fingerprint $((Get-Location).ProviderPath)"); 'ab' * 32 }
        Mock Invoke-PlatformApi { [pscustomobject]@{ installedModules = @(1..3 | ForEach-Object { [pscustomobject]@{ id = "Module$_"; version = '3.0.0' } }) } } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/systeminfo' }
        Mock Invoke-PlatformApi { } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/errors' }
        Mock Invoke-PlatformApi { [pscustomobject]@{ succeeded = $true } } -ParameterFilter { "$Uri" -like '*/users/admin/resetpassword' }
        Mock Invoke-PlatformApi { [pscustomobject]@{ id = 'notification-1' } } -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }
        Mock Invoke-PlatformApi { [pscustomobject]@{ notifyEvents = [pscustomobject]@{ errorCount = 0; finished = '2026-11-10T00:00:00Z' } } } -ParameterFilter { "$Uri" -like '*/pushnotifications' }
    }

    $script:ServicesFiles = @(
        'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
        'docker-compose/elasticsearch.yml', 'docker-compose/services-elasticsearch.yml', 'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
    )
    $script:TenantFiles = @(
        'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/https.yml', 'docker-compose/shared-elasticsearch.yml',
        'docker-compose/shared-redis.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'
    )
    $script:StackRoots = [System.Collections.Generic.List[string]]::new()

    # A services folder "svc" and a platform folder "tenant" beside it, each with the payload (start.ps1, stop.ps1 and the
    # compose files) and the .env of New-SharedStackFixture. The services stack is started already (the P5 keys are set,
    # unless -ServicesEnv blanks them); the tenant has the S9 values of its project (-PlatformEnv overrides them).
    function script:New-StartStacks {
        param([string[]]$ServicesFiles = $script:ServicesFiles, [string[]]$PlatformFiles = $script:TenantFiles, [hashtable]$PlatformEnv = @{}, [hashtable]$ServicesEnv = @{})

        $servicesValues = @{ COMPOSE_PROJECT_NAME = 'svc'; SERVICES_NETWORK_NAME = 'svc-shared'; SERVICES_CERTS_VOLUME = 'svc_certs' }
        foreach ($key in $ServicesEnv.Keys) { $servicesValues[$key] = $ServicesEnv[$key] }
        $platformValues = @{
            COMPOSE_PROJECT_NAME = 'tenant'
            PLATFORM_HOSTNAME    = 'tenant.dev.internal'
            DB_NAME              = 'VirtoCommerce_tenant'
            SEARCH_SCOPE         = 'tenant'
            REDIS_CHANNEL        = 'VirtoCommerceChannel-tenant'
            PLATFORM_PORT        = '8091'
        }
        foreach ($key in $PlatformEnv.Keys) { $platformValues[$key] = $PlatformEnv[$key] }
        $fixture = New-SharedStackFixture $ServicesFiles $PlatformFiles $platformValues $servicesValues
        $script:StackRoots.Add($fixture.Root)
        $tenantFolder = Join-Path $fixture.Root 'tenant'
        Move-Item -LiteralPath $fixture.PlatformFolder -Destination $tenantFolder
        foreach ($folder in $fixture.ServicesFolder, $tenantFolder) {
            Copy-Payload -Root (Get-TestRepositoryRoot) -Destination $folder
        }
        [pscustomobject]@{ Root = $fixture.Root; ServicesFolder = $fixture.ServicesFolder; PlatformFolder = $tenantFolder }
    }

    # Registers a stack $Name (its folder exists) in the services folder, with the given Redis database.
    function script:Add-StartRegistration {
        param([string]$ServicesFolder, [string]$Name, [int]$RedisDatabase = 0)

        $folder = Join-Path (Split-Path -Parent $ServicesFolder) $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        $table = @{
            COMPOSE_PROJECT_NAME = $Name; PLATFORM_HOSTNAME = "$Name.dev.internal"; DB_NAME = "VirtoCommerce_$Name"; SEARCH_SCOPE = $Name
            REDIS_CHANNEL = "VirtoCommerceChannel-$Name"; REDIS_DATABASE = [string]$RedisDatabase; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = $Name
        }
        Write-StackRegistration $ServicesFolder (New-StackRegistration $table ([string[]]@('docker-compose/shared-redis.yml')) $folder $Name)
        $folder
    }

    function script:Invoke-StopScript {
        param([Parameter(Mandatory)][string]$Folder, [switch]$IgnoreStacks)
        $global:LASTEXITCODE = 0
        $arguments = @{ solutionFolder = $Folder }
        if ($IgnoreStacks) {
            $arguments['ignoreStacks'] = $true
        }
        $output = & (Join-Path $Folder 'stop.ps1') @arguments *>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }

    function script:Invoke-StartScript {
        param([Parameter(Mandatory)][string]$Folder, [switch]$InstallSampleData, [switch]$Interactive)
        $global:LASTEXITCODE = 0
        $arguments = @{ solutionFolder = $Folder; installSampleData = $InstallSampleData }
        if ($Interactive) {
            Mock Test-NonInteractive { $false }
        }
        else {
            $arguments['nonInteractive'] = $true
        }
        $output = & (Join-Path $Folder 'start.ps1') @arguments *>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}

AfterAll {
    Remove-Variable -Name StartScriptCalls, StartScriptServicesFolder, StartScriptStates -Scope Global -ErrorAction Ignore
    foreach ($root in $script:StackRoots) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Ignore
    }
}

Describe 'start.ps1' -Tag 'Unit' {
    BeforeEach {
        Mock-StartScriptPlatform
    }

    Context 'HTTPS with a Docker platform' {
        It 'exports the dev certificate and copies it into the certificates volume before up, prints the trust steps, and exits 0' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml' -Values @{ VOLUME_PREFIX = 'acme' }
            $projectName = Get-SolutionProjectName -Document (Read-EnvFile (Join-Path $folder '.env')) -SolutionFolder $folder
            # `dotnet dev-certs https --check --trust` exits 1 for an untrusted certificate; start.ps1 must not pass that on.
            Mock Test-DevCertificateTrusted { $global:LASTEXITCODE = 1; $false }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            @($global:StartScriptCalls) | Should -Be @('export', "copy acme_certs $projectName", 'compose up -d --remove-orphans', 'platform ready')
            $run.Output | Should -BeLike '*dotnet dev-certs https --trust*'
            $run.Output | Should -BeLike '*sudo update-ca-certificates*'
            $run.Output | Should -BeLike '*docker compose cp es-setup:/usr/share/elasticsearch/config/certs/ca/ca.crt ./ca.crt*'
            $run.Output | Should -BeLike '*Platform       https://localhost:8090*'
            Should -Invoke Test-DevCertificateTrusted -Times 1 -Exactly -ParameterFilter { $SolutionFolder -ceq $folder }
        }

        It 'prints neither the trust steps nor the Elasticsearch CA hint for a trusted certificate' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml'

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -Not -BeLike '*dotnet dev-certs https --trust*'
            $run.Output | Should -Not -BeLike '*es-setup:/usr/share/elasticsearch/config/certs/ca/ca.crt*'
        }

        # up -d leaves a running container alone when only a file in its volume changed, so it would keep the old certificate.
        It 'restarts the containers that serve the certificate after up when it changed: <Label>' -ForEach @(
            @{ Label = 'platform and storefront'; Extra = @('docker-compose/platform.yml', 'docker-compose/frontend.yml'); Expected = @('sync', 'compose up -d --remove-orphans vc-db vc-platform-web', 'compose restart vc-platform-web', 'compose up -d --no-deps vc-frontend') }
            @{ Label = 'platform only'; Extra = @('docker-compose/platform.yml'); Expected = @('sync', 'compose up -d --remove-orphans', 'compose restart vc-platform-web') }
        ) {
            $folder = New-TestSolutionFolder -ComposeFiles (@('docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml') + $Extra)
            Mock Sync-DevCertificate { $global:StartScriptCalls.Add('sync'); $true }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            @($global:StartScriptCalls | Where-Object { $_ -like 'sync*' -or $_ -like 'compose up*' -or $_ -like 'compose restart*' }) |
                Should -Be $Expected
        }

        # The storefront's nginx resolves the platform once, when it starts.
        It 'restarts a storefront that has run since before the platform''s last start' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'
            Mock Get-ServiceState { [pscustomobject]@{ Id = 'front'; RestartCount = 0; Status = 'running'; StartedAt = '2026-12-28T11:00:00Z'; Problem = $null } } -ParameterFilter { $Service -ceq 'vc-frontend' }

            (Invoke-StartScript $folder).ExitCode | Should -Be 0

            @($global:StartScriptCalls)[-1] | Should -BeExactly 'compose restart vc-frontend'
        }

        It 'starts the storefront only when the platform is ready, so that Compose does not wait for it' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'

            (Invoke-StartScript $folder).ExitCode | Should -Be 0

            @($global:StartScriptCalls) | Should -Be @('compose up -d --remove-orphans vc-db vc-platform-web', 'platform ready', 'compose up -d --no-deps vc-frontend')
        }

        It 'does not start the storefront when the platform does not become ready, and says so' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'
            Mock Watch-Url-Up { $false }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*did not become ready*storefront is not started*'
            Should -Invoke Invoke-DockerCompose -Times 0 -ParameterFilter { $args -contains '--no-deps' }
        }

        It 'restarts nothing when the certificate did not change' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'

            (Invoke-StartScript $folder).ExitCode | Should -Be 0

            Should -Invoke Invoke-DockerCompose -Times 0 -ParameterFilter { $args -contains 'restart' }
        }

        It 'exits 1 when the restart after a certificate change fails' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml'
            Mock Sync-DevCertificate { $true }
            Mock Invoke-DockerCompose { $global:LASTEXITCODE = 3 } -ParameterFilter { $args -contains 'restart' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*docker compose restart failed with exit code 3*'
        }

        It 'prints no trust steps when the certificate is trusted' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml'

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            Should -Invoke Sync-DevCertificate -Times 1 -Exactly
            $run.Output | Should -Not -BeLike '*dotnet dev-certs https --trust*'
        }

        It 'does not touch the certificate in HTTP mode' {
            $folder = New-TestSolutionFolder

            (Invoke-StartScript $folder).ExitCode | Should -Be 0

            Should -Invoke Sync-DevCertificate -Times 0
            Should -Invoke Copy-DevCertificateToVolume -Times 0
            Should -Invoke Test-DevCertificateTrusted -Times 0
        }

        It 'prints the kibana_system warning of es-setup and exits 1: nothing else tells that Kibana cannot sign in' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml', 'docker-compose/kibana.yml'
            Mock Get-KibanaPasswordWarning { $script:KibanaPasswordFailedWarning }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*The non-interactive run failed:*'
            $run.Output | Should -BeLike '*es-setup gave up setting the kibana_system password*'
            Should -Invoke Get-KibanaPasswordWarning -Times 1 -Exactly -ParameterFilter { $ComposeFiles -ccontains 'docker-compose/kibana.yml' }
        }

        It 'warns but exits 0 while the kibana_system record is still pending: it may still settle' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml', 'docker-compose/kibana.yml'
            Mock Get-KibanaPasswordWarning { 'es-setup has not set the kibana_system password yet, so Kibana cannot sign in until it does.' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            $run.Output | Should -BeLike '*has not set the kibana_system password yet*'
        }

        It 'exits 1 and does not start the stack when the certificate cannot be copied into the volume' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml'
            Mock Copy-DevCertificateToVolume { throw [System.InvalidOperationException]::new('docker cp failed') }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*docker cp failed*'
            Should -Invoke Invoke-DockerCompose -Times 0 -ParameterFilter { $args -contains 'up' }
        }
    }

    Context 'exit contract after the preflight' {
        It 'exits 1 and checks nothing on the platform when docker compose up fails, showing what Compose printed' {
            $folder = New-TestSolutionFolder
            # A stderr line of a native command arrives through 2>&1 as an ErrorRecord in the output.
            Mock Invoke-DockerCompose {
                'Container acme-vc-db-1  Creating'
                [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('port is already allocated'), 'NativeCommandError', 'NotSpecified', $null)
                $global:LASTEXITCODE = 17
            } -ParameterFilter { $args -contains 'up' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*┌ Starting the Docker services*Container acme-vc-db-1  Creating*port is already allocated*docker compose up failed with exit code 17*└ Failed*· Failed with errors in*'
            $run.Output | Should -Not -BeLike '*· Done*'
            Should -Invoke Watch-Url-Up -Times 0
            Should -Invoke Get-AuthToken -Times 0
        }

        It 'holds back what Compose prints when up succeeds, and ends with Done' {
            $folder = New-TestSolutionFolder
            Mock Invoke-DockerCompose { '[+] up 1/1'; $global:LASTEXITCODE = 0 } -ParameterFilter { $args -contains 'up' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -Not -BeLike '*`[+`] up 1/1*'
            $run.Output | Should -BeLike '*┌ Starting the Docker services*└ Completed*┌ Checking installed modules*└ Completed*· Done in*'
            # One colour per meaning: the steps carry none (the output is not a terminal here).
            $run.Output.Contains([string][char]27) | Should -BeFalse
        }

        # The sample data runs through the modules' importers: with a failed module it would import partway, and the
        # platform marks it imported anyway. So the run stops there, and the admin password stays as it was.
        It 'stops before the sample data and the admin password when the installed modules check fails' {
            $folder = New-TestSolutionFolder
            Mock Invoke-PlatformApi { [pscustomobject]@{ id = 'Module1'; version = '3.0.0'; validationErrors = @('Module dependency Module2 3.0.0 is not installed') } } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/errors' }

            $run = Invoke-StartScript $folder -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*The installed modules check failed, so the sample data and the admin password are skipped*'
            # Outside Development the platform gives no reason in diagnostics/errors; its log has it.
            $run.Output | Should -BeLike '*docker compose logs vc-platform-web*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/sampledata/*' -or "$Uri" -like '*/users/admin/resetpassword' }
        }

        It 'calls the platform on 127.0.0.1 only, and asks Docker about the platform''s own service during the wait' {
            Mock Get-ServiceLogTail { 'log line' }
            Mock Watch-Url-Up { $null = & $GetRestartCount; $null = & $OnFailureLog; $true }

            $run = Invoke-StartScript (New-TestSolutionFolder) -InstallSampleData

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Should -Invoke Get-ServiceState -ParameterFilter { $Service -ceq 'vc-platform-web' }
            Should -Invoke Get-ServiceLogTail -Times 1 -Exactly -ParameterFilter { $Service -ceq 'vc-platform-web' }
            Should -Invoke Get-AuthToken -Times 0 -ParameterFilter { $AppAuthUrl -notlike 'http*://127.0.0.1:*' }
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -notlike 'http*://127.0.0.1:*' }
            foreach ($path in 'diagnostics/systeminfo', 'sampledata/autoinstall', 'users/admin/resetpassword') {
                Should -Invoke Invoke-PlatformApi -Times 1 -ParameterFilter { "$Uri" -like "http*://127.0.0.1:*/$path" }
            }
        }

        It 'watches the platform''s container during every call, and shows its log when it ends' {
            Mock Get-ContainerEndReason { 'its container restarted' }
            Mock Get-ServiceLogTail { 'the end of the log' }
            # Asked during the run, as the calls do: the monitor reads start's own variables.
            Mock Invoke-PlatformApi {
                $global:StartScriptCalls.Add("$(& $Monitor.GetEndReason); $(& $Monitor.ShowLog)")
                [pscustomobject]@{ id = 'notification-1' }
            } -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }

            $run = Invoke-StartScript (New-TestSolutionFolder) -InstallSampleData

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { -not $Monitor }
            Should -Invoke Get-AuthToken -Times 0 -ParameterFilter { -not $Monitor }
            $global:StartScriptCalls | Should -Contain 'its container restarted; the end of the log'
        }

        It 'does not blame the password when the platform gives no answer to the sign-in' {
            Mock Get-AuthToken { throw [System.InvalidOperationException]::new('The platform gave no answer to POST /connect/token: its container restarted') }

            $run = Invoke-StartScript (New-TestSolutionFolder) -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*Could not sign in*its container restarted*'
            $run.Output | Should -Not -BeLike '*refused the sign-in*'
        }

        It 'does not set the admin password while an import may still be running: the import would overwrite it' {
            Mock Invoke-PlatformApi { throw [System.InvalidOperationException]::new('The platform gave no answer to POST /x: nothing came') } -ParameterFilter { "$Uri" -like '*/pushnotifications' }

            $run = Invoke-StartScript (New-TestSolutionFolder) -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*import may still be running*ADMIN_PASSWORD is not applied*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/resetpassword' }
        }

        It 'waits for an import of an earlier run before it sets the admin password' {
            # start asks, the import script asks, then once after each poll: it ends after the second one.
            $global:StartScriptStates = [System.Collections.Generic.Queue[string]]::new([string[]]@('Processing', 'Processing', 'Processing', 'Completed'))
            Mock Get-SampleDataState { $global:StartScriptStates.Dequeue() }
            Mock Invoke-PlatformApi { } -ParameterFilter { "$Uri" -like '*/pushnotifications' }

            $run = Invoke-StartScript (New-TestSolutionFolder)

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*already running*Applied ADMIN_PASSWORD*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/autoinstall' }
        }

        It 'does not set the admin password, and says why, when the platform does not say whether an import runs' {
            Mock Get-SampleDataState { throw [System.InvalidOperationException]::new('The platform gave no answer to GET /state: x') }

            $run = Invoke-StartScript (New-TestSolutionFolder)

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*no answer to GET /state*ADMIN_PASSWORD is not applied*Services:*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/resetpassword' }
        }

        It 'does not apply the admin password while an import it cannot see may run in a platform that was running already' {
            Mock Get-SampleDataState { 'Processing' }
            Mock Invoke-PlatformApi { } -ParameterFilter { "$Uri" -like '*/pushnotifications' }

            $run = Invoke-StartScript (New-TestSolutionFolder)

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*may still be running*ADMIN_PASSWORD is not applied*'
            $run.Output | Should -Not -BeLike '*Applied ADMIN_PASSWORD*'
        }

        # The state of an import that was cut off stays Processing for good, so every later start of a running platform gets here.
        It 'only warns about an import it cannot see when the platform accepts ADMIN_PASSWORD already, unless the run asked for one (<Asked>)' -ForEach @(
            @{ Asked = $false; ExitCode = 0 }, @{ Asked = $true; ExitCode = 1 }
        ) {
            Mock Get-SampleDataState { 'Processing' }
            Mock Get-AuthToken { if ($Password -ceq 's3cret') { 'tok' } }
            Mock Invoke-PlatformApi { } -ParameterFilter { "$Uri" -like '*/pushnotifications' }

            $run = Invoke-StartScript (New-TestSolutionFolder -Values @{ ADMIN_PASSWORD = 's3cret' }) -InstallSampleData:$Asked

            $run.ExitCode | Should -Be $ExitCode -Because $run.Output
            $run.Output | Should -BeLike '*may still be running*'
            $run.Output | Should -Not -BeLike '*Applied ADMIN_PASSWORD*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/resetpassword' }
        }

        It 'applies the admin password and succeeds when an import of an earlier run was cut off, and this run started the platform' {
            $global:StartScriptPolls = 0
            Mock Get-ServiceState { [pscustomobject]@{ Id = 'abc'; RestartCount = 0; Status = 'running'; StartedAt = [datetimeoffset]::UtcNow.ToString('o'); Problem = $null } }
            Mock Get-SampleDataState { 'Processing' }
            # The throw ends a wait that does not end by itself.
            Mock Invoke-PlatformApi { if ($global:StartScriptPolls++ -gt 20) { throw 'waits for ever' } } -ParameterFilter { "$Uri" -like '*/pushnotifications' }

            $run = Invoke-StartScript (New-TestSolutionFolder)

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*was interrupted*Applied ADMIN_PASSWORD*'
            Remove-Variable -Name StartScriptPolls -Scope Global
        }

        It 'prints the warning about an old Docker Engine' {
            Mock Get-DockerEngineWarning { 'Docker Engine 27 is old' }

            (Invoke-StartScript (New-TestSolutionFolder)).Output | Should -BeLike '*Docker Engine 27 is old*'
        }

        It 'warns, skips the platform checks and exits 1 when the platform does not become ready' {
            $folder = New-TestSolutionFolder
            Mock Watch-Url-Up { $false }

            $run = Invoke-StartScript $folder -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*The non-interactive run failed:*'
            $run.Output | Should -BeLike '*did not become ready*see the platform log: docker compose logs vc-platform-web*'
            Should -Invoke Get-AuthToken -Times 0
            Should -Invoke Invoke-PlatformApi -Times 0
        }

        It 'warns, carries on, and exits 1 when the sample data setup fails' {
            $folder = New-TestSolutionFolder
            Mock Invoke-PlatformApi { throw [System.Net.Http.HttpRequestException]::new('500 Internal Server Error') } -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }

            $run = Invoke-StartScript $folder -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*The non-interactive run failed:*'
            $run.Output | Should -BeLike '*Sample data setup failed; the solution is running anyway.*'
            $run.Output | Should -BeLike '*┌ Checking installed modules*Modules installed: 3*└ Completed*'
            Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }
        }

        It 'ends an interactive run whose sample data setup failed with "Done with warnings" and exits 0' {
            $folder = New-TestSolutionFolder
            Mock Invoke-PlatformApi { throw [System.Net.Http.HttpRequestException]::new('500 Internal Server Error') } -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }

            $run = Invoke-StartScript $folder -InstallSampleData -Interactive

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*┌ Installing sample data*500 Internal Server Error*└ Failed*· Done with warnings in*'
        }

        It 'stops with the lockout hint when the platform accepts no admin password' {
            $folder = New-TestSolutionFolder
            Mock Get-AuthToken { $null }

            $run = Invoke-StartScript $folder -InstallSampleData

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*refused the sign-in*locked for 15 minutes*'
            Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/diagnostics/*' -or "$Uri" -like '*/sampledata/*' -or "$Uri" -like '*/users/admin/resetpassword' }
        }

        It 'warns and exits 1 when the platform rejects the new admin password' {
            $folder = New-TestSolutionFolder
            Mock Invoke-PlatformApi { [pscustomobject]@{ succeeded = $false; errors = @('PasswordTooShort') } } -ParameterFilter { "$Uri" -like '*/users/admin/resetpassword' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*The non-interactive run failed:*'
            $run.Output | Should -BeLike '*The platform rejected the admin password*PasswordTooShort*'
            $run.Output | Should -Not -BeLike '*Admin password applied*'
        }
    }

    Context 'exit contract of an interactive run' {
        # A person reads the warnings; only an unattended caller needs the exit code to tell.
        It 'warns and exits 0 when the platform does not become ready' {
            $folder = New-TestSolutionFolder
            Mock Watch-Url-Up { $false }

            $run = Invoke-StartScript $folder -Interactive

            $run.ExitCode | Should -Be 0
            $run.Output | Should -BeLike '*did not become ready*'
            $run.Output | Should -Not -BeLike '*The non-interactive run failed*'
        }

        # The jobs of a platform are in its memory: an import from before its start is over, whatever the database says.
        It 'tells the import script whether this start has started the platform (<Label>: <Expected>)' -ForEach @(
            @{ Label = 'started in this run'; Hours = 1; Problem = $null; Values = @{}; Expected = $true }
            @{ Label = 'was running already'; Hours = -1; Problem = $null; Values = @{}; Expected = $false }
            @{ Label = 'Docker does not say'; Hours = 0; Problem = 'did not answer'; Values = @{}; Expected = $false }
            @{ Label = 'from source, always started again'; Hours = -1; Problem = $null; Values = @{ PLATFORM_SOURCE_PATH = 'prebuilt' }; Expected = $true }
        ) {
            $startedAt = if (-not $Problem) { [datetimeoffset]::UtcNow.AddHours($Hours).ToString('o') }
            $global:StartScriptStates = [pscustomobject]@{ Id = 'abc'; RestartCount = 0; Status = 'running'; StartedAt = $startedAt; Problem = $Problem }
            Mock Get-ServiceState { $global:StartScriptStates }
            $folder = if ($Values.Count -gt 0) {
                New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml' -Values @{ PLATFORM_SOURCE_PATH = New-PrebuiltPlatformFolder }
            }
            else {
                New-TestSolutionFolder
            }
            Set-Content -LiteralPath (Join-Path $folder 'scripts/setup-sampledata.ps1') -Value 'param($ApiUrl, $Token, $GetToken, $Monitor, [switch]$IsPlatformNew) Write-Host "new: $IsPlatformNew"; exit 0'

            (Invoke-StartScript $folder -InstallSampleData).Output | Should -BeLike "*new: $Expected*"
        }

        # The platform asks for a new password at the first sign-in, so the next start of nearly every new user gets here.
        It 'warns, names ADMIN_PASSWORD, prints the URLs and exits 0 when the platform refuses the admin password' {
            $folder = New-TestSolutionFolder
            Mock Get-AuthToken { $null }

            $run = Invoke-StartScript $folder -Interactive

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*ADMIN_PASSWORD*locked for 15 minutes*Services:*http://localhost:8090*Done with warnings in*'
            $run.Output | Should -Not -BeLike '*Error:*'
            $run.Output | Should -Not -BeLike '*sample data*'
            Should -Invoke Invoke-PlatformApi -Times 0 -Exactly
        }

        It 'says that the sample data was not imported when -installSampleData meets a refused admin password' {
            $folder = New-TestSolutionFolder
            Mock Get-AuthToken { $null }

            $run = Invoke-StartScript $folder -Interactive -InstallSampleData

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*sample data*-installSampleData*'
            Should -Invoke Invoke-PlatformApi -Times 0 -Exactly
        }

        # No answer says nothing about the password: the platform died or is stuck.
        It 'still stops with exit 1 when the platform gives no answer to the sign-in' {
            $folder = New-TestSolutionFolder
            Mock Get-AuthToken { throw [System.InvalidOperationException]::new('its container restarted') }

            $run = Invoke-StartScript $folder -Interactive

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*Could not sign in*its container restarted*'
        }
    }

    Context 'installed modules against the expected ones' {
        It 'passes the modules the build listed: <Label>' -ForEach @(
            @{ Label = 'all installed'; Listed = @('Module1', 'Module2'); ExitCode = 0; Output = '*Modules installed: 3 (2 expected; also installed: Module3)*' }
            @{ Label = 'one missing'; Listed = @('Module1', 'Module9'); ExitCode = 1; Output = '*expected but not installed: Module9*' }
        ) {
            $folder = New-TestSolutionFolder
            # vc-build's package manifest of the stable channel, in the folder build.ps1 runs it in.
            $modules = @($Listed | ForEach-Object { @{ Id = $_; Version = '3.1.0' } })
            @{ PlatformVersion = '3.1039.2'; Sources = @(@{ Name = 'GithubReleases'; Modules = $modules }) } |
                ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $folder 'vc-package.json')

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be $ExitCode -Because $run.Output
            $run.Output | Should -BeLike $Output
        }

        Context 'by who decides about the modules' {
            BeforeAll {
                function script:New-ModeFolder {
                    param([string]$Mode, [hashtable]$Values = @{}, [string]$Manifest = '{ "PlatformVersion": "3.1039.2", "Sources": [ { "Name": "x", "Modules": [ { "Id": "Module1", "Version": "3.1.0" }, { "Id": "Module9", "Version": "3.1.0" } ] } ] }')
                    $files = Set-ComposeModulesMode (Update-ComposeFileList -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml' -HasSourceModules $false) $Mode
                    $folder = New-TestSolutionFolder -ComposeFiles $files -Values $Values
                    Set-Content -LiteralPath (Join-Path $folder 'vc-package.json') -Value $Manifest
                    $folder
                }
            }

            It 'admin: passes over a module that the admin UI uninstalled, and names the manifest of the custom channel' {
                $folder = New-ModeFolder admin @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = '/home/me/my.json' }
                Mock Get-UninstalledModuleIds { , [string[]]@('Module9') }

                $run = Invoke-StartScript $folder

                $run.ExitCode | Should -Be 0 -Because $run.Output
                $run.Output | Should -BeLike '*Not in the platform: Module9.*remove it from /home/me/my.json (CUSTOM_PACKAGES_JSON)*'
                Should -Invoke Get-PackageSwitchReport -Times 0
            }

            It 'admin: says that Docker did not tell when a module is missing and the uninstalled ones are unknown' {
                Mock Get-UninstalledModuleIds { $null }

                $run = Invoke-StartScript (New-ModeFolder admin)

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*not installed: Module9.*may have been uninstalled in the admin UI*'
            }

            It 'admin: prints what the sync kept, removed or left out' {
                Mock Get-ModulesSyncResult { [pscustomobject]@{ Lines = [string[]]@('Kept Cart 3.10.0 from the admin UI: the image has 3.2.0', 'Removed Orders: the image no longer has it', 'Left out Quote: uninstalled', 'Skipped NoModule: it has no module.manifest', 'The modules follow the image'); Failed = $false } }

                $run = Invoke-StartScript (New-ModeFolder admin)

                $run.Output | Should -BeLike '*Kept Cart 3.10.0 from the admin UI*Removed Orders:*Left out Quote:*Skipped NoModule:*'
                $run.Output | Should -Not -BeLike '*The modules follow the image*'
            }

            It 'admin: shows why the sync failed when it stops up' {
                Mock Invoke-DockerCompose { 'service "modules-sync" didn''t complete successfully'; $global:LASTEXITCODE = 1 } -ParameterFilter { $args -contains 'up' }
                Mock Get-ModulesSyncResult { [pscustomobject]@{ Lines = [string[]]@('cp: No space left on device'); Failed = $true } }

                $run = Invoke-StartScript (New-ModeFolder admin)

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*No space left on device*docker compose logs modules-sync*'
            }

            It 'admin: does not blame the sync when up fails for another reason' {
                Mock Invoke-DockerCompose { 'port is already allocated'; $global:LASTEXITCODE = 1 } -ParameterFilter { $args -contains 'up' }
                Mock Get-ModulesSyncResult { [pscustomobject]@{ Lines = [string[]]@('The modules follow the image'); Failed = $false } }

                $run = Invoke-StartScript (New-ModeFolder admin)

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*port is already allocated*'
                $run.Output | Should -Not -BeLike '*modules-sync*'
            }

            It 'package: compares with the volume of this stack before up, prints the warnings and then records them; says how to get a missing module back' {
                $web = New-ModuleFolder 'Mine.Web' 'Vendor.Mine'
                $folder = New-ModeFolder package @{ VOLUME_PREFIX = 'virto'; COMPOSE_PROJECT_NAME = 'acme'; MODULE_SOURCE_PATHS = $web }
                Mock Get-PackageSwitchReport { [pscustomobject]@{ Warnings = [string[]]@('an older version'); IsCompared = $true } }
                Mock Set-PackageSwitchReported { $global:StartScriptCalls.Add('reported') }

                $run = Invoke-StartScript $folder

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*an older version*┌ Starting the Docker services*not installed: Module9*Run ./stop.ps1, then ./start.ps1*'
                Should -Invoke Get-PackageSwitchReport -Times 1 -Exactly -ParameterFilter {
                    $VolumeName -ceq 'virto_platform-modules' -and $Image -ceq 'vc-platform:acme-latest' -and $SourceModuleIds -contains 'Vendor.Mine' -and $Package.Modules['Module9'] -ceq '3.1.0'
                }
                Should -Invoke Set-PackageSwitchReported -Times 1 -Exactly -ParameterFilter { $VolumeName -ceq 'virto_platform-modules' }
                $global:StartScriptCalls[0] | Should -BeExactly 'reported'
                Should -Invoke Get-UninstalledModuleIds -Times 0
            }

            It 'package: does not record a comparison that failed' {
                Mock Get-PackageSwitchReport { [pscustomobject]@{ Warnings = [string[]]@('start could not compare'); IsCompared = $false } }

                (Invoke-StartScript (New-ModeFolder package)).Output | Should -BeLike '*could not compare*'

                Should -Invoke Set-PackageSwitchReported -Times 0
            }

            # The folder replaces the modules of the image and the volume alike.
            It '<Mode>: neither compares, asks, nor advises to restart with a whole modules folder' -ForEach @(@{ Mode = 'admin' }, @{ Mode = 'package' }) {
                $modules = Split-Path -Parent (New-ModuleFolder 'Module9' 'Module9')

                $run = Invoke-StartScript (New-ModeFolder $Mode @{ MODULE_SOURCE_PATHS = $modules })

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*not installed: Module9*'
                $run.Output | Should -Not -BeLike '*modules of the image back*'
                Should -Invoke Get-PackageSwitchReport -Times 0
                Should -Invoke Get-UninstalledModuleIds -Times 0
            }

            It '<Mode>: starts with a broken vc-package.json (<Text>), names the file and says how to get it written again' -ForEach @(
                @{ Mode = 'admin'; Text = '{ "PlatformVersion": ' }, @{ Mode = 'package'; Text = '{ "PlatformVersion": ' }, @{ Mode = 'admin'; Text = '{}' }, @{ Mode = 'package'; Text = '{}' }
            ) {
                $folder = New-ModeFolder $Mode -Manifest $Text

                $run = Invoke-StartScript $folder

                $run.ExitCode | Should -Be 0 -Because $run.Output
                $run.Output | Should -BeLike "*$(Join-Path $folder 'vc-package.json')*delete it and run ./build.ps1*"
                if ($Mode -ceq 'package') {
                    Should -Invoke Get-PackageSwitchReport -Times 1 -Exactly -ParameterFilter { $null -eq $Package }
                }
                $run.Output | Should -Not -BeLike '*No package manifest*'
            }
        }

        It 'says how to get the comparison when the build left no list of its modules' {
            $folder = New-TestSolutionFolder

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*run ./build.ps1*'
            $run.Output | Should -BeLike '*Modules installed: 3*'
        }
    }

    Context 'platform from source' {
        It 'skips the bridge lookup when BIND_ADDRESS already listens everywhere' {
            $platform = New-PrebuiltPlatformFolder
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/frontend.yml' -Values @{ PLATFORM_SOURCE_PATH = $platform; BIND_ADDRESS = '0.0.0.0' }
            Mock Get-DockerBridgeBindAddress { throw 'not expected' }

            (Invoke-StartScript $folder).ExitCode | Should -Be 0

            Should -Invoke Get-DockerBridgeBindAddress -Times 0
        }

        It 'listens on the Docker bridge too when the storefront runs in Docker (<Label>)' -ForEach @(
            @{ Label = 'storefront in Docker'; Files = @('docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/frontend.yml'); Expected = 'http://172.17.0.1:8090' }
            @{ Label = 'no storefront'; Files = @('docker-compose.yml', 'docker-compose/postgres.yml'); Expected = $null }
        ) {
            $platform = New-PrebuiltPlatformFolder
            $folder = New-TestSolutionFolder -ComposeFiles $Files -Values @{ PLATFORM_SOURCE_PATH = $platform }
            Mock Get-DockerBridgeBindAddress { '172.17.0.1' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $settings = Get-Content -LiteralPath (Join-Path $platform 'VirtoCommerce.Platform.Web.settings.json') -Raw | ConvertFrom-Json
            $settings.Kestrel.Endpoints.Main.Url | Should -Be 'http://127.0.0.1:8090'
            $settings.Kestrel.Endpoints.PSObject.Properties['Bridge']?.Value.Url | Should -Be $Expected
        }

        # A source platform holds only the modules it was given (MODULE_SOURCE_PATHS): the check has no minimum count.
        It 'passes the modules check with a single module' {
            $platform = New-PrebuiltPlatformFolder
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml' -Values @{ PLATFORM_SOURCE_PATH = $platform }
            Mock Invoke-PlatformApi { [pscustomobject]@{ installedModules = @([pscustomobject]@{ id = 'Module1'; version = '3.0.0' }) } } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/systeminfo' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*┌ Checking installed modules*Modules installed: 1*└ Completed*'
        }

        It 'sees that the process of the platform ended, during the wait and during the calls after it' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml' -Values @{ PLATFORM_SOURCE_PATH = (New-PrebuiltPlatformFolder) }
            Mock Get-RunningSourcePlatform { }
            Mock Watch-Url-Up { $global:StartScriptCalls.Add("wait: $(& $GetEndReason)"); $true }
            Mock Get-AuthToken { $global:StartScriptCalls.Add("sign-in: $(& $Monitor.GetEndReason)"); 'tok' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $global:StartScriptCalls | Should -Contain 'wait: its process ended'
            $global:StartScriptCalls | Should -Contain 'sign-in: its process ended'
        }

        # The import script has a script scope of its own, where the libraries' $script: values are unset.
        It 'sees from the import script too whether the process of the platform runs: <Case>' -ForEach @(
            @{ Case = 'it runs'; Ends = $false; Expected = 'import: ' }
            @{ Case = 'it ended'; Ends = $true; Expected = 'import: its process ended' }
        ) {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml' -Values @{ PLATFORM_SOURCE_PATH = (New-PrebuiltPlatformFolder) }
            $global:StartScriptProcess = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru
            try {
                Mock Start-SourcePlatform {
                    $null = New-Item -ItemType Directory -Path $LogDir -Force
                    Set-Content -LiteralPath (Join-Path $LogDir 'platform.pid') -Value "$($global:StartScriptProcess.Id);$($global:StartScriptProcess.StartTime.ToUniversalTime().Ticks)"
                    $global:StartScriptProcess.Id
                }
                $global:StartScriptEndsProcess = $Ends
                Mock Invoke-PlatformApi {
                    if ($global:StartScriptEndsProcess) { $global:StartScriptProcess.Kill(); $global:StartScriptProcess.WaitForExit() }
                    $global:StartScriptCalls.Add("import: $(& $Monitor.GetEndReason)")
                    [pscustomobject]@{ id = 'notification-1' }
                } -ParameterFilter { "$Uri" -like '*/sampledata/autoinstall' }

                $null = Invoke-StartScript $folder -InstallSampleData

                $global:StartScriptCalls | Should -Contain $Expected
            }
            finally {
                if (-not $global:StartScriptProcess.HasExited) { $global:StartScriptProcess.Kill() }
                Remove-Variable -Name StartScriptProcess, StartScriptEndsProcess -Scope Global
            }
        }

        It 'counts no container restarts, and shows and names its log files when it does not become ready' {
            $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml' -Values @{ PLATFORM_SOURCE_PATH = (New-PrebuiltPlatformFolder) }
            Mock Start-SourcePlatform {
                $null = New-Item -ItemType Directory -Path $LogDir -Force
                Set-Content -LiteralPath (Join-Path $LogDir 'platform.log') -Value 'the reason in the log'
                4242
            }
            Mock Watch-Url-Up { $global:StartScriptCalls.AddRange([string[]]@(& $OnFailureLog)); $false }

            $run = Invoke-StartScript $folder

            $global:StartScriptCalls | Should -Contain 'the reason in the log'
            $run.Output | Should -BeLike '*did not become ready*see the platform log: *platform.log*'
            Should -Invoke Watch-Url-Up -Times 1 -Exactly -ParameterFilter { -not $GetRestartCount -and $GetEndReason }
        }
    }

    Context 'SKIP_PLATFORM=true' {
        It 'names the URL the platform must listen on (<Mode>)' -ForEach @(
            @{ Mode = 'HTTP'; Https = $false; Scheme = 'http' }
            @{ Mode = 'HTTPS'; Https = $true; Scheme = 'https' }
        ) {
            $files = @('docker-compose.yml') + @(if ($Https) { 'docker-compose/https.yml' }) + @('docker-compose/postgres.yml', 'docker-compose/platform.yml')
            $folder = New-TestSolutionFolder -ComposeFiles $files -Values @{ SKIP_PLATFORM = 'true'; PLATFORM_PORT = '8095' }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            $run.Output | Should -BeLike "*The platform is skipped (SKIP_PLATFORM=true). Run it yourself, or from your IDE, so that it listens on ${Scheme}://localhost:8095.*"
            $run.Output | Should -Not -BeLike '*Platform       http*'
            Should -Invoke Watch-Url-Up -Times 0
        }

        It 'with PLATFORM_SOURCE_PATH names the URL and prints the launch command (<Mode>)' -ForEach @(
            @{ Mode = 'HTTP'; Https = $false; Scheme = 'http' }
            @{ Mode = 'HTTPS'; Https = $true; Scheme = 'https' }
        ) {
            $platform = New-PrebuiltPlatformFolder
            $files = @('docker-compose.yml') + @(if ($Https) { 'docker-compose/https.yml' }) + @('docker-compose/postgres.yml')
            $folder = New-TestSolutionFolder -ComposeFiles $files -Values @{ SKIP_PLATFORM = 'true'; PLATFORM_PORT = '8095'; PLATFORM_SOURCE_PATH = $platform }

            $run = Invoke-StartScript $folder

            $run.ExitCode | Should -Be 0
            $run.Output | Should -BeLike "*The platform is skipped (SKIP_PLATFORM=true). It will listen on ${Scheme}://localhost:8095. Launch it yourself, or from your IDE:*"
            $run.Output | Should -BeLike "*working directory: $platform*"
            $run.Output | Should -BeLike '*command:           dotnet VirtoCommerce.Platform.Web.dll*'
            Should -Invoke Start-SourcePlatform -Times 0
        }
    }
}

Describe 'start.ps1 in a services stack' -Tag 'Unit' {
    BeforeEach {
        Mock-StartScriptPlatform
    }

    It 'runs up, waits for no platform, and writes the network name and the certificates volume (P5, P13, P17)' {
        $stacks = New-StartStacks -ServicesEnv @{ SERVICES_NETWORK_NAME = ''; SERVICES_CERTS_VOLUME = '' }

        $run = Invoke-StartScript $stacks.ServicesFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        @($global:StartScriptCalls) | Should -Be @('compose up -d --remove-orphans')
        Should -Invoke Watch-Url-Up -Times 0
        Should -Invoke Get-AuthToken -Times 0
        Should -Invoke Sync-DevCertificate -Times 0
        Should -Invoke Copy-DevCertificateToVolume -Times 0
        Should -Invoke Test-DevCertificateTrusted -Times 0
        $document = Read-EnvFile (Join-Path $stacks.ServicesFolder '.env')
        Get-EnvValue -Document $document -Key 'SERVICES_NETWORK_NAME' | Should -BeExactly 'svc-shared'
        Get-EnvValue -Document $document -Key 'SERVICES_CERTS_VOLUME' | Should -BeExactly 'svc_certs'
        $run.Output | Should -Not -BeLike '*Platform *'
        $run.Output | Should -BeLike '*Elasticsearch*https://localhost:9200*'
    }

    It 'leaves SERVICES_NETWORK_NAME empty when the preflight fails, and starts nothing (P17)' {
        $stacks = New-StartStacks -ServicesEnv @{ SERVICES_NETWORK_NAME = ''; SERVICES_CERTS_VOLUME = '' }
        Mock Invoke-Preflight { [string[]]@('something is wrong') }

        $run = Invoke-StartScript $stacks.ServicesFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*something is wrong*'
        $document = Read-EnvFile (Join-Path $stacks.ServicesFolder '.env')
        Get-EnvValue -Document $document -Key 'SERVICES_NETWORK_NAME' | Should -BeNullOrEmpty
        Get-EnvValue -Document $document -Key 'SERVICES_CERTS_VOLUME' | Should -BeNullOrEmpty
        Should -Invoke Invoke-DockerCompose -Times 0
    }

    It 'passes the role and the stack folder to the preflight' {
        $stacks = New-StartStacks

        (Invoke-StartScript $stacks.ServicesFolder).ExitCode | Should -Be 0

        Should -Invoke Invoke-Preflight -Times 1 -Exactly -ParameterFilter { $EnvValues['STACK_ROLE'] -ceq 'services' -and $SolutionFolder -ceq $stacks.ServicesFolder -and $ComposeFiles -ccontains 'docker-compose/services-network.yml' }
    }
}

Describe 'start.ps1 in a platform stack' -Tag 'Unit' {
    BeforeEach {
        Mock-StartScriptPlatform
    }

    It 'writes COMPOSE_PROJECT_NAME and the isolation keys, registers, copies into the services volume labelled with the services project, and prints the public URL' {
        $stacks = New-StartStacks -PlatformEnv @{ COMPOSE_PROJECT_NAME = ''; PLATFORM_HOSTNAME = ''; DB_NAME = ''; SEARCH_SCOPE = ''; REDIS_CHANNEL = '' }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        @($global:StartScriptCalls) | Should -Be @('export', 'copy svc_certs svc', 'compose up -d --remove-orphans vc-db vc-platform-web', 'platform ready', 'compose up -d --no-deps vc-frontend')
        $document = Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')
        Get-EnvValue -Document $document -Key 'COMPOSE_PROJECT_NAME' | Should -BeExactly 'tenant'
        Get-EnvValue -Document $document -Key 'DB_NAME' | Should -BeExactly 'VirtoCommerce_tenant'
        Get-EnvValue -Document $document -Key 'PLATFORM_HOSTNAME' | Should -BeExactly 'tenant.dev.internal'
        Get-EnvValue -Document $document -Key 'COMPOSE_FILE' | Should -BeLike '../services/docker-compose.yml;docker-compose.yml;*docker-compose/shared-network.yml;*'
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 1
        $registrations[0].project | Should -BeExactly 'tenant'
        $registrations[0].folder | Should -BeExactly $stacks.PlatformFolder
        $run.Output | Should -BeLike '*Platform       https://tenant.dev.internal:8091*'
        Should -Invoke Watch-Url-Up -Times 1 -Exactly -ParameterFilter { $ApiUrl -ceq 'https://127.0.0.1:8091' -and $DisplayUrl -ceq 'https://localhost:8091' -and $GetRestartCount }
        Should -Invoke Test-DevCertificateCoversHostname -Times 1 -Exactly -ParameterFilter { $Hostname -ceq 'tenant.dev.internal' -and $CertificatePath -ceq (Join-Path $stacks.PlatformFolder 'backend/certs/localhost.pem') }
    }

    It 'gives an empty REDIS_DATABASE the lowest free index of the registry, and registers that index' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        $null = Add-StartRegistration $stacks.ServicesFolder 'mgmt' 0

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')) -Key 'REDIS_DATABASE' | Should -BeExactly '1'
        $registration = (Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder) | Where-Object { $_.project -ceq 'tenant' }
        $registration.redisDatabase | Should -Be 1
        # The preflight read the same index as the one registered.
        Should -Invoke Invoke-Preflight -Times 1 -Exactly -ParameterFilter { $EnvValues['REDIS_DATABASE'] -ceq '1' }
    }

    It 'keeps a REDIS_DATABASE that is set, and fills none for a stack without Redis' -ForEach @(
        @{ Label = 'set'; Files = $null; Value = '7'; Expected = '7' }
        @{ Label = 'no Redis'; Files = @('docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/platform.yml'); Value = ''; Expected = '' }
    ) {
        $files = if ($Files) { $Files } else { $script:TenantFiles }
        $stacks = New-StartStacks -PlatformFiles $files -PlatformEnv @{ REDIS_DATABASE = $Value }
        $null = Add-StartRegistration $stacks.ServicesFolder 'mgmt' 0

        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0

        Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')) -Key 'REDIS_DATABASE' | Should -BeExactly $Expected
    }

    It 'leaves a full registry to the preflight: no index is written, and the preflight is asked' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        foreach ($index in 0..15) { $null = Add-StartRegistration $stacks.ServicesFolder "other$index" $index }
        Mock Invoke-Preflight { [string[]]@('All 16 Redis databases of the services stack are used') }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*All 16 Redis databases*'
        Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')) -Key 'REDIS_DATABASE' | Should -BeNullOrEmpty
        Should -Invoke Invoke-Preflight -Times 1 -Exactly
    }

    It 'registers nothing and starts nothing when the preflight fails, and does not write .env' {
        $stacks = New-StartStacks -PlatformEnv @{ COMPOSE_PROJECT_NAME = ''; REDIS_DATABASE = '' }
        Mock Invoke-Preflight { [string[]]@('the services stack is not running') }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 0
        $document = Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')
        Get-EnvValue -Document $document -Key 'COMPOSE_PROJECT_NAME' | Should -BeNullOrEmpty
        Get-EnvValue -Document $document -Key 'REDIS_DATABASE' | Should -BeNullOrEmpty
        Should -Invoke Invoke-DockerCompose -Times 0
        Should -Invoke Sync-DevCertificate -Times 0
        Should -Invoke Copy-DevCertificateToVolume -Times 0
    }

    It 'registers again on a second start: the stack is not its own conflict' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }

        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0
        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0

        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 1
        $registrations[0].redisDatabase | Should -Be 0
        Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')) -Key 'REDIS_DATABASE' | Should -BeExactly '0'
    }

    It 'refuses with the lock message while another start holds the registry, and registers nothing' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        $held = Open-StackRegistryLock -ServicesFolder $stacks.ServicesFolder
        try {
            $run = Invoke-StartScript $stacks.PlatformFolder
        }
        finally {
            $held.Dispose()
        }

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike "*another start is registering a stack in $($stacks.ServicesFolder); try again*"
        Should -Invoke Invoke-DockerCompose -Times 0
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 0
    }

    It 'releases the lock when it is done, and when it fails after taking it' {
        $stacks = New-StartStacks
        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0
        $again = Open-StackRegistryLock -ServicesFolder $stacks.ServicesFolder -Attempts 1
        $again.Dispose()

        Mock Invoke-Preflight { [string[]]@('broken') }
        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 1
        $afterFailure = Open-StackRegistryLock -ServicesFolder $stacks.ServicesFolder -Attempts 1
        $afterFailure.Dispose()
    }

    # P15: the export and its check run under the registry lock; the copy's Docker calls run after the registration, out of it.
    It 'copies the certificate into the services volume only once the registration is written and the lock released' {
        $stacks = New-StartStacks
        $global:StartScriptServicesFolder = $stacks.ServicesFolder
        Mock Copy-DevCertificateToVolume {
            $lock = try { (Open-StackRegistryLock -ServicesFolder $global:StartScriptServicesFolder -Attempts 1).Dispose(); 'free' } catch [System.InvalidOperationException] { 'held' }
            $global:StartScriptCalls.Add("copy registered:$(Test-Path -LiteralPath (Join-Path $global:StartScriptServicesFolder 'stacks/tenant.json')) lock:$lock")
        }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        @($global:StartScriptCalls) | Should -Be @('export', 'copy registered:True lock:free', 'compose up -d --remove-orphans vc-db vc-platform-web', 'platform ready', 'compose up -d --no-deps vc-frontend')
        $run.Output | Should -BeLike '*┌ Development certificate*Copied into the certificates volume svc_certs*└ Completed*'
    }

    It 'exits 1, registers nothing and copies nothing when the certificate cannot be exported' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        Mock Sync-DevCertificate { throw [System.InvalidOperationException]::new('dev-certs failed') }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*dev-certs failed*'
        Should -Invoke Copy-DevCertificateToVolume -Times 0
        Should -Invoke Invoke-DockerCompose -Times 0
        (Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder).Count | Should -Be 0
        # P15: the index picked for it reaches .env only with its registration, so no other stack can register it meanwhile.
        Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')) -Key 'REDIS_DATABASE' | Should -BeNullOrEmpty
    }

    # The copy runs after the registration (P15): a copy that fails leaves the registration, which the next start writes again.
    It 'exits 1 before up, keeping the registration, when the certificate cannot be copied into the services volume' {
        $stacks = New-StartStacks
        Mock Copy-DevCertificateToVolume { throw [System.InvalidOperationException]::new('docker cp failed') }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*docker cp failed*'
        Should -Invoke Invoke-DockerCompose -Times 0
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 1
        $again = Open-StackRegistryLock -ServicesFolder $stacks.ServicesFolder -Attempts 1
        $again.Dispose()
    }

    It 'stops with the certificate message when the exported certificate does not cover the name (S11), after the export and before the copy and up, and registers nothing' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        Mock Test-DevCertificateCoversHostname { $false }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*┌ Development certificate*does not cover PLATFORM_HOSTNAME tenant.dev.internal*dotnet dev-certs https --clean, then dotnet dev-certs https --trust*└ Failed*· Failed with errors in*'
        # Nothing was copied, so nothing says so.
        $run.Output | Should -Not -BeLike '*Copied into the certificates volume*'
        @($global:StartScriptCalls) | Should -Be @('export')
        # A refused stack holds no Redis index and no S9 value, and the lock is free again.
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations.Count | Should -Be 0
        # P15: .env is written (the preflight passed), but not with the index picked for it, which nothing registers.
        $document = Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')
        Get-EnvValue -Document $document -Key 'REDIS_DATABASE' | Should -BeNullOrEmpty
        Get-EnvValue -Document $document -Key 'COMPOSE_FILE' | Should -BeLike '../services/docker-compose.yml;docker-compose.yml;*'
        $again = Open-StackRegistryLock -ServicesFolder $stacks.ServicesFolder -Attempts 1
        $again.Dispose()
    }

    # The preflight refuses an unreadable registration of another stack before the Redis index picked for it is used.
    It 'warns about a stale registration, and writes nothing while another stack''s registration cannot be read' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        $goneFolder = Add-StartRegistration $stacks.ServicesFolder 'gone'
        Remove-Item -LiteralPath $goneFolder -Recurse -Force
        $brokenFile = Join-Path $stacks.ServicesFolder 'stacks/broken.json'
        Set-Content -LiteralPath $brokenFile -Value '{ not json'
        $platformEnv = Join-Path $stacks.PlatformFolder '.env'
        $envBefore = Get-Content -LiteralPath $platformEnv -Raw
        $stacksBefore = @(Get-ChildItem -LiteralPath (Join-Path $stacks.ServicesFolder 'stacks') -Filter '*.json' -Force | ForEach-Object { $_.Name } | Sort-Object)
        Mock Invoke-Preflight { Get-StackPreflightErrors -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $ProjectName -WithoutDocker }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike "*Ignoring the stale registration of stack 'gone': its folder '$goneFolder' no longer exists.*"
        $run.Output | Should -BeLike "*A stack registration cannot be read*$brokenFile*"
        Get-Content -LiteralPath $platformEnv -Raw | Should -BeExactly $envBefore
        @(Get-ChildItem -LiteralPath (Join-Path $stacks.ServicesFolder 'stacks') -Filter '*.json' -Force | ForEach-Object { $_.Name } | Sort-Object) | Should -Be $stacksBefore
        Should -Invoke Sync-DevCertificate -Times 0
        Should -Invoke Copy-DevCertificateToVolume -Times 0
        Should -Invoke Invoke-DockerCompose -Times 0
    }

    # S10: a folder moved under the same project leaves its own registration stale; start writes it again, so it says nothing.
    It 'gives no stale warning for its own registration, and writes it again with the folder' {
        $stacks = New-StartStacks
        $movedFolder = Join-Path $stacks.Root 'moved-away'
        $null = New-Item -ItemType Directory -Path $movedFolder -Force
        $table = @{
            COMPOSE_PROJECT_NAME = 'tenant'; PLATFORM_HOSTNAME = 'tenant.dev.internal'; DB_NAME = 'VirtoCommerce_tenant'; SEARCH_SCOPE = 'tenant'
            REDIS_CHANNEL = 'VirtoCommerceChannel-tenant'; REDIS_DATABASE = '0'; PLATFORM_PORT = '8091'; FRONTEND_PORT = '443'; VOLUME_PREFIX = 'tenant'
        }
        Write-StackRegistration $stacks.ServicesFolder (New-StackRegistration $table ([string[]]@('docker-compose/shared-redis.yml')) $movedFolder 'tenant')
        Remove-Item -LiteralPath $movedFolder -Recurse -Force

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Output | Should -Not -BeLike '*stale registration*'
        $registrations = Get-StackRegistrations -ServicesFolder $stacks.ServicesFolder
        $registrations[0].folder | Should -BeExactly $stacks.PlatformFolder
    }

    # P15: whether the stack uses Redis is read from the list Compose gets, as the preflight reads it.
    It 'picks the Redis database by the normalized list: none when normalizing drops the Redis marker' {
        $stacks = New-StartStacks -PlatformEnv @{ REDIS_DATABASE = '' }
        Mock Update-ComposeFileList { [string[]]@($ComposeFiles | Where-Object { $_ -cne 'docker-compose/shared-redis.yml' }) }

        $null = Invoke-StartScript $stacks.PlatformFolder

        Should -Invoke Invoke-Preflight -Times 1 -Exactly -ParameterFilter { -not $EnvValues['REDIS_DATABASE'] }
    }

    # S11, Open-StackRegistryLock: the lock creates stacks/, so start takes it only in a folder that is a services stack.
    It 'stops at the preflight, creates no stacks folder and changes no .env, when SERVICES_FOLDER is <Case>' -ForEach @(
        @{ Case = 'missing'; Expected = '*does not exist*' }
        @{ Case = 'a standalone stack'; Expected = '*is not a services stack*' }
    ) {
        $stacks = New-StartStacks
        $target = Join-Path $stacks.Root 'elsewhere'
        if ($Case -ceq 'a standalone stack') {
            $null = New-Item -ItemType Directory -Path $target -Force
            Set-Content -LiteralPath (Join-Path $target '.env') -Value 'STACK_ROLE=', 'COMPOSE_PROJECT_NAME=elsewhere'
        }
        $platformEnv = Join-Path $stacks.PlatformFolder '.env'
        Set-Content -LiteralPath $platformEnv -Value (@(Get-Content -LiteralPath $platformEnv) -replace '^SERVICES_FOLDER=.*$', 'SERVICES_FOLDER=../elsewhere')
        $envBefore = Get-Content -LiteralPath $platformEnv -Raw
        Mock Invoke-Preflight { Get-StackPreflightErrors -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $ProjectName -WithoutDocker }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike $Expected
        Join-Path $target 'stacks' | Should -Not -Exist
        Get-Content -LiteralPath $platformEnv -Raw | Should -BeExactly $envBefore
        Should -Invoke Invoke-DockerCompose -Times 0
    }

    # S19: the closing hosts line follows the hostname check alone, not any warning.
    It 'prints no hosts line for a preflight warning that is not about the name' {
        $stacks = New-StartStacks
        Mock Get-StackPreflightWarnings { [pscustomobject]@{ Messages = [string[]]@('something else'); UnresolvedHostname = $null } }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Output | Should -BeLike '*something else*'
        $run.Output | Should -Not -BeLike '*Add this line to your hosts file*'
    }

    It 'does not look at the certificate in HTTP mode' {
        $stacks = New-StartStacks -ServicesFiles ($script:ServicesFiles | Where-Object { $_ -ne 'docker-compose/https.yml' }) -PlatformFiles ($script:TenantFiles | Where-Object { $_ -ne 'docker-compose/https.yml' })

        (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0

        Should -Invoke Sync-DevCertificate -Times 0
        Should -Invoke Copy-DevCertificateToVolume -Times 0
        Should -Invoke Test-DevCertificateCoversHostname -Times 0
    }

    It 'prints the warnings of the preflight, and the hosts line again at the end, when the name does not resolve here' {
        $stacks = New-StartStacks
        Mock Test-HostnameLoopback { $false }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Output | Should -BeLike '*tenant.dev.internal does not resolve to this machine*127.0.0.1 tenant.dev.internal*'
        ($run.Output -split '127.0.0.1 tenant.dev.internal').Count | Should -Be 3
    }

    It 'points the Elasticsearch CA copy at the services folder, where es-setup runs' {
        $stacks = New-StartStacks
        Mock Test-DevCertificateTrusted { $false }

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Output | Should -BeLike "*copy it out of the setup container first (in the services folder, $($stacks.ServicesFolder)):*docker compose cp es-setup:*"
    }

    It 'prints no hosts line when the name resolves here' {
        $stacks = New-StartStacks

        $run = Invoke-StartScript $stacks.PlatformFolder

        $run.Output | Should -Not -BeLike '*127.0.0.1 tenant.dev.internal*'
    }

    Context 'a platform from source' {
        BeforeEach {
            $script:SourceFolder = New-PrebuiltPlatformFolder
            $script:NoStorefront = @('docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/https.yml', 'docker-compose/shared-elasticsearch.yml', 'docker-compose/shared-redis.yml')
            Mock Get-DockerBridgeBindAddress { '172.17.0.1' }
        }

        It 'skips up when no Docker service is listed (P12), and starts the platform from source' {
            $stacks = New-StartStacks -PlatformFiles $script:NoStorefront -PlatformEnv @{ PLATFORM_SOURCE_PATH = $script:SourceFolder }

            $run = Invoke-StartScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Should -Invoke Invoke-DockerCompose -Times 0 -ParameterFilter { $args -contains 'up' }
            Should -Invoke Start-SourcePlatform -Times 1 -Exactly
            $run.Output | Should -BeLike '*Platform       https://tenant.dev.internal:8091*'
        }

        It 'reads the CA fingerprint in the services folder (S14), and settles the settings on the merged values' {
            $stacks = New-StartStacks -PlatformFiles $script:NoStorefront -PlatformEnv @{ PLATFORM_SOURCE_PATH = $script:SourceFolder; REDIS_DATABASE = '3' }

            $run = Invoke-StartScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Contain "fingerprint $($stacks.ServicesFolder)"
            Should -Invoke Get-ElasticsearchCaFingerprint -Times 1 -Exactly
            (Get-Location).ProviderPath | Should -Not -Be $stacks.ServicesFolder
            $settings = Get-Content -LiteralPath (Join-Path $script:SourceFolder 'VirtoCommerce.Platform.Web.settings.json') -Raw | ConvertFrom-Json
            $servicesPassword = Get-EnvValue -Document (Read-EnvFile (Join-Path $stacks.ServicesFolder '.env')) -Key 'DB_PASSWORD'
            $settings.ConnectionStrings.VirtoCommerce | Should -BeLike "*Password=$servicesPassword;*Database=VirtoCommerce_tenant"
            $settings.Search.ElasticSearch8.CertificateFingerprint | Should -Be ('ab' * 32)
            $settings.Search.Scope | Should -BeExactly 'tenant'
            $settings.ConnectionStrings.RedisConnectionString | Should -BeLike '*defaultDatabase=3'
            $settings.Assets.FileSystem.PublicUrl | Should -BeExactly 'https://tenant.dev.internal:8091/assets/'
        }

        It 'points the Host settings at the published ports of the services .env (S14), with the stack own database, scope and channels' {
            $stacks = New-StartStacks -PlatformFiles $script:NoStorefront -ServicesEnv @{ REDIS_PORT = '6380'; PGSQL_PORT = '5433'; ES_PORT = '9201' } -PlatformEnv @{ PLATFORM_SOURCE_PATH = $script:SourceFolder; REDIS_DATABASE = '2' }
            # The platform .env leaves these keys to the services stack (P2): the ports can only come from the merged table.
            $platformDocument = Read-EnvFile (Join-Path $stacks.PlatformFolder '.env')
            foreach ($servicesKey in 'REDIS_PORT', 'PGSQL_PORT', 'ES_PORT') {
                Get-EnvValue -Document $platformDocument -Key $servicesKey | Should -BeNullOrEmpty -Because "$servicesKey belongs to the services .env"
            }

            $run = Invoke-StartScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $settings = Get-Content -LiteralPath (Join-Path $script:SourceFolder 'VirtoCommerce.Platform.Web.settings.json') -Raw | ConvertFrom-Json
            $settings.ConnectionStrings.RedisConnectionString | Should -BeLike 'localhost:6380,*defaultDatabase=2'
            $settings.ConnectionStrings.VirtoCommerce | Should -BeLike '*Host=localhost;Port=5433;Database=VirtoCommerce_tenant'
            $settings.Search.ElasticSearch8.Server | Should -BeExactly 'https://localhost:9201'
            $settings.Search.Scope | Should -BeExactly 'tenant'
            $settings.Caching.Redis.ChannelName | Should -BeExactly 'VirtoCommerceChannel-tenant'
            $settings.PushNotifications.RedisBackplane.ChannelName | Should -BeExactly 'VirtoCommerceChannel-tenant'
        }

        It 'listens on the Docker bridge too, with no storefront listed (S8)' {
            $stacks = New-StartStacks -PlatformFiles $script:NoStorefront -PlatformEnv @{ PLATFORM_SOURCE_PATH = $script:SourceFolder }

            (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0

            Should -Invoke Get-DockerBridgeBindAddress -Times 1 -Exactly
            $settings = Get-Content -LiteralPath (Join-Path $script:SourceFolder 'VirtoCommerce.Platform.Web.settings.json') -Raw | ConvertFrom-Json
            $settings.Kestrel.Endpoints.Bridge.Url | Should -Be 'https://172.17.0.1:8091'
        }
    }

    Context 'the Compose version (P19)' {
        It 'lists platform-shared-alias.yml on Compose <Version>: <Listed>' -ForEach @(
            @{ Version = '5.7.1'; Listed = $true }
            @{ Version = '2.40.3'; Listed = $false }
        ) {
            $stacks = New-StartStacks
            Mock Get-ComposeVersion { $Version }.GetNewClosure()

            $run = Invoke-StartScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $files = Get-EnvComposeFiles (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env'))
            ($files -ccontains 'docker-compose/platform-shared-alias.yml') | Should -Be $Listed
        }
    }

    Context 'the generated compose files' {
        It 'lists and writes platform-peers.yml and platform-extra-ca.yml for the Docker platform, after the preflight' {
            $authority = Join-Path $TestDrive 'local-ca.crt'
            Set-Content -LiteralPath $authority -Value 'x'
            $stacks = New-StartStacks -PlatformEnv @{ PEER_PLATFORMS_FROM_SOURCE = 'mgmt.dev.internal'; EXTRA_CA_CERTS = $authority }
            Mock Invoke-Preflight { $global:StartScriptCalls.Add("preflight peers:$(Test-Path -LiteralPath (Join-Path $stacks.PlatformFolder 'docker-compose/platform-peers.yml'))") }

            $run = Invoke-StartScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Contain 'preflight peers:False'
            $files = Get-EnvComposeFiles (Read-EnvFile (Join-Path $stacks.PlatformFolder '.env'))
            $files | Should -Contain 'docker-compose/platform-peers.yml'
            $files | Should -Contain 'docker-compose/platform-extra-ca.yml'
            Get-Content -LiteralPath (Join-Path $stacks.PlatformFolder 'docker-compose/platform-peers.yml') -Raw | Should -BeLike '*mgmt.dev.internal:host-gateway*'
            # An HTTPS platform stack with Elasticsearch keeps the services Elasticsearch CA in SSL_CERT_DIR.
            Get-Content -LiteralPath (Join-Path $stacks.PlatformFolder 'docker-compose/platform-extra-ca.yml') -Raw | Should -BeLike '*SSL_CERT_DIR=/etc/ssl/certs:/certs/ca:/usr/local/share/start-local-ca*'
        }

        It 'removes both again, and unlists them, when the keys are cleared' {
            $stacks = New-StartStacks
            Set-Content -LiteralPath (Join-Path $stacks.PlatformFolder 'docker-compose/platform-peers.yml') -Value 'services: {}'
            Set-Content -LiteralPath (Join-Path $stacks.PlatformFolder 'docker-compose/platform-extra-ca.yml') -Value 'services: {}'

            (Invoke-StartScript $stacks.PlatformFolder).ExitCode | Should -Be 0

            Join-Path $stacks.PlatformFolder 'docker-compose/platform-peers.yml' | Should -Not -Exist
            Join-Path $stacks.PlatformFolder 'docker-compose/platform-extra-ca.yml' | Should -Not -Exist
        }
    }
}

Describe 'start.ps1 in a standalone stack with EXTRA_CA_CERTS' -Tag 'Unit' {
    BeforeEach {
        Mock-StartScriptPlatform
    }

    It 'writes platform-extra-ca.yml and keeps the stack''s own Elasticsearch CA when it uses HTTPS and Elasticsearch' {
        $authority = Join-Path $TestDrive 'standalone-ca.crt'
        Set-Content -LiteralPath $authority -Value 'x'
        $folder = New-TestSolutionFolder -ComposeFiles 'docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml' -Values @{ EXTRA_CA_CERTS = $authority }

        $run = Invoke-StartScript $folder

        $run.ExitCode | Should -Be 0 -Because $run.Output
        (Get-EnvComposeFiles (Read-EnvFile (Join-Path $folder '.env'))) | Should -Contain 'docker-compose/platform-extra-ca.yml'
        Get-Content -LiteralPath (Join-Path $folder 'docker-compose/platform-extra-ca.yml') -Raw | Should -BeLike '*SSL_CERT_DIR=/etc/ssl/certs:/certs/ca:/usr/local/share/start-local-ca*'
    }

    It 'asks Compose for no version: only a platform stack lists a file that needs one' {
        $folder = New-TestSolutionFolder

        (Invoke-StartScript $folder).ExitCode | Should -Be 0

        Should -Invoke Get-ComposeVersion -Times 0
    }
}

Describe 'stop.ps1 in a stack role' -Tag 'Unit' {
    BeforeEach {
        Mock Invoke-DockerCompose { $global:StartScriptCalls.Add("compose $($args -join ' ')"); $global:LASTEXITCODE = 0 }
        $global:StartScriptCalls = [System.Collections.Generic.List[string]]::new()
        Mock Stop-SourcePlatform { $global:StartScriptCalls.Add('stop-source'); $false }
        Mock Get-ComposeVersion { '2.40.3' }
        Mock Get-RunningStackProjects { [string[]]@() }
    }

    Context 'a services stack (S12)' {
        It 'refuses while a registered stack runs, naming it and its folder and the switch, and calls nothing' {
            $stacks = New-StartStacks
            $tenantFolder = Add-StartRegistration $stacks.ServicesFolder 'tenant'
            Mock Get-RunningStackProjects { [string[]]@('tenant') }

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*tenant ($tenantFolder)*without their database, search index, cache and test mailbox*-ignoreStacks*"
            @($global:StartScriptCalls) | Should -HaveCount 0
            Should -Invoke Get-RunningStackProjects -Times 1 -Exactly -ParameterFilter { @($Registrations | ForEach-Object { $_.project }) -ccontains 'tenant' }
        }

        It 'calls down with -ignoreStacks, and does not ask who runs' {
            $stacks = New-StartStacks
            $null = Add-StartRegistration $stacks.ServicesFolder 'tenant'
            Mock Get-RunningStackProjects { [string[]]@('tenant') }

            $run = Invoke-StopScript $stacks.ServicesFolder -IgnoreStacks

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Be @('stop-source', 'compose down --remove-orphans')
            Should -Invoke Get-RunningStackProjects -Times 0
        }

        It 'calls down when no registered stack runs' {
            $stacks = New-StartStacks
            $null = Add-StartRegistration $stacks.ServicesFolder 'tenant'

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Contain 'compose down --remove-orphans'
        }

        It 'warns once about each stale registration (its folder is gone), and still stops' {
            $stacks = New-StartStacks
            $goneFolder = Add-StartRegistration $stacks.ServicesFolder 'gone'
            Remove-Item -LiteralPath $goneFolder -Recurse -Force

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            ([regex]::Matches($run.Output, 'stale', 'IgnoreCase')).Count | Should -Be 1 -Because $run.Output
            $run.Output | Should -BeLike "*gone*$goneFolder*"
            @($global:StartScriptCalls) | Should -Contain 'compose down --remove-orphans'
            # Stop still asks who runs, once; Get-RunningStackProjects itself skips a stale entry (SharedServices.Tests.ps1).
            Should -Invoke Get-RunningStackProjects -Times 1 -Exactly
        }

        # A registration that cannot be read is not proven gone: its stack may run on these servers.
        It 'refuses while a registration cannot be read, naming the file and the switch, and calls nothing' {
            $stacks = New-StartStacks
            $brokenFile = Join-Path $stacks.ServicesFolder 'stacks/broken.json'
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $brokenFile) -Force
            Set-Content -LiteralPath $brokenFile -Value '{"":1}'

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*Nothing was stopped*cannot be read*$brokenFile*Fix or delete*./stop.ps1 -ignoreStacks*"
            $run.Output | Should -Not -BeLike '*stale*'
            @($global:StartScriptCalls) | Should -HaveCount 0
            Should -Invoke Get-RunningStackProjects -Times 0
        }

        It 'stops with -ignoreStacks although a registration cannot be read' {
            $stacks = New-StartStacks
            $null = New-Item -ItemType Directory -Path (Join-Path $stacks.ServicesFolder 'stacks') -Force
            Set-Content -LiteralPath (Join-Path $stacks.ServicesFolder 'stacks/broken.json') -Value '{ not json'

            $run = Invoke-StopScript $stacks.ServicesFolder -IgnoreStacks

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Contain 'compose down --remove-orphans'
        }

        It 'prints no stale warning for a registration whose folder exists' {
            $stacks = New-StartStacks
            $null = Add-StartRegistration $stacks.ServicesFolder 'tenant'

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -Not -BeLike '*stale*'
        }

        It 'exits 1 when Docker cannot tell who runs, and calls nothing' {
            $stacks = New-StartStacks
            $null = Add-StartRegistration $stacks.ServicesFolder 'tenant'
            Mock Get-RunningStackProjects { throw [System.InvalidOperationException]::new("Docker could not list the running stacks ('docker container ls' failed: daemon is down). Start Docker and run again, or pass -ignoreStacks to skip the check.") }

            $run = Invoke-StopScript $stacks.ServicesFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*Nothing was stopped. Docker could not list the running stacks*daemon is down*-ignoreStacks*'
            @($global:StartScriptCalls) | Should -HaveCount 0
        }
    }

    Context 'a platform stack' {
        It 'brings its project down' {
            $stacks = New-StartStacks

            $run = Invoke-StopScript $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:StartScriptCalls) | Should -Be @('stop-source', 'compose down --remove-orphans')
            Should -Invoke Get-RunningStackProjects -Times 0
        }

        # Review Focus 5: without COMPOSE_PROJECT_NAME the project takes the services folder's name, and down would stop it.
        # A fake docker first on PATH pins "calls nothing" for the helpers that call docker directly too.
        It 'exits 1 and calls nothing when .env has no COMPOSE_PROJECT_NAME (Review Focus 5)' -Skip:$IsWindows {
            $stacks = New-StartStacks -PlatformEnv @{ COMPOSE_PROJECT_NAME = '' }
            $bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
            $log = New-FakeCommand $bin 'docker'
            $previousPath = $env:PATH
            $env:PATH = "$bin$([System.IO.Path]::PathSeparator)$previousPath"
            try {
                $run = Invoke-StopScript $stacks.PlatformFolder
            }
            finally {
                $env:PATH = $previousPath
            }

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*COMPOSE_PROJECT_NAME is empty in .env*'
            @($global:StartScriptCalls) | Should -HaveCount 0
            @(Get-FakeCommandCalls $log) | Should -HaveCount 0
            Should -Invoke Stop-SourcePlatform -Times 0
        }

        # Review Focus 6: an older Compose reads the platform folder as the services project.
        It 'exits 1 naming 2.24.6 and runs no docker compose command on Compose 2.23.0 (Review Focus 6)' -Skip:$IsWindows {
            $stacks = New-StartStacks
            Mock Get-ComposeVersion { '2.23.0' }
            $bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
            $log = New-FakeCommand $bin 'docker'
            $previousPath = $env:PATH
            $env:PATH = "$bin$([System.IO.Path]::PathSeparator)$previousPath"
            try {
                $run = Invoke-StopScript $stacks.PlatformFolder
            }
            finally {
                $env:PATH = $previousPath
            }

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*Docker Compose 2.23.0 is too old for a platform stack: 2.24.6 or later is required*'
            @($global:StartScriptCalls) | Should -HaveCount 0
            @(Get-FakeCommandCalls $log) | Should -HaveCount 0
        }
    }

    It 'refuses a services stack on an older Compose too, before it asks who runs' {
        $stacks = New-StartStacks
        Mock Get-ComposeVersion { '2.23.0' }

        $run = Invoke-StopScript $stacks.ServicesFolder

        $run.ExitCode | Should -Be 1
        $run.Output | Should -BeLike '*too old for a services stack*2.24.6*'
        Should -Invoke Get-RunningStackProjects -Times 0
        @($global:StartScriptCalls) | Should -HaveCount 0
    }
}
