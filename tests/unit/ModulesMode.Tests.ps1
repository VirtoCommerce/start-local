# Who decides about the platform's modules (D13): the admin UI or the package manifest. The state is in COMPOSE_FILE:
# modules-admin.yml, modules-package.yml, or modules-undecided.yml until the release channel is known. A folder from before the
# modes has none of them.
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    $script:SyncFile = 'docker-compose/platform-modules-sync.yml'

    function script:Get-FolderMode {
        param([string]$Folder)
        Get-ModulesMode (Get-EnvComposeFiles (Read-EnvFile (Join-Path $Folder '.env')))
    }

    # What a 2.0 folder from before the modes holds: the scripts, a .env that names neither file, and a build's manifest.
    function script:New-EarlierFolder {
        param([string]$Channel, [hashtable]$Values = @{})
        $folder = New-TestSolutionFolder -Values (@{ RELEASE_CHANNEL = $Channel; CUSTOM_PACKAGES_JSON = $script:Manifest } + $Values)
        Set-Content -LiteralPath (Join-Path $folder 'vc-package.json') -Value '{ "PlatformVersion": "3.1.0", "Sources": [] }'
        $folder
    }

    $script:Manifest = Join-Path $TestDrive 'my-packages.json'
    Set-Content -LiteralPath $script:Manifest -Value '{ "PlatformVersion": "3.1.0", "Sources": [] }'
}

Describe 'the modules mode in COMPOSE_FILE' -Tag 'Unit' {
    BeforeAll {
        $script:Docker = Update-ComposeFileList -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml' -HasSourceModules $false
    }

    It 'has the sync, and with it the modules volume, only in admin mode with a Docker platform (<Mode>)' -ForEach @(
        @{ Mode = 'admin'; Synced = $true }, @{ Mode = 'package'; Synced = $false }, @{ Mode = 'undecided'; Synced = $false }
    ) {
        $files = Set-ComposeModulesMode $script:Docker $Mode
        Get-ModulesMode $files | Should -BeExactly $Mode
        ($files -ccontains $script:SyncFile) | Should -Be $Synced

        # -skipPlatform, or a platform from source, and back must not lose the choice.
        $skipped = Set-ComposeFeature $files platform $false
        $skipped | Should -Not -Contain $script:SyncFile
        Get-ModulesMode $skipped | Should -BeExactly $Mode
        (Set-ComposeFeature $skipped platform $true) | Should -Be $files
    }

    It 'switches without a warning, and leaves one marker (<From> to <To>)' -ForEach @(
        @{ From = 'admin'; To = 'package' }, @{ From = 'package'; To = 'admin' }, @{ From = 'undecided'; To = 'admin' }, @{ From = 'undecided'; To = 'package' }
    ) {
        $files = Set-ComposeModulesMode (Set-ComposeModulesMode $script:Docker $From) $To -WarningVariable warnings -WarningAction SilentlyContinue

        Get-ModulesMode $files | Should -BeExactly $To
        @($files | Where-Object { $_ -like 'docker-compose/modules-*' }) | Should -HaveCount 1
        $warnings | Should -BeNullOrEmpty
    }

    It 'is not saved in a list from before the modes' {
        Get-ModulesMode $script:Docker | Should -BeNullOrEmpty
        $script:Docker | Should -Not -Contain $script:SyncFile
    }

    It 'reads the sync file without a marker as admin, and keeps it through every change of the list' {
        $legacy = $script:Docker + $script:SyncFile
        Get-ModulesMode $legacy | Should -BeExactly 'admin'

        $files = Set-ComposeFeature $legacy redis $true
        $files | Should -Contain $script:SyncFile
        Get-ModulesMode (Set-ComposeFeature $files platform $false) | Should -BeExactly 'admin'
    }

    It 'warns about a second mode that was listed by hand, and keeps package (<Added>)' -ForEach @(
        @{ Added = 'docker-compose/platform-modules-sync.yml' }, @{ Added = 'docker-compose/modules-admin.yml' }
    ) {
        $files = Update-ComposeFileList -ComposeFiles ((Set-ComposeModulesMode $script:Docker package) + $Added) -HasSourceModules $false -WarningVariable warnings -WarningAction SilentlyContinue

        Get-ModulesMode $files | Should -BeExactly 'package'
        $files | Should -Not -Contain $Added
        $warnings | Should -HaveCount 1
        "$warnings" | Should -BeLike "*$Added*-modulesManagedBy*"
    }

    It 'keeps the mode in a platform stack, over a change of its services stack' {
        $info = [pscustomobject]@{ Folder = Join-Path $TestDrive 'svc'; Features = [pscustomobject]@{ Provider = 'mysql'; Https = $true; Elasticsearch = $false; Redis = $false; Mailpit = $false } }
        $files = Set-ComposeModulesMode (Get-DefaultPlatformComposeFiles $info 'docker' (Join-Path $TestDrive 'tenant')) package -Role platform

        $files[0] | Should -BeExactly '../svc/docker-compose.yml'
        Get-ModulesMode (Sync-PlatformComposeFiles $files $info (Join-Path $TestDrive 'tenant')) | Should -BeExactly 'package'
    }
}

Describe 'the modules mode at install' -Tag 'Unit' {
    BeforeEach {
        Mock Update-VcBuildTool { $true }
        Mock Invoke-SolutionBuild { 0 }
        Mock Request-DevCertificateTrust { }
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))

        function script:Invoke-ModeInstall {
            param([string]$Folder, [hashtable]$Bound = @{}, [bool]$NonInteractive = $true)
            $script:InstallOutput = Invoke-PayloadInstall -PayloadPath (Get-TestRepositoryRoot) -TargetFolder $Folder -Bound $Bound -NonInteractive $NonInteractive *>&1 | Out-String
        }
    }

    It 'follows the channel in a new folder: <Channel> gets <Expected>' -ForEach @(
        @{ Channel = 'stable'; Expected = 'admin' }
        @{ Channel = 'stable:16'; Expected = 'admin' }
        @{ Channel = 'edge'; Expected = 'admin' }
        @{ Channel = 'custom'; Expected = 'package' }
    ) {
        Invoke-ModeInstall $folder @{ dbProvider = 'postgres'; releaseChannel = $Channel; customPackagesJson = $script:Manifest }

        Get-FolderMode $folder | Should -BeExactly $Expected -Because $script:InstallOutput
    }

    It 'follows the channel that the user answers after the provider question' {
        Mock Read-Host { '' }
        Mock Read-Host { '3' } -ParameterFilter { $Prompt -like 'Release channel*' }
        Mock Read-Host { $script:Manifest } -ParameterFilter { $Prompt -like 'Path or URL*' }

        Invoke-ModeInstall $folder -NonInteractive $false

        Get-FolderMode $folder | Should -BeExactly 'package' -Because $script:InstallOutput
    }

    It 'still follows the channel when an earlier run stopped before it was known' {
        Invoke-ModeInstall $folder @{ dbProvider = 'postgres' }
        Get-FolderMode $folder | Should -BeExactly 'undecided'

        Invoke-ModeInstall $folder @{ releaseChannel = 'custom'; customPackagesJson = $script:Manifest }
        Get-FolderMode $folder | Should -BeExactly 'package'
    }

    # What the message of the first run tells the user to do: pass the missing parameter, or set the key in .env.
    It 'still follows the channel after a first run that stopped: <Label>' -ForEach @(
        @{ Label = 'the provider was missing'; First = @{ releaseChannel = 'custom' }; Second = @{ dbProvider = 'postgres' }; Set = @{} }
        @{ Label = 'the channel was missing and set in .env'; First = @{ dbProvider = 'postgres' }; Second = @{}; Set = @{ RELEASE_CHANNEL = 'custom' } }
    ) {
        Invoke-ModeInstall $folder ($First + @{ customPackagesJson = $script:Manifest })
        $document = Read-EnvFile (Join-Path $folder '.env')
        foreach ($key in $Set.Keys) { Set-EnvValue -Document $document -Key $key -Value $Set[$key] }
        Write-EnvFile -Document $document -Path (Join-Path $folder '.env')

        Invoke-ModeInstall $folder $Second

        Get-FolderMode $folder | Should -BeExactly 'package' -Because $script:InstallOutput
    }

    It 'says that an explicit choice must be passed again when there is no list to save it in' {
        Invoke-ModeInstall $folder @{ releaseChannel = 'stable'; modulesManagedBy = 'package' }

        $script:InstallOutput | Should -BeLike '*-modulesManagedBy*was not saved*pass it again*'
    }

    It 'keeps an explicit choice while no platform runs in Docker, over the build that follows (<Mode>, <Label>)' -Skip:$IsWindows -ForEach @(
        @{ Mode = 'admin'; Label = '-skipPlatform'; Bound = @{ skipPlatform = [switch]$true } }
        @{ Mode = 'package'; Label = '-skipPlatform'; Bound = @{ skipPlatform = [switch]$true } }
    ) {
        Invoke-ModeInstall $folder ($Bound + @{ dbProvider = 'postgres'; releaseChannel = $(if ($Mode -eq 'admin') { 'custom' } else { 'stable' }); customPackagesJson = $script:Manifest; modulesManagedBy = $Mode; skipFrontend = [switch]$true; allowInsecureHttp = [switch]$true })
        Get-FolderMode $folder | Should -BeExactly $Mode
        Mock Read-YesNo { $false }

        $output = & (Join-Path $folder 'build.ps1') -solutionFolder $folder -nonInteractive *>&1 | Out-String

        Get-FolderMode $folder | Should -BeExactly $Mode -Because $output
        Invoke-ModeInstall $folder @{ skipPlatform = [switch]$false }
        Get-FolderMode $folder | Should -BeExactly $Mode
    }

    It 'follows the channel in a platform stack, and keeps its services stack in the list' {
        $fixture = New-SharedStackFixture @('docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml') @('docker-compose/platform.yml')
        try {
            Set-Content -LiteralPath (Join-Path $fixture.PlatformFolder '.env') -Value 'STACK_ROLE=platform', 'SERVICES_FOLDER=../services'

            Invoke-ModeInstall $fixture.PlatformFolder @{ releaseChannel = 'custom'; customPackagesJson = $script:Manifest }

            $files = Get-EnvComposeFiles (Read-EnvFile (Join-Path $fixture.PlatformFolder '.env'))
            Get-ModulesMode $files | Should -BeExactly 'package' -Because $script:InstallOutput
            $files[0] | Should -BeExactly '../services/docker-compose.yml'
            $files | Should -Contain 'docker-compose/platform-shared-postgres.yml'
        }
        finally {
            Remove-Item -LiteralPath $fixture.Root -Recurse -Force -ErrorAction Ignore
        }
    }

    It 'follows the channel of a .env written beforehand (<Label>)' -ForEach @(
        @{ Label = 'a list'; ComposeFile = 'docker-compose.yml;docker-compose/postgres.yml;docker-compose/platform.yml'; Expected = 'package' }
        @{ Label = 'a list that names admin'; ComposeFile = 'docker-compose.yml;docker-compose/postgres.yml;docker-compose/platform.yml;docker-compose/platform-modules-sync.yml'; Expected = 'admin' }
    ) {
        $null = New-Item -ItemType Directory -Path $folder
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value "COMPOSE_FILE=$ComposeFile", 'RELEASE_CHANNEL=custom', "CUSTOM_PACKAGES_JSON=$script:Manifest"

        Invoke-ModeInstall $folder

        Get-FolderMode $folder | Should -BeExactly $Expected -Because $script:InstallOutput
    }

    It 'takes an explicit choice over the default (<Channel>, <Mode>)' -ForEach @(
        @{ Channel = 'custom'; Mode = 'admin' }, @{ Channel = 'stable'; Mode = 'package' }
    ) {
        Invoke-ModeInstall $folder @{ dbProvider = 'postgres'; releaseChannel = $Channel; customPackagesJson = $script:Manifest; modulesManagedBy = $Mode }
        Get-FolderMode $folder | Should -BeExactly $Mode -Because $script:InstallOutput

        Invoke-ModeInstall $folder
        Get-FolderMode $folder | Should -BeExactly $Mode
    }

    It 'takes an explicit choice when the provider is asked for' {
        Mock Read-Host { '' }

        Invoke-ModeInstall $folder @{ modulesManagedBy = 'package' } -NonInteractive $false

        Get-FolderMode $folder | Should -BeExactly 'package' -Because $script:InstallOutput
    }

    It 'follows the channel of a migrated 1.x folder (<Channel>)' -ForEach @(
        @{ Channel = 'custom'; Expected = 'package' }, @{ Channel = 'stable'; Expected = 'admin' }
    ) {
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'backend')
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/env/layout1-postgres.env') -Destination (Join-Path $folder '.env')
        Set-Content -LiteralPath (Join-Path $folder 'start-VC-solution.ps1') -Value '# 1.x'
        # An edge build of 1.x left its manifest under this name.
        Copy-Item -LiteralPath $script:Manifest -Destination (Join-Path $folder 'vc-package.json')

        Invoke-ModeInstall $folder @{ releaseChannel = $Channel; customPackagesJson = $script:Manifest }

        Get-FolderMode $folder | Should -BeExactly $Expected -Because $script:InstallOutput
    }

    It 'follows the channel that is set in .env after stop.ps1 or start.ps1 migrated the 1.x folder' {
        $null = New-Item -ItemType Directory -Path $folder
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/env/layout1-postgres.env') -Destination (Join-Path $folder '.env')
        Copy-Item -LiteralPath $script:Manifest -Destination (Join-Path $folder 'vc-package.json')
        $null = Invoke-StartLocalMigration $folder 6>&1
        $document = Read-EnvFile (Join-Path $folder '.env')
        Set-EnvValue -Document $document -Key 'RELEASE_CHANNEL' -Value 'custom'
        Set-EnvValue -Document $document -Key 'CUSTOM_PACKAGES_JSON' -Value $script:Manifest
        Write-EnvFile -Document $document -Path (Join-Path $folder '.env')

        Invoke-ModeInstall $folder

        Get-FolderMode $folder | Should -BeExactly 'package' -Because $script:InstallOutput
    }

    It 'keeps admin in a 2.0 folder without a saved mode (<Label>)' -ForEach @(
        @{ Label = 'custom, installed but never built'; Channel = 'custom'; Bound = @{}; KeepData = $false; NeverBuilt = $true }
        @{ Label = 'custom'; Channel = 'custom'; Bound = @{}; KeepData = $false }
        @{ Label = 'stable'; Channel = 'stable'; Bound = @{}; KeepData = $false }
        @{ Label = 'stable that moves to custom'; Channel = 'stable'; Bound = @{ releaseChannel = 'custom' }; KeepData = $false }
        @{ Label = 'custom, after remove.ps1 -keepData'; Channel = 'custom'; Bound = @{}; KeepData = $true }
    ) {
        $folder = New-EarlierFolder $Channel
        if ($NeverBuilt) {
            Remove-Item -LiteralPath (Join-Path $folder 'vc-package.json')
        }
        if ($KeepData) {
            Get-ChildItem -LiteralPath $folder -Force | Where-Object { $_.Name -notin '.env', 'vc-package.json' } | Remove-Item -Recurse -Force
        }
        Get-FolderMode $folder | Should -BeNullOrEmpty

        Invoke-ModeInstall $folder $Bound

        Get-FolderMode $folder | Should -BeExactly 'admin' -Because $script:InstallOutput
    }

    It 'keeps the saved mode when the channel changes later (<From> to <To>)' -ForEach @(
        @{ From = 'stable'; To = 'custom'; Saved = 'admin' }, @{ From = 'custom'; To = 'stable'; Saved = 'package' }
    ) {
        Invoke-ModeInstall $folder @{ dbProvider = 'postgres'; releaseChannel = $From; customPackagesJson = $script:Manifest }
        Get-FolderMode $folder | Should -BeExactly $Saved

        Invoke-ModeInstall $folder @{ releaseChannel = $To }

        Get-FolderMode $folder | Should -BeExactly $Saved -Because $script:InstallOutput
    }

    It 'ignores the parameter in a services stack, with a warning' {
        $null = New-Item -ItemType Directory -Path $folder
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value 'STACK_ROLE=services'

        Invoke-ModeInstall $folder @{ dbProvider = 'postgres'; modulesManagedBy = 'package' }

        $script:InstallOutput | Should -BeLike '*-modulesManagedBy is not applied in a services stack*'
        Get-FolderMode $folder | Should -BeNullOrEmpty
    }
}

Describe 'the modules mode at build' -Tag 'Unit' -Skip:$IsWindows {
    BeforeEach {
        $script:FakeBin = Join-Path $TestDrive "fake-bin-$([guid]::NewGuid().ToString('N'))"
        $null = New-FakeCommand $script:FakeBin 'vc-build'
        $null = New-FakeCommand $script:FakeBin 'docker'
        Mock Save-PlatformDockerfile { }
        Mock Read-YesNo { $false }

        function script:Invoke-ModeBuild {
            param([string]$Folder, [hashtable]$Bound = @{})
            $previousPath = $env:PATH
            $env:PATH = "$script:FakeBin$([System.IO.Path]::PathSeparator)$previousPath"
            try {
                $output = & (Join-Path $Folder 'build.ps1') -solutionFolder $Folder -nonInteractive @Bound *>&1 | Out-String
                $LASTEXITCODE | Should -Be 0 -Because $output
                $output
            }
            finally {
                $env:PATH = $previousPath
            }
        }
    }

    It 'keeps admin in an earlier 2.0 folder on custom, and names the other mode in one line' {
        $folder = New-EarlierFolder 'custom'

        $output = Invoke-ModeBuild $folder

        Get-FolderMode $folder | Should -BeExactly 'admin'
        @($output -split "`n" | Where-Object { $_ -like '*-modulesManagedBy package*' }) | Should -HaveCount 1
        $output | Should -BeLike "*$script:Manifest*"
    }

    It 'keeps the saved mode when -releaseChannel changes the channel, and names the other mode (<From> to <To>)' -ForEach @(
        @{ From = 'stable'; To = 'custom'; Saved = 'admin'; Other = 'package' }, @{ From = 'custom'; To = 'edge'; Saved = 'package'; Other = 'admin' }
    ) {
        $folder = New-EarlierFolder $From
        Invoke-ModeBuild $folder @{ modulesManagedBy = $Saved } | Should -Not -BeLike '*-modulesManagedBy*' -Because 'the user has just chosen'

        $output = Invoke-ModeBuild $folder @{ releaseChannel = $To }

        Get-FolderMode $folder | Should -BeExactly $Saved
        @($output -split "`n" | Where-Object { $_ -like "*-modulesManagedBy $Other*" }) | Should -HaveCount 1
    }

    It 'follows the channel when the folder gets its first one here' {
        $folder = New-TestSolutionFolder -Values @{ RELEASE_CHANNEL = ''; CUSTOM_PACKAGES_JSON = $script:Manifest }

        $output = Invoke-ModeBuild $folder @{ releaseChannel = 'custom' }

        Get-FolderMode $folder | Should -BeExactly 'package'
        # The one place that says what the default means: the user's own manifest, not vc-package.json, is the file to edit.
        $output | Should -BeLike "*$script:Manifest*"
        $output | Should -Not -BeLike '*-modulesManagedBy*'
    }

    It 'follows the channel of a prepared .env that names it, in a folder without a build' {
        $folder = New-TestSolutionFolder -Values @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = $script:Manifest }

        $null = Invoke-ModeBuild $folder

        Get-FolderMode $folder | Should -BeExactly 'package'
    }

    It 'says nothing about the modes on stable with the default' {
        $folder = New-EarlierFolder 'stable'

        Invoke-ModeBuild $folder | Should -Not -BeLike '*modulesManagedBy*'
    }
}

Describe 'Get-PackageSourceName' -Tag 'Unit' {
    It 'names the file the user edits: <Label>' -ForEach @(
        @{ Label = 'custom'; Values = @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = '/home/me/my.json' }; Expected = '/home/me/my.json (CUSTOM_PACKAGES_JSON)' }
        @{ Label = 'stable'; Values = @{ RELEASE_CHANNEL = 'stable'; CUSTOM_PACKAGES_JSON = '/home/me/my.json' }; Expected = 'vc-package.json' }
    ) {
        Get-PackageSourceName -EnvValues $Values | Should -BeExactly $Expected
    }
}

Describe 'the modules mode at start' -Tag 'Unit' {
    BeforeEach {
        # start stops at the preflight; what it would write is already in the list the preflight gets.
        Mock Invoke-Preflight { $global:ModesPreflightFiles = $ComposeFiles; , [string[]]@('stop here') }
        Mock Get-DockerEngineWarning { }
    }
    AfterAll { Remove-Variable -Name ModesPreflightFiles -Scope Global -ErrorAction Ignore }

    It 'switches a saved mode with -modulesManagedBy (<From> to <To>)' -ForEach @(@{ From = 'admin'; To = 'package' }, @{ From = 'package'; To = 'admin' }) {
        $files = Update-ComposeFileList -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml' -HasSourceModules $false
        $folder = New-TestSolutionFolder -ComposeFiles (Set-ComposeModulesMode $files $From)

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive *>&1
        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly $From

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive -modulesManagedBy $To *>&1
        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly $To
    }

    It 'keeps admin in an earlier 2.0 folder on custom, with its modules volume' {
        $folder = New-EarlierFolder 'custom'

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive *>&1

        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly 'admin'
        $global:ModesPreflightFiles | Should -Contain $script:SyncFile
    }
}

Describe 'the module lists read from the volume' -Tag 'Unit' {
    BeforeAll {
        function script:New-NativeAnswer {
            param([string[]]$Output = @(), [int]$ExitCode = 0, [string[]]$ErrorOutput = @(), [string]$Problem)
            [pscustomobject]@{ ExitCode = $ExitCode; Output = $Output; ErrorOutput = $ErrorOutput; Problem = $(if ($Problem) { $Problem }) }
        }
        $script:PackagePath = Join-Path $TestDrive 'package.json'
        Set-Content -LiteralPath $script:PackagePath -Value '{ "PlatformVersion": "3.1.0", "Sources": [ { "Name": "x", "Modules": [ { "Id": "Cart", "Version": "3.2.0" }, { "Id": "Orders", "Version": "3.2.0" }, { "Id": "Quote", "Version": "3.2.0" } ] } ] }'
        $script:SwitchArguments = @{ VolumeName = 'acme_platform-modules'; Image = 'vc-platform:acme-latest'; PackageManifestPath = $script:PackagePath; PackageSource = 'my.json (CUSTOM_PACKAGES_JSON)' }
    }

    It 'gives the ids the platform container reports, and warns when it gives no answer' {
        Mock Invoke-NativeWithin { New-NativeAnswer 'Cart', 'Orders' }
        Get-UninstalledModuleIds | Should -Be 'Cart', 'Orders'

        Mock Invoke-NativeWithin { New-NativeAnswer -Problem 'did not answer within 20 s' }
        Get-UninstalledModuleIds -WarningVariable warnings -WarningAction SilentlyContinue | Should -BeNullOrEmpty
        "$warnings" | Should -BeLike '*did not answer*'
    }

    It 'warns about each older version and each unused module when the package takes over' {
        Mock Invoke-NativeWithin { New-NativeAnswer } -ParameterFilter { $Arguments[0] -ceq 'volume' }
        Mock Invoke-NativeWithin { New-NativeAnswer 'Cart 3.10.0', 'Orders 3.1.0', 'Quote 3.2.0', 'Extra 1.0.0', 'Mine 2.0.0' } -ParameterFilter { $Arguments[0] -ceq 'run' }

        $warnings = @(Get-PackageSwitchWarnings @script:SwitchArguments -SourceModuleIds 'Mine')

        $warnings | Should -HaveCount 2
        $warnings[0] | Should -BeLike '*Cart 3.10.0 -> 3.2.0.*my.json (CUSTOM_PACKAGES_JSON)*'
        $warnings[0] | Should -Not -BeLike '*Orders*'
        $warnings[1] | Should -BeLike '*: Extra.*my.json (CUSTOM_PACKAGES_JSON)*-modulesManagedBy admin*'
        Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { $Arguments -contains 'acme_platform-modules:/platform-modules' -and $Arguments -contains 'vc-platform:acme-latest' }
    }

    It 'does not ask, nor create a volume, when there is none' {
        Mock Invoke-NativeWithin { New-NativeAnswer -ExitCode 1 -ErrorOutput 'no such volume' }

        Get-PackageSwitchWarnings @script:SwitchArguments | Should -BeNullOrEmpty

        Should -Invoke Invoke-NativeWithin -Times 0 -ParameterFilter { $Arguments[0] -ceq 'run' }
    }

    It 'says so when the versions could not be compared' {
        Mock Invoke-NativeWithin { New-NativeAnswer } -ParameterFilter { $Arguments[0] -ceq 'volume' }
        Mock Invoke-NativeWithin { New-NativeAnswer -ExitCode 125 -ErrorOutput 'daemon says no' } -ParameterFilter { $Arguments[0] -ceq 'run' }

        Get-PackageSwitchWarnings @script:SwitchArguments | Should -BeLike '*could not compare*daemon says no*'
    }
}
