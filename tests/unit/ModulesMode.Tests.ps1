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

    It 'keeps an explicit choice while no platform runs in Docker, over the build that follows (<Mode>)' -Skip:$IsWindows -ForEach @(@{ Mode = 'admin' }, @{ Mode = 'package' }) {
        Invoke-ModeInstall $folder (@{ skipPlatform = [switch]$true; dbProvider = 'postgres'; releaseChannel = $(if ($Mode -eq 'admin') { 'custom' } else { 'stable' }); customPackagesJson = $script:Manifest; modulesManagedBy = $Mode; skipFrontend = [switch]$true; allowInsecureHttp = [switch]$true })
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

    # The mode changes nothing there, and an uninstall in the admin UI deletes the folder: no line may call it harmless.
    It 'says nothing about the modes with a whole modules folder in MODULE_SOURCE_PATHS' {
        $modules = Join-Path $TestDrive "modules-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $modules
        $folder = New-EarlierFolder 'custom' @{ MODULE_SOURCE_PATHS = $modules }

        $output = Invoke-ModeBuild $folder @{ modulesManagedBy = 'package' }

        $output | Should -Not -BeLike '*lost with the container*'
    }

    It 'says nothing about the modes on stable with the default' {
        $folder = New-EarlierFolder 'stable'

        Invoke-ModeBuild $folder | Should -Not -BeLike '*modulesManagedBy*'
    }
}

Describe 'the modules mode at start' -Tag 'Unit' {
    BeforeEach {
        # start stops at the preflight; what it would write is already in the list the preflight gets.
        Mock Invoke-Preflight { $global:ModesPreflightFiles = $ComposeFiles; , [string[]]@('stop here') }
        Mock Get-DockerEngineWarning { }
    }
    AfterAll { Remove-Variable -Name ModesPreflightFiles -Scope Global -ErrorAction Ignore }

    It 'switches with -modulesManagedBy (<Mode>)' -ForEach @(@{ Mode = 'package' }, @{ Mode = 'admin' }) {
        $folder = New-EarlierFolder 'stable'

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive -modulesManagedBy $Mode *>&1

        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly $Mode
    }

    It 'keeps admin in an earlier 2.0 folder on custom' {
        $folder = New-EarlierFolder 'custom'

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive *>&1

        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly 'admin'
    }

    # A checkout whose user wrote .env by hand, with the platform from source or skipped, so start comes before a build.
    It 'follows the channel of a prepared .env in a folder that was never built (<Channel>)' -ForEach @(@{ Channel = 'custom'; Mode = 'package' }, @{ Channel = 'stable'; Mode = 'admin' }) {
        $folder = New-EarlierFolder $Channel
        Remove-Item -LiteralPath (Join-Path $folder 'vc-package.json')

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive *>&1

        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly $Mode
    }

    It 'follows the channel in a folder that has not decided yet (<Channel>)' -ForEach @(@{ Channel = 'custom'; Mode = 'package' }, @{ Channel = 'stable'; Mode = 'admin' }) {
        $folder = New-EarlierFolder $Channel
        $envPath = Join-Path $folder '.env'
        $document = Read-EnvFile $envPath
        Set-EnvValue $document 'COMPOSE_FILE' ((Set-ComposeModulesMode (Get-EnvComposeFiles $document) undecided) -join (Get-ComposeSeparator $document))
        Write-EnvFile -Document $document -Path $envPath
        Get-FolderMode $folder | Should -BeExactly 'undecided'

        $null = & (Join-Path $folder 'start.ps1') -solutionFolder $folder -nonInteractive *>&1

        Get-ModulesMode $global:ModesPreflightFiles | Should -BeExactly $Mode
    }
}

Describe 'Get-PackageSourceName' -Tag 'Unit' {
    It 'names the file the user edits: <Label>' -ForEach @(
        @{ Label = 'custom'; Values = @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = '/home/me/my.json' }; Expected = '/home/me/my.json (CUSTOM_PACKAGES_JSON)' }
        @{ Label = 'custom from a URL, which may hold a token'; Values = @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = 'https://me:secret@example.com/key/my.json?sig=secret' }; Expected = 'your package manifest (CUSTOM_PACKAGES_JSON)' }
        @{ Label = 'stable'; Values = @{ RELEASE_CHANNEL = 'stable'; CUSTOM_PACKAGES_JSON = '/home/me/my.json' }; Expected = 'vc-package.json' }
    ) {
        Get-PackageSourceName -EnvValues $Values | Should -BeExactly $Expected
    }
}

Describe 'what start reads from the modules volume' -Tag 'Unit' {
    BeforeAll {
        # What Invoke-NativeWithin returns.
        function script:New-NativeAnswer {
            param([string[]]$Output = @(), [Nullable[int]]$ExitCode = 0, [string[]]$ErrorOutput = @(), [string]$Problem)
            [pscustomobject]@{ ExitCode = $(if (-not $Problem) { $ExitCode }); Output = $Output; ErrorOutput = $ErrorOutput; Problem = $(if ($Problem) { $Problem }) }
        }
        $script:Package = [pscustomobject]@{ PlatformVersion = '3.1.0'; Modules = [ordered]@{ Cart = '3.2.0'; Orders = '3.2.0'; Quote = '3.2.0' } }
        $script:SwitchArguments = @{ VolumeName = 'acme_platform-modules'; Image = 'vc-platform:acme-latest'; EnvValues = @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = '/my.json' } }
    }

    Context 'Get-UninstalledModuleIds' {
        It 'asks the platform container, and tells none from unknown' {
            Mock Invoke-NativeWithin { New-NativeAnswer 'Cart', 'Orders' }
            (Get-UninstalledModuleIds) | Should -Be 'Cart', 'Orders'
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter {
                $Command -ceq 'docker' -and ($Arguments[0..5] -join ' ') -ceq 'compose exec -T vc-platform-web bash -c' -and $Arguments[6] -ceq $script:UninstalledModulesShell
            }

            Mock Invoke-NativeWithin { New-NativeAnswer }
            $none = Get-UninstalledModuleIds
            ($null -eq $none) | Should -BeFalse
            $none | Should -HaveCount 0

            Mock Invoke-NativeWithin { New-NativeAnswer -Problem 'did not answer within 20 s' }
            $unknown = Get-UninstalledModuleIds -WarningVariable warnings -WarningAction SilentlyContinue
            ($null -eq $unknown) | Should -BeTrue
            "$warnings" | Should -BeLike '*did not answer*'
        }
    }

    Context 'Get-PackageSwitchReport' {
        BeforeEach {
            Mock Invoke-NativeWithin { New-NativeAnswer } -ParameterFilter { $Arguments[0] -ceq 'volume' }
        }

        It 'names each older version, each one it cannot compare, and each unused module' {
            Mock Invoke-NativeWithin { New-NativeAnswer 'Cart 3.10.0', 'Orders 3.1.0', 'Quote 3.2.0.4', 'Extra 1.0.0', 'Mine 2.0.0' } -ParameterFilter { $Arguments[0] -ceq 'run' }

            $report = Get-PackageSwitchReport @script:SwitchArguments -Package $script:Package -SourceModuleIds 'Mine'

            $report.IsCompared | Should -BeTrue
            $report.Warnings | Should -HaveCount 3
            $report.Warnings[0] | Should -BeLike '*Cart 3.10.0 -> 3.2.0.*set them in /my.json (CUSTOM_PACKAGES_JSON) and run ./build.ps1*'
            $report.Warnings[0] | Should -Not -BeLike '*Orders*'
            $report.Warnings[1] | Should -BeLike '*Quote 3.2.0.4 -> 3.2.0*'
            $report.Warnings[2] | Should -BeLike '*: Extra.*/my.json (CUSTOM_PACKAGES_JSON)*-modulesManagedBy admin*'
            # Read-only, and no volume or network of its own.
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter {
                ($Arguments[0..8] -join ' ') -ceq 'run --rm --network none -v acme_platform-modules:/platform-modules:ro --entrypoint bash vc-platform:acme-latest' -and $Arguments[9] -ceq '-c' -and $Arguments[10] -ceq $script:VolumeVersionsShell
            }
        }

        # vc-build update sets the versions in vc-package.json to the channel's, so a version cannot be pinned there.
        It 'does not advise to set a version in vc-package.json on <Channel>' -ForEach @(@{ Channel = 'stable' }, @{ Channel = 'stable:16' }, @{ Channel = 'edge' }) {
            Mock Invoke-NativeWithin { New-NativeAnswer 'Cart 3.10.0' } -ParameterFilter { $Arguments[0] -ceq 'run' }

            $report = Get-PackageSwitchReport -VolumeName 'v' -Image 'i' -EnvValues @{ RELEASE_CHANNEL = $Channel } -Package $script:Package

            $report.Warnings[0] | Should -BeLike '*-modulesManagedBy admin*custom*'
            $report.Warnings[0] | Should -Not -BeLike '*set them in*'
        }

        It 'reports nothing more once it was reported, and nothing without a volume, which it does not create' {
            Mock Invoke-NativeWithin { New-NativeAnswer } -ParameterFilter { $Arguments[0] -ceq 'run' }
            $report = Get-PackageSwitchReport @script:SwitchArguments -Package $script:Package
            $report.Warnings | Should -HaveCount 0
            $report.IsCompared | Should -BeFalse

            Mock Invoke-NativeWithin { New-NativeAnswer -ExitCode 1 -ErrorOutput 'Error response from daemon: get acme_platform-modules: no such volume' } -ParameterFilter { $Arguments[0] -ceq 'volume' }
            Mock Invoke-NativeWithin { throw 'not expected' } -ParameterFilter { $Arguments[0] -ceq 'run' }
            (Get-PackageSwitchReport @script:SwitchArguments -Package $script:Package).Warnings | Should -HaveCount 0
        }

        It 'says that it could not compare, and does not count it as reported: <Label>' -ForEach @(
            @{ Label = 'Docker does not answer'; Volume = @{ Problem = 'did not answer within 20 s' }; Run = @{}; HasPackage = $true; Expected = '*did not answer*' }
            @{ Label = 'the volume cannot be read'; Volume = @{}; Run = @{ ExitCode = 125; ErrorOutput = 'daemon says no' }; HasPackage = $true; Expected = '*daemon says no*' }
            @{ Label = 'there is no vc-package.json'; Volume = @{}; Run = @{ Output = 'Cart 3.10.0' }; HasPackage = $false; Expected = '*vc-package.json*' }
        ) {
            Mock Invoke-NativeWithin { New-NativeAnswer @Volume } -ParameterFilter { $Arguments[0] -ceq 'volume' }
            Mock Invoke-NativeWithin { New-NativeAnswer @Run } -ParameterFilter { $Arguments[0] -ceq 'run' }

            $report = Get-PackageSwitchReport @script:SwitchArguments -Package $(if ($HasPackage) { $script:Package })

            $report.Warnings | Should -HaveCount 1
            $report.Warnings[0] | Should -BeLike '*could not compare*'
            $report.Warnings[0] | Should -BeLike $Expected
            $report.IsCompared | Should -BeFalse
        }
    }

    # The three users of the note on the volume must name the same file.
    It 'Set-PackageSwitchReported writes the note that the versions'' shell looks for and modules-sync removes' {
        Mock Invoke-NativeWithin { New-NativeAnswer }

        Set-PackageSwitchReported -VolumeName 'acme_platform-modules' -Image 'vc-platform:acme-latest'

        Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter {
            $Command -ceq 'docker' -and ($Arguments -join ' ') -ceq 'run --rm --network none -v acme_platform-modules:/platform-modules --entrypoint touch vc-platform:acme-latest /platform-modules/.start-local-package'
        }
        $script:VolumeVersionsShell | Should -BeLike '*cd /platform-modules*-f .start-local-package*'
        Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../docker-compose/platform-modules-sync.yml') -Raw | Should -BeLike '*rm -f "$$volume/.start-local-package"*'
    }

    Context 'Get-ModulesSyncResult' {
        BeforeEach {
            Mock Get-ServiceState { [pscustomobject]@{ Id = 'abc'; Status = 'exited'; StartedAt = '2026-12-29T12:00:00Z'; Problem = $null } }
            Mock Invoke-NativeWithin { New-NativeAnswer 'Kept Cart 3.10.0 from the admin UI: the image has 3.2.0' } -ParameterFilter { $Arguments -contains 'logs' }
        }

        It 'gives the lines of the last run only, and whether it failed (exit code <Code>)' -ForEach @(@{ Code = '0'; Failed = $false }, @{ Code = '1'; Failed = $true }) {
            Mock Invoke-NativeWithin { New-NativeAnswer $Code } -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            $result = Get-ModulesSyncResult

            $result.Failed | Should -Be $Failed
            $result.Lines | Should -Be 'Kept Cart 3.10.0 from the admin UI: the image has 3.2.0'
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'compose logs --no-log-prefix --since 2026-12-29T12:00:00Z modules-sync' }
        }

        It 'does not call a run failed that has not ended, or whose exit code Docker does not give (<Label>)' -ForEach @(
            @{ Label = 'still running'; Status = 'running'; Exit = @{ Output = '1' } }
            @{ Label = 'no answer'; Status = 'exited'; Exit = @{ Problem = 'did not answer within 20 s' } }
        ) {
            $state = [pscustomobject]@{ Id = 'abc'; Status = $Status; StartedAt = '2026-12-29T12:00:00Z'; Problem = $null }
            Mock Get-ServiceState { $state }.GetNewClosure()
            $answer = New-NativeAnswer @Exit
            Mock Invoke-NativeWithin { $answer }.GetNewClosure() -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            (Get-ModulesSyncResult).Failed | Should -BeFalse
        }

        It 'has nothing to say when there is no such container' {
            Mock Get-ServiceState { [pscustomobject]@{ Id = $null; Status = $null; StartedAt = $null; Problem = 'modules-sync has no container' } }

            $result = Get-ModulesSyncResult

            $result.Failed | Should -BeFalse
            $result.Lines | Should -HaveCount 0
        }
    }

    It 'hands bash no carriage return, also from a Windows checkout with CRLF' {
        $copy = Join-Path $TestDrive 'modules-mode.ps1'
        [System.IO.File]::WriteAllText($copy, ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '../../scripts/modules-mode.ps1')) -replace "`r?`n", "`r`n"))
        . $copy

        $script:UninstalledModulesShell | Should -Not -Match "`r"
        $script:VolumeVersionsShell | Should -Not -Match "`r"
    }
}
