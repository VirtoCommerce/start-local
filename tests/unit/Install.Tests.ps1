BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    # Runs the installer over $Folder with the repository as the payload. Returns the exit code and everything it printed.
    function script:Invoke-Install {
        param([Parameter(Mandatory)][string]$Folder, [hashtable]$Bound = @{}, [bool]$NonInteractive = $true)
        $stream = @(Invoke-PayloadInstall -PayloadPath (Get-TestRepositoryRoot) -TargetFolder $Folder -Bound $Bound -NonInteractive $NonInteractive *>&1)
        # install.ps1 does `exit (Invoke-PayloadInstall ...)`: anything else on the success stream turns the exit code into an
        # array, which exits 0. So the success stream must hold exactly one [int].
        $recordTypes = [System.Management.Automation.ErrorRecord], [System.Management.Automation.WarningRecord], [System.Management.Automation.VerboseRecord],
            [System.Management.Automation.DebugRecord], [System.Management.Automation.InformationRecord]
        $success = @($stream | Where-Object { $item = $_; -not ($recordTypes | Where-Object { $item -is $_ }) })
        if ($success.Count -ne 1 -or $success[0] -isnot [int]) {
            throw [System.InvalidOperationException]::new("Invoke-PayloadInstall must emit exactly one [int] on the success stream; it emitted $($success.Count) object(s): $(($success | ForEach-Object { "[$($_.GetType().Name)] $_" }) -join '; ')")
        }
        [pscustomobject]@{
            ExitCode = $success[0]
            Output   = $stream | Where-Object { $_ -isnot [int] } | Out-String
        }
    }

    function script:New-InstallFolder {
        Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    }

    function script:Read-InstallEnv {
        param([Parameter(Mandatory)][string]$Folder)
        Get-EnvTable -Document (Read-EnvFile (Join-Path $Folder '.env'))
    }

    $script:DefaultOptions = @{ dbProvider = 'postgres'; releaseChannel = 'stable'; nonInteractive = $true }
}

Describe 'Invoke-PayloadInstall' -Tag 'Unit' {
    BeforeEach {
        Mock Update-VcBuildTool { $true }
        Mock Invoke-SolutionBuild { 0 }
        # Never the real one: it would change the certificates this machine trusts.
        Mock Request-DevCertificateTrust { }
        $folder = New-InstallFolder
    }

    # The platform imports sample data into any database that never had it, the user's included. So only -installSampleData
    # or the answer to the question asks for it, and the question is asked in a new folder only, where no database exists yet.
    Context 'sample data' {
        It 'asks in a new folder, and imports on <Label>' -ForEach @(
            @{ Label = 'the default answer'; Answer = ''; Expected = $true }, @{ Label = 'no'; Answer = 'n'; Expected = $false }
        ) {
            Mock Read-Host { '' }
            Mock Read-Host { $Answer }.GetNewClosure() -ParameterFilter { $Prompt -like 'Install sample data*' }

            $result = Invoke-Install -Folder $folder -NonInteractive $false

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Install sample data*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $InstallSampleData -eq $Expected }
        }

        It 'does not ask, and imports nothing, in a folder that has a .env' {
            $null = New-Item -ItemType Directory -Path $folder
            Copy-Item -LiteralPath (Join-Path (Get-TestRepositoryRoot) '.env.example') -Destination (Join-Path $folder '.env')
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -NonInteractive $false

            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Install sample data*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $InstallSampleData -eq $false }
        }

        It 'does not ask in a new folder: <Label>' -ForEach @(
            @{ Label = '-installSampleData answers it'; Bound = @{ installSampleData = [switch]$true }; Expected = $true }
            @{ Label = '-installSampleData:$false answers it'; Bound = @{ installSampleData = [switch]$false }; Expected = $false }
            @{ Label = 'no platform would import it (-skipPlatform)'; Bound = @{ skipPlatform = [switch]$true }; Expected = $false }
        ) {
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -Bound $Bound -NonInteractive $false

            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Install sample data*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $InstallSampleData -eq $Expected }
        }

        It 'does not ask when the build is declined' {
            Mock Read-Host { '' }
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Build and start*' }

            $null = Invoke-Install -Folder $folder -NonInteractive $false

            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Install sample data*' }
        }

        It 'does not import sample data unless asked, over a fresh folder or an earlier install (<Label>)' -ForEach @(
            @{ Label = 'fresh'; Earlier = $false }, @{ Label = 'earlier install'; Earlier = $true }
        ) {
            if ($Earlier) {
                $null = New-Item -ItemType Directory -Path $folder
                Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/env/layout1-postgres.env') -Destination (Join-Path $folder '.env')
                Set-Content -LiteralPath (Join-Path $folder 'start-VC-solution.ps1') -Value '# earlier install'
            }

            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $InstallSampleData -eq $false }
        }

        It 'imports sample data when -installSampleData is passed' {
            $null = Invoke-Install -Folder $folder -Bound ($script:DefaultOptions + @{ installSampleData = [switch]$true })

            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $InstallSampleData -eq $true }
        }
    }

    # Every .env that the installer writes or updates has the groups of .env.example.
    Context 'the arrangement of .env' {
        BeforeAll {
            function script:Get-GroupTitles {
                param([Parameter(Mandatory)][string]$Path)
                @(Get-Content -LiteralPath $Path | Where-Object { $_ -match '^# --- ' })
            }
            $script:TemplateTitles = Get-GroupTitles (Join-Path (Get-TestRepositoryRoot) '.env.example')
        }

        It 'is the one of .env.example for <Label>' -ForEach @(
            @{ Label = 'a migrated 1.x file'; Text = $null }
            @{ Label = 'a few lines written beforehand'; Text = "COMPOSE_FILE=docker-compose.yml;docker-compose/postgres.yml;docker-compose/platform.yml`nPLATFORM_PORT=8100`n" }
        ) {
            $null = New-Item -ItemType Directory -Path $folder
            $envPath = Join-Path $folder '.env'
            if ($Text) { Set-Content -LiteralPath $envPath -Value $Text -NoNewline }
            else { Copy-Item -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'tests/fixtures/env/layout1-postgres.env') -Destination $envPath }

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Get-GroupTitles $envPath | Should -Be $script:TemplateTitles
            if ($Text) { (Read-InstallEnv $folder)['PLATFORM_PORT'] | Should -Be '8100' }
        }
    }

    # E5: the installer offers to trust the development certificate (Request-DevCertificateTrust asks and decides).
    Context 'development certificate' {
        It 'offers to trust it: <Label>' -ForEach @(
            @{ Label = 'HTTPS, the default'; Bound = @{}; EnvText = $null; Offered = 1 }
            @{ Label = 'not in HTTP mode'; Bound = @{ allowInsecureHttp = [switch]$true }; EnvText = $null; Offered = 0 }
            @{ Label = 'not in a services stack, which does not use it'; Bound = @{}; EnvText = "STACK_ROLE=services`n"; Offered = 0 }
        ) {
            Mock Read-Host { '' }
            if ($EnvText) {
                $null = New-Item -ItemType Directory -Path $folder
                Set-Content -LiteralPath (Join-Path $folder '.env') -Value $EnvText -NoNewline
            }

            $result = Invoke-Install -Folder $folder -Bound $Bound -NonInteractive $false

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Should -Invoke Request-DevCertificateTrust -Times $Offered -Exactly
        }

        It 'does not offer it in a non-interactive run' {
            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            Should -Invoke Request-DevCertificateTrust -Times 0 -Exactly
        }
    }

    Context 'Kibana' {
        It 'is left out of a new folder, and -skipKibana:$false adds it (<Label>)' -ForEach @(
            @{ Label = 'default'; Bound = @{}; Listed = $false }, @{ Label = '-skipKibana:$false'; Bound = @{ skipKibana = [switch]$false }; Listed = $true }
        ) {
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -Bound $Bound -NonInteractive $false

            (Get-ComposeFeatures (Get-ComposeFileList (Read-InstallEnv $folder)['COMPOSE_FILE'])).Kibana | Should -Be $Listed
        }

        It 'stays in a folder that has it' {
            $null = Invoke-Install -Folder $folder -Bound ($script:DefaultOptions + @{ skipKibana = [switch]$false })

            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            (Get-ComposeFeatures (Get-ComposeFileList (Read-InstallEnv $folder)['COMPOSE_FILE'])).Kibana | Should -BeTrue
        }
    }

    Context 'fresh install' {
        It 'creates .env with generated secrets, the default HTTPS compose list and layout 2' {
            $result = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            foreach ($key in 'DB_PASSWORD', 'REDIS_PASSWORD', 'ELASTIC_PASSWORD', 'KIBANA_PASSWORD') {
                $values[$key] | Should -Match '^[A-Za-z0-9]{16}$'
            }
            $values['COMPOSE_FILE'] | Should -BeExactly (ConvertTo-ComposeFileValue (Set-ComposeModulesMode (Get-DefaultComposeFiles -Provider postgres -Https $true) admin))
            $values['START_LOCAL_LAYOUT'] | Should -Be '2'
            $values['RELEASE_CHANNEL'] | Should -Be 'stable'
        }

        It 'copies the payload but no old-named script' {
            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            foreach ($relative in 'install.ps1', 'build.ps1', 'start.ps1', '.env.example', 'docker-compose.yml', 'scripts/_init.ps1') {
                Join-Path $folder $relative | Should -Exist
            }
            foreach ($name in Get-LegacyScriptNames) {
                Join-Path $folder $name | Should -Not -Exist
            }
        }

        It 'builds once with the per-run switches only' {
            $null = Invoke-Install -Folder $folder -Bound ($script:DefaultOptions + @{ installSampleData = [switch]$true })

            Should -Invoke Update-VcBuildTool -Times 1 -Exactly
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $NonInteractive -eq $true -and $InstallSampleData -eq $true }
        }

        It 'returns the exit code of the build' {
            Mock Invoke-SolutionBuild { 7 }
            (Invoke-Install -Folder $folder -Bound $script:DefaultOptions).ExitCode | Should -Be 7
        }

        It 'persists -ref as START_LOCAL_REF' {
            $null = Invoke-Install -Folder $folder -Bound ($script:DefaultOptions + @{ ref = 'release/2.0' })
            (Read-InstallEnv $folder)['START_LOCAL_REF'] | Should -Be 'release/2.0'
        }

        It 'does not ask the per-run questions when non-interactive' {
            Mock Read-Host { throw 'asked' }
            { Invoke-Install -Folder $folder -Bound $script:DefaultOptions } | Should -Not -Throw
        }
    }

    Context 're-run over a used folder' {
        It 'keeps the secrets and lists the user files after the built-in ones' {
            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions
            $envPath = Join-Path $folder '.env'
            $document = Read-EnvFile $envPath
            Set-EnvValue -Document $document -Key 'COMPOSE_FILE' -Value ((Get-EnvValue $document 'COMPOSE_FILE') + ';my.override.yml')
            Write-EnvFile -Document $document -Path $envPath
            $secretsBefore = Read-InstallEnv $folder

            $result = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            $result.ExitCode | Should -Be 0
            $after = Read-InstallEnv $folder
            foreach ($key in 'DB_PASSWORD', 'REDIS_PASSWORD', 'ELASTIC_PASSWORD', 'KIBANA_PASSWORD') {
                $after[$key] | Should -BeExactly $secretsBefore[$key]
            }
            (Get-ComposeFileList $after['COMPOSE_FILE'])[-1] | Should -Be 'my.override.yml'
        }

        It 'keeps the user files with no parameters at all' {
            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions
            $envPath = Join-Path $folder '.env'
            $document = Read-EnvFile $envPath
            Set-EnvValue -Document $document -Key 'COMPOSE_FILE' -Value ((Get-EnvValue $document 'COMPOSE_FILE') + ';my.override.yml')
            Write-EnvFile -Document $document -Path $envPath
            $before = [System.IO.File]::ReadAllBytes($envPath)

            (Invoke-Install -Folder $folder -Bound @{ nonInteractive = $true }).ExitCode | Should -Be 0

            [System.IO.File]::ReadAllBytes($envPath) | Should -Be $before
        }

        It 'replaces a changed script but keeps logs and the pid file' {
            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions
            Set-Content -LiteralPath (Join-Path $folder 'start.ps1') -Value 'old'
            $null = New-Item -ItemType File -Path (Join-Path $folder 'logs/platform.pid') -Force -Value '123'

            $null = Invoke-Install -Folder $folder -Bound $script:DefaultOptions

            Get-Content -LiteralPath (Join-Path $folder 'start.ps1') -Raw | Should -Be (Get-Content -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'start.ps1') -Raw)
            Get-Content -LiteralPath (Join-Path $folder 'logs/platform.pid') -Raw | Should -Be '123'
        }
    }

    # P13, P14, P16, P17: a platform stack takes its first list from its services stack; a services stack asks for no channel
    # and no vc-build.
    Context 'stack roles' {
        BeforeAll {
            $script:ServicesFiles = @(
                'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
                'docker-compose/elasticsearch.yml', 'docker-compose/services-elasticsearch.yml', 'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
            )
            $script:RoleRoots = [System.Collections.Generic.List[string]]::new()

            # A started services stack "services" with a platform folder "platform" beside it, whose .env holds the two lines
            # the user wrote: the role and the services folder.
            function script:New-PlatformInstallFolder {
                param([string]$EnvText = "STACK_ROLE=platform`nSERVICES_FOLDER=../services`n")
                $fixture = New-SharedStackFixture $script:ServicesFiles @('docker-compose/platform.yml')
                $script:RoleRoots.Add($fixture.Root)
                Set-Content -LiteralPath (Join-Path $fixture.PlatformFolder '.env') -Value $EnvText -NoNewline
                $fixture
            }
        }

        AfterAll {
            foreach ($root in $script:RoleRoots) {
                Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It 'writes a platform .env no secret and no services-owned key, and a COMPOSE_FILE that follows the services stack' {
            $fixture = New-PlatformInstallFolder

            $result = Invoke-Install -Folder $fixture.PlatformFolder -Bound @{ releaseChannel = 'stable'; skipElasticsearch = [switch]$true; nonInteractive = $true }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $values = Read-InstallEnv $fixture.PlatformFolder
            # Assigned first: the function returns its array wrapped, and piped or looped over directly it is one item.
            $ownedKeys = Get-ServicesOwnedKeys
            $ownedKeys.Count | Should -BeGreaterThan 10
            foreach ($key in $ownedKeys) {
                $values.Contains($key) | Should -BeFalse -Because "$key belongs to the services stack"
            }
            $values['COMPOSE_PROJECT_NAME'] | Should -BeExactly 'platform'
            $values['DB_NAME'] | Should -BeExactly 'VirtoCommerce_platform'
            $files = Get-ComposeFileList $values['COMPOSE_FILE']
            $files[0] | Should -BeExactly '../services/docker-compose.yml'
            $files | Should -Contain 'docker-compose/platform.yml'
            $files | Should -Contain 'docker-compose/frontend.yml'
            $files | Should -Contain 'docker-compose/shared-redis.yml'
            $files | Should -Not -Contain 'docker-compose/shared-elasticsearch.yml'
        }

        It 'asks a platform stack no database provider, and still leaves its services-owned keys out' {
            $fixture = New-PlatformInstallFolder
            Mock Read-Host { '' }

            $result = Invoke-Install -Folder $fixture.PlatformFolder -Bound @{ releaseChannel = 'stable' } -NonInteractive $false

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Database provider*' }
            $values = Read-InstallEnv $fixture.PlatformFolder
            (Get-ComposeFileList $values['COMPOSE_FILE']) | Should -Contain 'docker-compose/shared-postgres.yml'
            # Assigned first: the function returns its array wrapped, and piped or looped over directly it is one item.
            $ownedKeys = Get-ServicesOwnedKeys
            $ownedKeys.Count | Should -BeGreaterThan 10
            foreach ($key in $ownedKeys) {
                $values.Contains($key) | Should -BeFalse -Because "$key belongs to the services stack"
            }
        }

        It 'still asks a platform stack for its release channel' {
            $fixture = New-PlatformInstallFolder

            $result = Invoke-Install -Folder $fixture.PlatformFolder -Bound @{ nonInteractive = $true }

            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'RELEASE_CHANNEL'
            $result.Output | Should -Not -Match 'COMPOSE_FILE'
        }

        It 'keeps a platform stack''s list empty and warns that a switch could not be applied when its services folder is no services stack' {
            $fixture = New-PlatformInstallFolder "STACK_ROLE=platform`nSERVICES_FOLDER=../nowhere`n"

            $result = Invoke-Install -Folder $fixture.PlatformFolder -Bound @{ releaseChannel = 'stable'; skipRedis = [switch]$true; nonInteractive = $true }

            $result.Output | Should -Match 'COMPOSE_FILE is empty'
            (Read-InstallEnv $fixture.PlatformFolder)['COMPOSE_FILE'] | Should -BeNullOrEmpty
        }

        It 'installs a services stack with the project name, the secrets and no network name' {
            $folder = New-InstallFolder
            $null = New-Item -ItemType Directory -Path $folder
            Set-Content -LiteralPath (Join-Path $folder '.env') -Value "STACK_ROLE=services`n" -NoNewline

            $result = Invoke-Install -Folder $folder -Bound @{ dbProvider = 'postgres'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0 -Because $result.Output
            $values = Read-InstallEnv $folder
            $values['COMPOSE_PROJECT_NAME'] | Should -Not -BeNullOrEmpty
            $values['DB_PASSWORD'] | Should -Match '^[A-Za-z0-9]{16}$'
            $values['SERVICES_NETWORK_NAME'] | Should -BeNullOrEmpty
            $values['SERVICES_CERTS_VOLUME'] | Should -BeNullOrEmpty
            $values['COMPOSE_FILE'] | Should -Match 'docker-compose/services-network\.yml'
        }

        It 'asks a services stack for no release channel and updates no vc-build' {
            $folder = New-InstallFolder
            $null = New-Item -ItemType Directory -Path $folder
            Set-Content -LiteralPath (Join-Path $folder '.env') -Value "STACK_ROLE=services`n" -NoNewline
            Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Database provider*' }
            Mock Read-Host { '' }

            $result = Invoke-Install -Folder $folder -Bound @{ nonInteractive = $false } -NonInteractive $false

            $result.ExitCode | Should -Be 0 -Because $result.Output
            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Release channel*' }
            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Update vc-build*' }
            Should -Invoke Update-VcBuildTool -Times 0 -Exactly
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly
            (Read-InstallEnv $folder)['RELEASE_CHANNEL'] | Should -BeNullOrEmpty
        }

        It 'still updates vc-build for a platform stack' {
            $fixture = New-PlatformInstallFolder

            $null = Invoke-Install -Folder $fixture.PlatformFolder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            Should -Invoke Update-VcBuildTool -Times 1 -Exactly
        }

        It 'fails with a message that names STACK_ROLE when its value is not a role' {
            $folder = New-InstallFolder
            $null = New-Item -ItemType Directory -Path $folder
            Set-Content -LiteralPath (Join-Path $folder '.env') -Value "STACK_ROLE=Platform`n" -NoNewline

            { Invoke-Install -Folder $folder -Bound $script:DefaultOptions } | Should -Throw -ExpectedMessage '*STACK_ROLE*'
            Should -Invoke Invoke-SolutionBuild -Times 0 -Exactly
        }
    }

    Context 'layout-1 folder' {
        BeforeEach {
            $null = New-Item -ItemType Directory -Path $folder
            Copy-Item -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'tests/fixtures/env/layout1-postgres.env') -Destination (Join-Path $folder '.env')
            Set-Content -LiteralPath (Join-Path $folder 'start-VC-solution.ps1') -Value '# the old script'
        }

        It 'migrates a layout-1 .env that has a hand-added COMPOSE_FILE' {
            $envPath = Join-Path $folder '.env'
            Add-Content -LiteralPath $envPath -Value 'COMPOSE_FILE=docker-compose.yml;docker-compose.postgres.yml'

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['VOLUME_PREFIX'] | Should -Be 'virto'
            $values.Contains('DB_PROVIDER') | Should -BeFalse
        }

        It 'checks the migration before it copies anything: a bad .env leaves the old scripts in place' {
            Copy-Item -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'tests/fixtures/env/layout1-bad-provider.env') -Destination (Join-Path $folder '.env') -Force

            { Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true } } | Should -Throw -ExpectedMessage '*DB_PROVIDER*'

            Get-Content -LiteralPath (Join-Path $folder 'start-VC-solution.ps1') -Raw | Should -Match 'the old script'
            Join-Path $folder 'install.ps1' | Should -Not -Exist
        }

        It 'migrates .env and keeps its values' {
            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['START_LOCAL_LAYOUT'] | Should -Be '2'
            $values.Contains('DB_PROVIDER') | Should -BeFalse
            $values['DB_PASSWORD'] | Should -BeExactly 'pgPass1'
            $values['VOLUME_PREFIX'] | Should -Be 'virto'
            $values['COMPOSE_FILE'] | Should -Match 'docker-compose/postgres\.yml'
            $values['COMPOSE_FILE'] | Should -Not -Match 'https'
        }

        It 'builds without asking: the 1.x images cannot run under the new compose files' {
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Build*' }
            Mock Read-Host { 'y' }

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable' } -NonInteractive $false

            $result.ExitCode | Should -Be 0
            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Build*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly
        }

        It 'overwrites the old script with its guard and adds no other old-named script' {
            $null = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            Get-Content -LiteralPath (Join-Path $folder 'start-VC-solution.ps1') -Raw | Should -Be (Get-Content -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'start-VC-solution.ps1') -Raw)
            foreach ($name in 'build-VC-solution.ps1', 'stop-VC-solution.ps1', 'remove-VC-solution.ps1') {
                Join-Path $folder $name | Should -Not -Exist
            }
        }
    }

    Context 'required keys' {
        It 'non-interactive with missing keys fails naming them' {
            $result = Invoke-Install -Folder $folder -Bound @{ nonInteractive = $true }

            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'COMPOSE_FILE'
            $result.Output | Should -Match 'RELEASE_CHANNEL'
            Should -Invoke Invoke-SolutionBuild -Times 0 -Exactly
        }

        It 'still fills the secrets and saves what was given before it fails' {
            $null = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'edge'; nonInteractive = $true }

            $values = Read-InstallEnv $folder
            $values['RELEASE_CHANNEL'] | Should -Be 'edge'
            $values['DB_PASSWORD'] | Should -Match '^[A-Za-z0-9]{16}$'
        }

        It 'names CUSTOM_PACKAGES_JSON on the custom channel' {
            $result = Invoke-Install -Folder $folder -Bound @{ dbProvider = 'postgres'; releaseChannel = 'custom'; nonInteractive = $true }

            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'CUSTOM_PACKAGES_JSON'
        }

        It 'asks the interactive questions and applies the switches that waited for the provider answer' {
            Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Database provider*' }
            Mock Read-Host { '' }

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; allowInsecureHttp = $true } -NonInteractive $false

            $result.ExitCode | Should -Be 0
            $result.Output | Should -Not -Match 'could not be applied'
            $values = Read-InstallEnv $folder
            $values['COMPOSE_FILE'] | Should -Not -Match 'https'
            $values['FRONTEND_PORT'] | Should -Be '80'
            # Both per-run questions defaulted to yes.
            Should -Invoke Update-VcBuildTool -Times 1 -Exactly
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $NonInteractive -eq $false }
        }

        It 'saves no Docker platform file for -skipPlatform when the provider comes from the prompt' {
            Mock Read-Host { '1' } -ParameterFilter { $Prompt -like 'Database provider*' }
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Build*' }
            Mock Read-Host { '' }

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; skipPlatform = $true } -NonInteractive $false

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['SKIP_PLATFORM'] | Should -Be 'true'
            $values['COMPOSE_FILE'] | Should -Not -Match 'docker-compose/platform'
        }

        # 1.x asked "run now?" after the build, minutes after the other questions, when nobody sits there any more.
        It 'asks once whether to build and start, before the build, and has build.ps1 start without asking' {
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -NonInteractive $false

            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Build and start*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { $Start }
        }

        It 'builds a migrated folder without asking, and leaves the question whether to start to build.ps1' {
            $null = New-Item -ItemType Directory -Path $folder
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/env/layout1-postgres.env') -Destination (Join-Path $folder '.env')
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -NonInteractive $false

            Should -Invoke Read-Host -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Build and start*' }
            Should -Invoke Invoke-SolutionBuild -Times 1 -Exactly -ParameterFilter { -not $Start }
        }

        It 'asks a new user no more questions than 1.x did (6)' {
            Mock Read-Host { '' }

            $null = Invoke-Install -Folder $folder -NonInteractive $false

            # The certificate question of Request-DevCertificateTrust, mocked here, is the sixth.
            Should -Invoke Read-Host -Times 5 -Exactly
            Should -Invoke Request-DevCertificateTrust -Times 1 -Exactly
        }

        It 'skips the build when the answer to "build and start now" is no' {
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Build*' }
            Mock Read-Host { 'y' }

            $result = Invoke-Install -Folder $folder -Bound $script:DefaultOptions -NonInteractive $false

            $result.ExitCode | Should -Be 0
            Should -Invoke Update-VcBuildTool -Times 1 -Exactly
            Should -Invoke Invoke-SolutionBuild -Times 0 -Exactly
        }
    }

    Context '-allowInsecureHttp' {
        It 'lists no .https overlays and moves FRONTEND_PORT to 80' {
            $result = Invoke-Install -Folder $folder -Bound ($script:DefaultOptions + @{ allowInsecureHttp = $true })

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['COMPOSE_FILE'] | Should -Not -Match '\.https\.yml'
            $values['FRONTEND_PORT'] | Should -Be '80'
        }
    }

    Context '-customPackagesJson' {
        It 'stores a relative path as absolute, against the directory the installer was run from' {
            $null = Invoke-Install -Folder $folder -Bound @{ dbProvider = 'postgres'; releaseChannel = 'custom'; customPackagesJson = 'packages.json'; nonInteractive = $true }

            (Read-InstallEnv $folder)['CUSTOM_PACKAGES_JSON'] | Should -BeExactly ([System.IO.Path]::GetFullPath('packages.json', (Get-Location).ProviderPath))
        }
    }

    Context '.env written by a wrapper beforehand' {
        It 'keeps COMPOSE_FILE with the optional file and fills only the empty keys' {
            $null = New-Item -ItemType Directory -Path $folder
            $composeFile = (ConvertTo-ComposeFileValue (Set-ComposeModulesMode (Get-DefaultComposeFiles -Provider mysql -Https $true) admin)) + ';docker-compose/es-limited.yml'
            $document = Read-EnvFile (Join-Path (Get-TestRepositoryRoot) '.env.example')
            Set-EnvValue -Document $document -Key 'COMPOSE_FILE' -Value $composeFile
            Set-EnvValue -Document $document -Key 'DB_PASSWORD' -Value 'wrapperPassword1'
            Set-EnvValue -Document $document -Key 'PLATFORM_PORT' -Value '9000'
            Write-EnvFile -Document $document -Path (Join-Path $folder '.env')

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['COMPOSE_FILE'] | Should -BeExactly $composeFile
            $values['DB_PASSWORD'] | Should -BeExactly 'wrapperPassword1'
            $values['PLATFORM_PORT'] | Should -Be '9000'
            $values['REDIS_PASSWORD'] | Should -Match '^[A-Za-z0-9]{16}$'
            $values['RELEASE_CHANNEL'] | Should -Be 'stable'
        }

        It 'treats a file with no layout marker but a COMPOSE_FILE as layout 2, adding the keys it lacks' {
            $null = New-Item -ItemType Directory -Path $folder
            $composeFile = (ConvertTo-ComposeFileValue (Set-ComposeModulesMode (Get-DefaultComposeFiles -Provider postgres -Https $true) admin)) + ';docker-compose/es-limited.yml'
            Set-Content -LiteralPath (Join-Path $folder '.env') -Value "COMPOSE_FILE=$composeFile"

            $result = Invoke-Install -Folder $folder -Bound @{ releaseChannel = 'stable'; nonInteractive = $true }

            $result.ExitCode | Should -Be 0
            $values = Read-InstallEnv $folder
            $values['COMPOSE_FILE'] | Should -BeExactly $composeFile
            $values['START_LOCAL_LAYOUT'] | Should -Be '2'
            $values['PLATFORM_PORT'] | Should -Be '8090'
            $values['DB_PASSWORD'] | Should -Match '^[A-Za-z0-9]{16}$'
        }

        It 'leaves a layout-1 file without DB_PROVIDER to migration: fails naming DB_PROVIDER, .env untouched' {
            $null = New-Item -ItemType Directory -Path $folder
            $envPath = Join-Path $folder '.env'
            Copy-Item -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'tests/fixtures/env/layout1-no-provider.env') -Destination $envPath
            $before = [System.IO.File]::ReadAllBytes($envPath)

            $failure = $null
            try {
                $null = Invoke-Install -Folder $folder -Bound @{ dbProvider = 'postgres'; releaseChannel = 'stable'; nonInteractive = $true }
            } catch {
                $failure = $_
            }

            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'DB_PROVIDER'
            [System.IO.File]::ReadAllBytes($envPath) | Should -Be $before
            (Get-Content -LiteralPath $envPath -Raw) | Should -Not -Match 'START_LOCAL_LAYOUT=2'
            Should -Invoke Invoke-SolutionBuild -Times 0 -Exactly
        }
    }
}

Describe 'Invoke-SolutionBuild' -Tag 'Unit' {
    BeforeEach {
        $folder = New-InstallFolder
        $null = New-Item -ItemType Directory -Path $folder
        $recordPath = Join-Path $folder 'arguments.txt'
        Set-Content -LiteralPath (Join-Path $folder 'build.ps1') -Value @"
param([string]`$solutionFolder, [switch]`$installSampleData, [switch]`$nonInteractive, [switch]`$start, [Parameter(ValueFromRemainingArguments)]`$remaining)
Set-Content -LiteralPath '$recordPath' -Value "`$(`$installSampleData.IsPresent) `$(`$nonInteractive.IsPresent) `$(`$start.IsPresent) `$(`$remaining.Count)"
exit 3
"@
    }

    It 'runs the folder''s build.ps1 with the per-run switches only and returns its exit code' {
        Invoke-SolutionBuild -TargetFolder $folder -InstallSampleData $true -NonInteractive $true | Should -Be 3
        (Get-Content -LiteralPath $recordPath -Raw).Trim() | Should -Be 'True True False 0'
    }

    It 'passes -nonInteractive only when asked' {
        Invoke-SolutionBuild -TargetFolder $folder -InstallSampleData $false -NonInteractive $false | Should -Be 3
        (Get-Content -LiteralPath $recordPath -Raw).Trim() | Should -Be 'False False False 0'
    }

    It 'passes -start when the user has already said to start' {
        Invoke-SolutionBuild -TargetFolder $folder -InstallSampleData $false -NonInteractive $false -Start | Should -Be 3
        (Get-Content -LiteralPath $recordPath -Raw).Trim() | Should -Be 'False False True 0'
    }

    It 'throws when the payload delivered no build.ps1' {
        Remove-Item -LiteralPath (Join-Path $folder 'build.ps1')
        { Invoke-SolutionBuild -TargetFolder $folder -InstallSampleData $false -NonInteractive $true } | Should -Throw '*build.ps1*'
    }
}

Describe 'Copy-Payload guards' -Tag 'Unit' {
    It 'overwrites each existing old-named script with its guard and adds none' {
        $destination = New-InstallFolder
        $null = New-Item -ItemType Directory -Path $destination
        Set-Content -LiteralPath (Join-Path $destination 'remove-VC-solution.ps1') -Value '# the old script'

        Copy-Payload -Root (Get-TestRepositoryRoot) -Destination $destination

        Get-Content -LiteralPath (Join-Path $destination 'remove-VC-solution.ps1') -Raw | Should -Be (Get-Content -LiteralPath (Join-Path (Get-TestRepositoryRoot) 'remove-VC-solution.ps1') -Raw)
        foreach ($name in 'build-VC-solution.ps1', 'start-VC-solution.ps1', 'stop-VC-solution.ps1') {
            Join-Path $destination $name | Should -Not -Exist
        }
    }
}
