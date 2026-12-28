BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
}

Describe 'Compose helper' -Tag 'Unit' {
    Context 'Get-ComposeVersion' {
        AfterEach {
            # Get-ComposeVersion remembers a plugin that answered, and its version; no later test may inherit that.
            $script:CachedDockerComposeAvailable = $false
            $script:CachedComposeVersion = $null
        }

        It 'returns the version alone when the Docker CLI also writes a warning to stderr' {
            function docker {
                Write-Error -Message 'WARNING: Error loading config file: /home/u/.docker/config.json: permission denied' -ErrorAction Continue
                '2.40.3'
                $global:LASTEXITCODE = 0
            }

            Get-ComposeVersion | Should -BeExactly '2.40.3'
        }

        It 'throws with Docker''s message when the plugin fails' {
            function docker { Write-Error -Message "docker: 'compose' is not a docker command." -ErrorAction Continue; $global:LASTEXITCODE = 1 }

            { Get-ComposeVersion } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "*'compose' is not a docker command*"
        }

        It 'asks docker once and remembers the version it answered' {
            $script:probes = 0
            function docker { $script:probes++; '2.40.3'; $global:LASTEXITCODE = 0 }

            Get-ComposeVersion | Should -BeExactly '2.40.3'
            Get-ComposeVersion | Should -BeExactly '2.40.3'

            $script:probes | Should -Be 1
        }

        It 'remembers no failure: the next call asks again' {
            $script:probes = 0
            function docker { $script:probes++; Write-Error -Message 'Cannot connect to the Docker daemon' -ErrorAction Continue; $global:LASTEXITCODE = 1 }

            { Get-ComposeVersion } | Should -Throw -ExceptionType ([System.InvalidOperationException])
            function docker { $script:probes++; '2.40.3'; $global:LASTEXITCODE = 0 }
            Get-ComposeVersion | Should -BeExactly '2.40.3'

            $script:probes | Should -Be 2
        }
    }

    Context 'Get-ComposeVersionOrEmpty' {
        AfterEach {
            $script:CachedDockerComposeAvailable = $false
            $script:CachedComposeVersion = $null
        }

        It 'returns the version when Compose answers' {
            function docker { '2.40.3'; $global:LASTEXITCODE = 0 }

            Get-ComposeVersionOrEmpty | Should -BeExactly '2.40.3'
        }

        It 'returns an empty string, and does not throw, when docker compose version fails' {
            function docker { Write-Error -Message "docker: 'compose' is not a docker command." -ErrorAction Continue; $global:LASTEXITCODE = 1 }

            Get-ComposeVersionOrEmpty | Should -BeExactly ''
        }

        It 'returns an empty string, and does not throw, when there is no docker command' {
            $originalPath = $env:PATH
            try {
                $env:PATH = $TestDrive
                Get-Command docker -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the test needs a session without docker'

                Get-ComposeVersionOrEmpty | Should -BeExactly ''
            }
            finally {
                $env:PATH = $originalPath
            }
        }

        It 'returns an empty string, and does not throw, when docker exists but cannot run' -Skip:$IsWindows {
            $originalPath = $env:PATH
            $brokenDocker = Join-Path $TestDrive 'docker'
            try {
                # An executable file the OS cannot start: PowerShell throws ApplicationFailedException.
                Set-Content -LiteralPath $brokenDocker -Value 'not an executable' -NoNewline
                & chmod +x $brokenDocker
                $env:PATH = $TestDrive
                Get-Command docker -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty -Because 'the test needs a docker file on PATH'

                Get-ComposeVersionOrEmpty | Should -BeExactly ''
            }
            finally {
                $env:PATH = $originalPath
            }
        }

        It 'lets an unexpected exception propagate' {
            function docker { throw [System.ArgumentException]::new('unexpected') }

            { Get-ComposeVersionOrEmpty } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'Get-ComposeVersionResult' {
        AfterEach {
            $script:CachedDockerComposeAvailable = $false
            $script:CachedComposeVersion = $null
        }

        It 'gives the version and no error when Compose answers' {
            function docker { '2.40.3'; $global:LASTEXITCODE = 0 }

            $result = Get-ComposeVersionResult

            $result.Version | Should -BeExactly '2.40.3'
            $result.Error | Should -BeNullOrEmpty
        }

        It 'gives an empty version and Compose''s reason when Compose does not answer' {
            function docker { Write-Error -Message 'no plugin' -ErrorAction Continue; $global:LASTEXITCODE = 1 }

            $result = Get-ComposeVersionResult

            $result.Version | Should -BeExactly ''
            $result.Error | Should -BeLike "'docker compose version --short' failed: *no plugin*"
        }

        It 'lets an unexpected exception propagate' {
            function docker { throw [System.ArgumentException]::new('unexpected') }

            { Get-ComposeVersionResult } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'Get-ComposeTooOldMessage' {
        It 'names the version and the minimum, as the preflight says it' {
            Get-ComposeTooOldMessage -Version '2.23.0' |
                Should -BeExactly 'Docker Compose 2.23.0 is too old: 2.24.6 or later is required. Update Docker Desktop, or install the Compose plugin v2.24.6+ (https://docs.docker.com/compose/install/).'
        }

        It 'names the role and why an older Compose harms it, with -Role' {
            Get-ComposeTooOldMessage -Version '2.23.0' -Role 'services' |
                Should -BeExactly "Docker Compose 2.23.0 is too old for a services stack: 2.24.6 or later is required. An older Compose reads a platform stack's folder as the services stack's project, so a command here could act on the wrong stack. Update Docker Desktop, or install the Compose plugin v2.24.6+ (https://docs.docker.com/compose/install/)."
        }
    }

    Context 'Test-ComposeVersion' {
        It 'accepts <Version> against the default minimum: <Expected>' -TestCases @(
            @{ Version = '2.24.6'; Expected = $true }
            @{ Version = '2.24.5'; Expected = $false }
            @{ Version = '2.18.0'; Expected = $false }
            @{ Version = 'v2.40.3'; Expected = $true }
            @{ Version = '5.6.0'; Expected = $true }
            @{ Version = '2.24.6-desktop.1'; Expected = $true }
        ) {
            Test-ComposeVersion -Version $Version | Should -Be $Expected
        }

        It 'takes the minimum from -Minimum' {
            Test-ComposeVersion '2.20.0' '2.21.0' | Should -BeFalse
            Test-ComposeVersion '2.21.0' '2.21.0' | Should -BeTrue
        }

        It 'compares numbers, not text (2.100.0 is newer than 2.24.6)' {
            Test-ComposeVersion '2.100.0' | Should -BeTrue
        }

        It 'treats text that is not a version as too old' {
            Test-ComposeVersion 'not-a-version' | Should -BeFalse
            Test-ComposeVersion '' | Should -BeFalse
        }
    }
}

Describe 'The container of a service' -Tag 'Unit' {
    Context 'Get-ServiceRestartCount' {
        It 'asks Compose for the container, in any state, and Docker for its restart count' {
            Mock Invoke-NativeWithin { [pscustomobject]@{ ExitCode = 0; Output = @('abc123'); ErrorOutput = @('a warning') } } -ParameterFilter { $Arguments[0] -ceq 'compose' }
            Mock Invoke-NativeWithin { [pscustomobject]@{ ExitCode = 0; Output = @('4'); ErrorOutput = @() } } -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            Get-ServiceRestartCount 'vc-platform-web' | Should -Be 4

            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'compose ps --all --quiet vc-platform-web' }
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'inspect --format {{.RestartCount}} abc123' }
        }

        It 'is nothing when <Case>' -ForEach @(
            @{ Case = 'Docker does not answer in time'; Reply = { $null } }
            @{ Case = 'Compose fails'; Reply = { [pscustomobject]@{ ExitCode = 1; Output = @(); ErrorOutput = @('no') } } }
            @{ Case = 'there is no container'; Reply = { [pscustomobject]@{ ExitCode = 0; Output = @(); ErrorOutput = @() } } }
        ) {
            Mock Invoke-NativeWithin $Reply

            Get-ServiceRestartCount 'vc-platform-web' | Should -BeNullOrEmpty
        }
    }

    Context 'Get-ServiceRestartCount, when docker inspect gives no count' {
        It 'is nothing, not 0, when <Case>' -ForEach @(
            @{ Case = 'inspect does not answer in time'; Reply = { $null } }
            @{ Case = 'inspect fails'; Reply = { [pscustomobject]@{ ExitCode = 1; Output = @(); ErrorOutput = @('no') } } }
            @{ Case = 'inspect prints no number'; Reply = { [pscustomobject]@{ ExitCode = 0; Output = @('<no value>'); ErrorOutput = @() } } }
        ) {
            Mock Invoke-NativeWithin { [pscustomobject]@{ ExitCode = 0; Output = @('abc123'); ErrorOutput = @() } } -ParameterFilter { $Arguments[0] -ceq 'compose' }
            Mock Invoke-NativeWithin $Reply -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            Get-ServiceRestartCount 'vc-platform-web' | Should -BeNullOrEmpty

            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { $Arguments[0] -ceq 'inspect' }
        }
    }

    Context 'Get-ServiceLogTail' {
        It 'gives the last lines of both streams' {
            Mock Invoke-NativeWithin { [pscustomobject]@{ ExitCode = 0; Output = @('out line'); ErrorOutput = @('err line') } }

            Get-ServiceLogTail 'vc-platform-web' | Should -Be @('out line', 'err line')

            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'compose logs --tail 50 vc-platform-web' }
        }

        It 'says so when Docker does not answer in time' {
            Mock Invoke-NativeWithin { }

            Get-ServiceLogTail 'vc-platform-web' | Should -BeLike '*docker compose logs*did not answer*'
        }
    }
}
