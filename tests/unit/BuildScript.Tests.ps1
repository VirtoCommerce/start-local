# build.ps1 end to end with a fake vc-build and a fake docker on PATH (Linux and macOS): the modules-folder discovery path,
# the stable:<N> fail-fast and the hand-off to start.ps1. Real builds and downloads are out of scope.
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    # A solution folder for a Docker platform in HTTP mode, without a storefront (no frontend download), whose start.ps1
    # records its bound parameters into start.json next to it and exits with the code in start-exit-code.
    function script:New-BuildFolder {
        param([hashtable]$Values = @{}, [int]$StartExitCode = 0, [string[]]$ComposeFiles)
        $folderArguments = @{ Values = $Values }
        if ($ComposeFiles) {
            $folderArguments['ComposeFiles'] = $ComposeFiles
        }
        $folder = New-TestSolutionFolder @folderArguments
        Set-Content -LiteralPath (Join-Path $folder 'start-exit-code') -Value $StartExitCode
        Set-Content -LiteralPath (Join-Path $folder 'start.ps1') -Value @'
param([string]$solutionFolder, [switch]$installSampleData, [switch]$nonInteractive, [Parameter(ValueFromRemainingArguments)]$rest)
$PSBoundParameters | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'start.json')
exit [int](Get-Content -LiteralPath (Join-Path $PSScriptRoot 'start-exit-code'))
'@
        $folder
    }

    # Runs build.ps1 of $Folder in-process with the fake commands first on PATH. Returns the exit code and the output.
    function script:Invoke-BuildScript {
        param([Parameter(Mandatory)][string]$Folder, [hashtable]$Arguments = @{})
        $previousPath = $env:PATH
        $env:PATH = "$script:FakeBin$([System.IO.Path]::PathSeparator)$previousPath"
        try {
            $global:LASTEXITCODE = 0
            $output = & (Join-Path $Folder 'build.ps1') -solutionFolder $Folder -nonInteractive -installSampleData @Arguments *>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        }
        finally {
            $env:PATH = $previousPath
        }
    }

    # The value after $Name in a vc-build argument line.
    function script:Get-ArgumentValue {
        param([Parameter(Mandatory)][string]$Line, [Parameter(Mandatory)][string]$Name)
        $tokens = $Line -split ' '
        $index = [array]::IndexOf($tokens, $Name)
        if ($index -lt 0) { return $null }
        $tokens[$index + 1]
    }
}

Describe 'build.ps1' -Tag 'Unit' -Skip:$IsWindows {
    BeforeEach {
        $script:FakeBin = Join-Path $TestDrive "fake-bin-$([guid]::NewGuid().ToString('N'))"
        $script:VcBuildLog = New-FakeCommand $script:FakeBin 'vc-build'
        $script:DockerLog = New-FakeCommand $script:FakeBin 'docker'
        Mock Save-PlatformDockerfile { }
        # Nothing here may reach the network.
        Mock Invoke-WebRequest { throw 'build.ps1 tried to download from the network' }
        Mock Invoke-RestMethod { throw 'build.ps1 tried to call a web API' }
        Mock Get-StableJson { [pscustomobject]@{ '16' = [pscustomobject]@{}; '17' = [pscustomobject]@{} } }
    }

    Context 'module discovery path' {
        It 'makes vc-build install into the modules folder of MODULE_SOURCE_PATHS' {
            $modules = Join-Path $TestDrive "modules-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType Directory -Path $modules
            $folder = New-BuildFolder -Values @{ MODULE_SOURCE_PATHS = $modules }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $calls = @(Get-FakeCommandCalls $script:VcBuildLog)
            $calls | Should -HaveCount 1
            $calls[0] | Should -BeLike 'install *'
            Get-ArgumentValue $calls[0] '--discovery-path' | Should -Be $modules
            Get-ArgumentValue $calls[0] '--root' | Should -Be (Join-Path $folder 'backend/publish')
            $run.Output | Should -BeLike "*Installing the modules into $modules (MODULE_SOURCE_PATHS).*"
        }

        It 'installs into the publish folder without a modules folder, then builds the image and removes the publish folder' {
            $folder = New-BuildFolder
            $projectName = Get-SolutionProjectName -Document (Read-EnvFile (Join-Path $folder '.env')) -SolutionFolder $folder

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Get-ArgumentValue @(Get-FakeCommandCalls $script:VcBuildLog)[0] '--discovery-path' | Should -Be (Join-Path $folder 'backend/publish/modules')
            Should -Invoke Save-PlatformDockerfile -Times 1 -Exactly -ParameterFilter { $Destination -eq (Join-Path $folder 'backend') }
            @(Get-FakeCommandCalls $script:DockerLog) | Should -Be @("build --no-cache -t vc-platform:$projectName-latest $(Join-Path $folder 'backend')")
            Join-Path $folder 'backend/publish' | Should -Not -Exist
        }

        Context 'the package manifest (vc-package.json)' {
            BeforeAll {
                # vc-package.json as vc-build writes it into the folder it runs in.
                function script:Get-ManifestText {
                    param([string]$Platform, [string]$ModuleVersion = '3.1.0')
                    "{`"ManifestVersion`":`"2.0`",`"PlatformVersion`":`"$Platform`",`"Sources`":[{`"Name`":`"GithubReleases`",`"Modules`":[{`"Id`":`"Vendor.A`",`"Version`":`"$ModuleVersion`"}]}]}"
                }
                # A fake vc-build that writes $Text to ./vc-package.json.
                function script:New-ManifestVcBuild {
                    param([string]$Text)
                    New-FakeCommand $script:FakeBin 'vc-build' "printf '%s' '$Text' > vc-package.json"
                }
            }

            It 'installs on the first build, and on a later one updates the manifest to the channel without the confirmation prompt' {
                $script:VcBuildLog = New-ManifestVcBuild (Get-ManifestText '3.1039.2')
                $folder = New-BuildFolder

                $first = Invoke-BuildScript $folder
                $second = Invoke-BuildScript $folder

                $first.ExitCode | Should -Be 0 -Because $first.Output
                $second.ExitCode | Should -Be 0 -Because $second.Output
                $calls = @(Get-FakeCommandCalls $script:VcBuildLog)
                $calls | Should -HaveCount 3
                $calls[0] | Should -BeLike 'install *'
                $calls[1] | Should -BeLike 'update * --skip ShowDiff InstallPlatform InstallModules ValidateDependencies'
                $calls[2] | Should -BeLike 'install *'
                # Each argument on its own, not all of them joined into one: install and update, 8 and 13 for stable.
                @(Get-FakeCommandArgumentCounts $script:VcBuildLog) | Should -Be @(8, 13, 8)
            }

            # An edge or custom build can be ahead of the stable bundle, and its database is migrated forward already.
            It 'refuses a downgrade, keeps the previous manifest and builds no image' {
                $folder = New-BuildFolder
                $previous = Get-ManifestText '3.1076.0' '3.2.0'
                Set-Content -LiteralPath (Join-Path $folder 'vc-package.json') -Value $previous -NoNewline
                $script:VcBuildLog = New-ManifestVcBuild (Get-ManifestText '3.1039.2' '3.1.0')

                $run = Invoke-BuildScript $folder

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike '*the platform 3.1076.0 -> 3.1039.2*Vendor.A 3.2.0 -> 3.1.0*'
                # Only the manifest update ran: nothing was installed, not even into a modules folder of MODULE_SOURCE_PATHS.
                @(Get-FakeCommandCalls $script:VcBuildLog) | Should -HaveCount 1
                @(Get-FakeCommandCalls $script:DockerLog) | Should -HaveCount 0
                Get-Content -LiteralPath (Join-Path $folder 'vc-package.json') -Raw | Should -BeExactly $previous
                Join-Path $folder 'start.json' | Should -Not -Exist
            }

            # Before vc-build, which would stop at the file with a message of its own.
            It 'stops at a broken manifest of the last build, says what to do, and builds once that is done (<Text>)' -ForEach @(@{ Text = '' }, @{ Text = '{ "PlatformVersion": ' }) {
                $folder = New-BuildFolder
                $manifestPath = Join-Path $folder 'vc-package.json'
                Set-Content -LiteralPath $manifestPath -Value $Text -NoNewline
                $script:VcBuildLog = New-ManifestVcBuild (Get-ManifestText '3.1039.2' '3.1.0')

                $run = Invoke-BuildScript $folder

                $run.ExitCode | Should -Be 1
                $run.Output | Should -BeLike "*$manifestPath*delete it and run ./build.ps1*"
                @(Get-FakeCommandCalls $script:VcBuildLog) | Should -HaveCount 0
                [System.IO.File]::ReadAllText($manifestPath) | Should -BeExactly $Text

                Remove-Item -LiteralPath $manifestPath
                $run = Invoke-BuildScript $folder
                $run.ExitCode | Should -Be 0 -Because $run.Output
            }

            Context 'custom' {
                BeforeEach {
                    $script:CustomSource = Join-Path $TestDrive "my-packages-$([guid]::NewGuid().ToString('N')).json"
                    $script:CustomFolder = New-BuildFolder -Values @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = $script:CustomSource }
                    $script:CustomManifestPath = Join-Path $script:CustomFolder 'vc-package.json'
                }

                # vc-build rewrites the manifest it installs from: a copy, so the user's own file stays as written.
                It 'installs from a copy of CUSTOM_PACKAGES_JSON in vc-package.json' {
                    $custom = Get-ManifestText '3.1039.2'
                    Set-Content -LiteralPath $script:CustomSource -Value $custom -NoNewline

                    $run = Invoke-BuildScript $script:CustomFolder

                    $run.ExitCode | Should -Be 0 -Because $run.Output
                    @(Get-FakeCommandCalls $script:VcBuildLog)[0] | Should -BeLike "install --package-manifest-path $($script:CustomManifestPath) *"
                    Get-Content -LiteralPath $script:CustomManifestPath -Raw | Should -BeExactly $custom
                    Join-Path $script:CustomFolder 'backend/custom-packages.json' | Should -Not -Exist
                }

                # vc-package.json is the last build's on every channel: a custom manifest is compared with it too.
                It 'refuses a downgrade from the last build and keeps its manifest' {
                    $previous = Get-ManifestText '3.1076.0' '3.2.0'
                    Set-Content -LiteralPath $script:CustomManifestPath -Value $previous -NoNewline
                    Set-Content -LiteralPath $script:CustomSource -Value (Get-ManifestText '3.1039.2' '3.1.0') -NoNewline

                    $run = Invoke-BuildScript $script:CustomFolder

                    $run.ExitCode | Should -Be 1
                    $run.Output | Should -BeLike '*the platform 3.1076.0 -> 3.1039.2*Vendor.A 3.2.0 -> 3.1.0*'
                    @(Get-FakeCommandCalls $script:VcBuildLog) | Should -HaveCount 0
                    @(Get-FakeCommandCalls $script:DockerLog) | Should -HaveCount 0
                    Get-Content -LiteralPath $script:CustomManifestPath -Raw | Should -BeExactly $previous
                }

                It 'never prints the URL of the manifest, which may hold a token' {
                    $folder = New-BuildFolder -Values @{ RELEASE_CHANNEL = 'custom'; CUSTOM_PACKAGES_JSON = 'https://example.com/topsecret/my.json?sig=topsecret' }
                    Mock Invoke-WebRequest { throw "no answer from $Uri" }

                    $run = Invoke-BuildScript $folder

                    $run.ExitCode | Should -Be 1
                    $run.Output | Should -BeLike '*CUSTOM_PACKAGES_JSON*no answer from*'
                    $run.Output | Should -Not -BeLike '*topsecret*'
                }

                It 'keeps the last build''s manifest when CUSTOM_PACKAGES_JSON is not valid JSON' {
                    $previous = Get-ManifestText '3.1076.0'
                    Set-Content -LiteralPath $script:CustomManifestPath -Value $previous -NoNewline
                    Set-Content -LiteralPath $script:CustomSource -Value '{ not json' -NoNewline

                    $run = Invoke-BuildScript $script:CustomFolder

                    $run.ExitCode | Should -Be 1
                    @(Get-FakeCommandCalls $script:VcBuildLog) | Should -HaveCount 0
                    Get-Content -LiteralPath $script:CustomManifestPath -Raw | Should -BeExactly $previous
                }
            }

            # The manifest is what start compares the installed modules with: it must describe the image that exists.
            It 'puts the previous manifest back when the image build fails: <Label>' -ForEach @(
                @{ Label = 'an earlier manifest'; Previous = '{"PlatformVersion":"3.1000.0","Sources":[]}' }
                @{ Label = 'none before'; Previous = $null }
            ) {
                $folder = New-BuildFolder
                $manifestPath = Join-Path $folder 'vc-package.json'
                if ($Previous) {
                    Set-Content -LiteralPath $manifestPath -Value $Previous -NoNewline
                }
                $script:VcBuildLog = New-ManifestVcBuild (Get-ManifestText '3.1039.2')
                $script:DockerLog = New-FakeCommand $script:FakeBin 'docker' 'exit 1'

                $run = Invoke-BuildScript $folder

                $run.ExitCode | Should -Be 1
                if ($Previous) {
                    Get-Content -LiteralPath $manifestPath -Raw | Should -BeExactly $Previous
                }
                else {
                    $manifestPath | Should -Not -Exist
                }
            }
        }

        It 'exits 1 and builds no image when vc-build fails' {
            $script:VcBuildLog = New-FakeCommand $script:FakeBin 'vc-build' 'exit 4'
            $folder = New-BuildFolder

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*vc-build install failed with exit code 4*'
            Get-FakeCommandCalls $script:DockerLog | Should -HaveCount 0
            Join-Path $folder 'start.json' | Should -Not -Exist
        }

        It 'exits 1, builds no image and removes the publish folder when the Dockerfile download fails' {
            Mock Save-PlatformDockerfile { throw [System.InvalidOperationException]::new("Could not download vc-docker's Dockerfile from https://raw.githubusercontent.com/x: 404 (Not Found)") }
            $folder = New-BuildFolder

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*404*'
            Get-FakeCommandCalls $script:DockerLog | Should -HaveCount 0
            Join-Path $folder 'backend/publish' | Should -Not -Exist
            Join-Path $folder 'start.json' | Should -Not -Exist
        }
    }

    Context 'no Docker platform' {
        It 'builds no platform for SKIP_PLATFORM=true, even when .env still lists docker-compose/platform.yml' {
            $folder = New-BuildFolder -Values @{ SKIP_PLATFORM = 'true' }
            (Get-EnvValue -Document (Read-EnvFile (Join-Path $folder '.env')) -Key 'COMPOSE_FILE') | Should -Match 'docker-compose/platform\.yml'

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Get-FakeCommandCalls $script:VcBuildLog | Should -HaveCount 0
            @(Get-FakeCommandCalls $script:DockerLog | Where-Object { $_ -like '*vc-platform*' }) | Should -HaveCount 0
            Should -Invoke Save-PlatformDockerfile -Times 0
            (Get-EnvValue -Document (Read-EnvFile (Join-Path $folder '.env')) -Key 'COMPOSE_FILE') | Should -Not -Match 'docker-compose/platform'
        }
    }

    Context 'stable:N fail-fast' {
        It 'fails fast when stable.json does not list the bundle' {
            $folder = New-BuildFolder -Values @{ RELEASE_CHANNEL = 'stable:13' }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*Stable 13 is not listed in bundles/stable.json*'
            Get-FakeCommandCalls $script:VcBuildLog | Should -HaveCount 0
            Get-FakeCommandCalls $script:DockerLog | Should -HaveCount 0
            Join-Path $folder 'start.json' | Should -Not -Exist
        }

        It 'passes a listed bundle to vc-build' {
            $folder = New-BuildFolder -Values @{ RELEASE_CHANNEL = 'stable:16' }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @(Get-FakeCommandCalls $script:VcBuildLog)[0] | Should -BeLike 'install -v 16 *'
        }
    }

    # P13, P14, P16: a services stack builds nothing and goes to "Start now?"; a platform stack's first list comes from its services stack.
    Context 'stack roles' {
        BeforeAll {
            $script:ServicesFiles = @(
                'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
                'docker-compose/elasticsearch.yml', 'docker-compose/services-elasticsearch.yml', 'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
            )
            $script:RoleRoots = [System.Collections.Generic.List[string]]::new()

            # A started services stack "services" and a platform stack "platform" beside it, whose COMPOSE_FILE is empty (the
            # first run). The platform folder gets the payload, with its start.ps1 replaced by the recording stub.
            function script:New-PlatformBuildFolder {
                param([hashtable]$PlatformEnv = @{})
                $values = @{ COMPOSE_FILE = ''; RELEASE_CHANNEL = 'stable' } + $PlatformEnv
                $fixture = New-SharedStackFixture $script:ServicesFiles @('docker-compose/platform.yml') $values
                $script:RoleRoots.Add($fixture.Root)
                Copy-Payload -Root (Get-TestRepositoryRoot) -Destination $fixture.PlatformFolder
                Set-Content -LiteralPath (Join-Path $fixture.PlatformFolder 'start.ps1') -Value @'
param([string]$solutionFolder, [switch]$installSampleData, [switch]$nonInteractive, [Parameter(ValueFromRemainingArguments)]$rest)
$PSBoundParameters | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'start.json')
'@
                $fixture
            }
        }

        AfterAll {
            foreach ($root in $script:RoleRoots) {
                Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        BeforeEach {
            Mock Export-DevCertificate { throw 'a services stack exports no certificate' }
        }

        It 'builds a services stack nothing: no channel check, no vc-build, no image, no certificate, then it starts' {
            $folder = New-BuildFolder -ComposeFiles $script:ServicesFiles -Values @{ STACK_ROLE = 'services'; RELEASE_CHANNEL = 'not-a-channel' }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Get-FakeCommandCalls $script:VcBuildLog | Should -HaveCount 0
            Get-FakeCommandCalls $script:DockerLog | Should -HaveCount 0
            Should -Invoke Save-PlatformDockerfile -Times 0
            Should -Invoke Get-StableJson -Times 0
            Should -Invoke Export-DevCertificate -Times 0
            Join-Path $folder 'start.json' | Should -Exist
        }

        It 'fills the project name of a services stack and never writes its network names' {
            $folder = New-BuildFolder -ComposeFiles $script:ServicesFiles -Values @{ STACK_ROLE = 'services'; RELEASE_CHANNEL = '' }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $table = Get-EnvTable -Document (Read-EnvFile (Join-Path $folder '.env'))
            $table['COMPOSE_PROJECT_NAME'] | Should -Not -BeNullOrEmpty
            $table['SERVICES_NETWORK_NAME'] | Should -BeNullOrEmpty
        }

        It 'starts without asking with -start' {
            Mock Test-NonInteractive { $false }
            Mock Read-Host { throw 'asked' }
            $folder = New-BuildFolder -ComposeFiles $script:ServicesFiles -Values @{ STACK_ROLE = 'services'; RELEASE_CHANNEL = '' }

            $output = & (Join-Path $folder 'build.ps1') -solutionFolder $folder -start *>&1 | Out-String

            $LASTEXITCODE | Should -Be 0 -Because $output
            Join-Path $folder 'start.json' | Should -Exist
            Get-Content -LiteralPath (Join-Path $folder 'start.json') -Raw | Should -Not -Match 'nonInteractive'
        }

        # The answer to the installer's sample data question must not get lost when the user starts later.
        It 'names -installSampleData in the command to run later when the answer to "Start now?" is no' {
            Mock Test-NonInteractive { $false }
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Start now*' }
            $folder = New-BuildFolder -ComposeFiles $script:ServicesFiles -Values @{ STACK_ROLE = 'services'; RELEASE_CHANNEL = '' }

            $asked = & (Join-Path $folder 'build.ps1') -solutionFolder $folder -installSampleData *>&1 | Out-String
            $notAsked = & (Join-Path $folder 'build.ps1') -solutionFolder $folder *>&1 | Out-String

            $asked | Should -Match './start.ps1 -installSampleData'
            $notAsked | Should -Not -Match 'installSampleData'
        }

        It 'does not start a services stack when the answer to "Start now?" is no' {
            Mock Test-NonInteractive { $false }
            Mock Read-Host { 'n' } -ParameterFilter { $Prompt -like 'Start now*' }
            $folder = New-BuildFolder -ComposeFiles $script:ServicesFiles -Values @{ STACK_ROLE = 'services'; RELEASE_CHANNEL = '' }
            $previousPath = $env:PATH
            $env:PATH = "$script:FakeBin$([System.IO.Path]::PathSeparator)$previousPath"
            try {
                $null = & (Join-Path $folder 'build.ps1') -solutionFolder $folder *>&1
            }
            finally {
                $env:PATH = $previousPath
            }

            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Start now*' }
            Join-Path $folder 'start.json' | Should -Not -Exist
        }

        It 'fills a platform stack''s empty COMPOSE_FILE from its services stack before the build, and builds its image' {
            $fixture = New-PlatformBuildFolder
            Mock Get-BundleFrontendUrl { 'https://example.test/frontend.zip' }
            Mock Invoke-FileDownload { }
            Mock Expand-Archive { }
            # The services stack lists https.yml, so the platform stack's list does too: unlike a services stack, it exports.
            Mock Export-DevCertificate { $true }

            $run = Invoke-BuildScript $fixture.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $table = Get-EnvTable -Document (Read-EnvFile (Join-Path $fixture.PlatformFolder '.env'))
            $files = Get-ComposeFileList $table['COMPOSE_FILE']
            $files[0] | Should -BeExactly '../services/docker-compose.yml'
            $files | Should -Contain 'docker-compose/platform.yml'
            $files | Should -Contain 'docker-compose/shared-elasticsearch.yml'
            $table['COMPOSE_PROJECT_NAME'] | Should -BeExactly 'platform'
            @(Get-FakeCommandCalls $script:VcBuildLog) | Should -HaveCount 1
            @(Get-FakeCommandCalls $script:DockerLog | Where-Object { $_ -like 'build --no-cache -t vc-platform:platform-latest *' }) | Should -HaveCount 1
            Should -Invoke Export-DevCertificate -Times 1 -Exactly
        }

        It 'exits 1 naming SERVICES_FOLDER when a platform stack''s COMPOSE_FILE stays empty: <Label>' -ForEach @(
            @{ Label = 'no services folder set'; ServicesFolder = '' }
            @{ Label = 'the folder is not a services stack'; ServicesFolder = '../elsewhere' }
        ) {
            $fixture = New-PlatformBuildFolder -PlatformEnv @{ SERVICES_FOLDER = $ServicesFolder }
            $null = New-Item -ItemType Directory -Path (Join-Path $fixture.Root 'elsewhere')

            $run = Invoke-BuildScript $fixture.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*SERVICES_FOLDER*'
            Get-FakeCommandCalls $script:VcBuildLog | Should -HaveCount 0
            Get-FakeCommandCalls $script:DockerLog | Should -HaveCount 0
            Join-Path $fixture.PlatformFolder 'start.json' | Should -Not -Exist
        }

        It 'exits 1 with a message that names STACK_ROLE when its value is not a role' {
            $folder = New-BuildFolder -Values @{ STACK_ROLE = 'Services' }

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*STACK_ROLE*'
            Get-FakeCommandCalls $script:VcBuildLog | Should -HaveCount 0
        }
    }

    Context 'hand-off to start.ps1' {
        It 'forwards only the per-run switches and passes the exit code <ExitCode> through' -ForEach @(
            @{ ExitCode = 0 }
            @{ ExitCode = 7 }
        ) {
            $folder = New-BuildFolder -StartExitCode $ExitCode

            $run = Invoke-BuildScript $folder

            $run.ExitCode | Should -Be $ExitCode -Because $run.Output
            $bound = Get-Content -LiteralPath (Join-Path $folder 'start.json') -Raw | ConvertFrom-Json
            @($bound.PSObject.Properties.Name | Sort-Object) | Should -Be @('installSampleData', 'nonInteractive')
            $bound.installSampleData.IsPresent | Should -BeTrue
            $bound.nonInteractive.IsPresent | Should -BeTrue
        }
    }
}
