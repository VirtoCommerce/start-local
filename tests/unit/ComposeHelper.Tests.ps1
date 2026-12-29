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

Describe 'Get-ComposeServiceNames' -Tag 'Unit' {
    It 'gives the services one by one, without what Compose writes to stderr' {
        Mock Invoke-DockerCompose { 'vc-db'; [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('a warning'), 'NativeCommandError', 'NotSpecified', $null); 'vc-frontend'; $global:LASTEXITCODE = 0 }

        @(Get-ComposeServiceNames | Where-Object { $_ -cne 'vc-frontend' }) | Should -Be @('vc-db')
    }

    It 'throws with Compose''s message when Compose cannot read the project' {
        Mock Invoke-DockerCompose { 'no configuration file provided'; $global:LASTEXITCODE = 1 }

        { Get-ComposeServiceNames } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no configuration file provided*'
    }
}

Describe 'The container of a service' -Tag 'Unit' {
    BeforeAll {
        # What Invoke-NativeWithin returns: an answer, or the reason there is none.
        function script:New-NativeResult {
            param([int]$ExitCode = 0, [string[]]$Output = @(), [string[]]$ErrorOutput = @(), $Problem)
            [pscustomobject]@{ ExitCode = $(if (-not $Problem) { $ExitCode }); Output = $Output; ErrorOutput = $ErrorOutput; Problem = $Problem }
        }
    }

    Context 'Get-ServiceState' {
        It 'asks Compose for the container, in any state, and Docker for its restart count, status and last start' {
            Mock Invoke-NativeWithin { New-NativeResult -Output 'abc123' -ErrorOutput 'a warning' } -ParameterFilter { $Arguments[0] -ceq 'compose' }
            Mock Invoke-NativeWithin { New-NativeResult -Output '4 running 2026-12-28T12:00:00.5Z' } -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            $restarts = Get-ServiceState 'vc-platform-web'

            $restarts.Id | Should -BeExactly 'abc123'
            $restarts.RestartCount | Should -Be 4
            $restarts.Status | Should -BeExactly 'running'
            $restarts.StartedAt | Should -BeExactly '2026-12-28T12:00:00.5Z'
            $restarts.Problem | Should -BeNullOrEmpty

            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'compose ps --all --quiet vc-platform-web' }
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'inspect --format {{.RestartCount}} {{.State.Status}} {{.State.StartedAt}} abc123' }
        }

        It 'has no count, and the reason, when <Case>' -ForEach @(
            @{ Case = 'Docker does not answer in time'; Reply = { New-NativeResult -Problem 'did not answer within 20 s' }; Expected = "'docker compose ps' did not answer within 20 s" }
            @{ Case = 'Docker cannot be started'; Reply = { New-NativeResult -Problem 'could not be started: no such file' }; Expected = "'docker compose ps' could not be started: no such file" }
            @{ Case = 'Compose fails'; Reply = { New-NativeResult -ExitCode 1 -ErrorOutput 'permission denied' }; Expected = "'docker compose ps' failed: permission denied" }
            @{ Case = 'there is no container'; Reply = { New-NativeResult }; Expected = 'vc-platform-web has no container' }
        ) {
            Mock Invoke-NativeWithin $Reply

            $restarts = Get-ServiceState 'vc-platform-web'

            $restarts.RestartCount | Should -BeNullOrEmpty
            $restarts.Problem | Should -BeExactly $Expected
        }
    }

    Context 'Get-ServiceState, when docker inspect gives no count' {
        It 'has no count, not 0, and the reason, when <Case>' -ForEach @(
            @{ Case = 'inspect does not answer in time'; Reply = { New-NativeResult -Problem 'did not answer within 20 s' }; Expected = "'docker inspect' did not answer within 20 s" }
            @{ Case = 'inspect fails'; Reply = { New-NativeResult -ExitCode 1 -ErrorOutput 'no such object' }; Expected = "'docker inspect' failed: no such object" }
            @{ Case = 'inspect fails without a word'; Reply = { New-NativeResult -ExitCode 7 }; Expected = "'docker inspect' failed: exit code 7" }
            @{ Case = 'inspect prints no number'; Reply = { New-NativeResult -Output '<no value>' }; Expected = "'docker inspect' gave no restart count" }
        ) {
            Mock Invoke-NativeWithin { New-NativeResult -Output 'abc123' } -ParameterFilter { $Arguments[0] -ceq 'compose' }
            Mock Invoke-NativeWithin $Reply -ParameterFilter { $Arguments[0] -ceq 'inspect' }

            $restarts = Get-ServiceState 'vc-platform-web'

            $null -eq $restarts.RestartCount | Should -BeTrue
            $restarts.Problem | Should -BeExactly $Expected
            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { $Arguments[0] -ceq 'inspect' }
        }
    }

    Context 'Get-ContainerEndReason' {
        BeforeAll {
            $script:container = [pscustomobject]@{ Id = 'abc123'; StartedAt = '2026-12-28T12:00:00Z' }
        }

        It 'is <Expected> when <Case>' -ForEach @(
            @{ Case = 'it still runs'; Reply = { New-NativeResult -Output '0 running 2026-12-28T12:00:00Z' }; Expected = $null }
            @{ Case = 'it was started again'; Reply = { New-NativeResult -Output '1 running 2026-12-28T12:05:00Z' }; Expected = 'its container restarted' }
            @{ Case = 'Docker is restarting it'; Reply = { New-NativeResult -Output '1 restarting 2026-12-28T12:00:00Z' }; Expected = 'its container is restarting' }
            @{ Case = 'it ended'; Reply = { New-NativeResult -Output '0 exited 2026-12-28T12:00:00Z' }; Expected = 'its container is exited' }
            @{ Case = 'it was removed'; Reply = { New-NativeResult -ExitCode 1 -ErrorOutput 'Error response from daemon: No such object: abc123' }; Expected = 'its container was removed' }
            # Docker can stop answering while a container restarts: that says nothing yet.
            @{ Case = 'Docker does not say'; Reply = { New-NativeResult -Problem 'did not answer within 20 s' }; Expected = $null }
        ) {
            Mock Invoke-NativeWithin $Reply

            Get-ContainerEndReason $script:container | Should -BeExactly $Expected
        }
    }

    Context 'Get-DockerEngineWarning' {
        It '<Case>' -Skip:(-not $IsLinux) -ForEach @(
            @{ Case = 'warns about an engine before 28'; Output = '27.5.1|Ubuntu 24.04.1 LTS'; Warns = $true }
            @{ Case = 'accepts engine 28'; Output = '28.0.0|Ubuntu 24.04.1 LTS'; Warns = $false }
            @{ Case = 'accepts an old Docker Desktop, whose engine runs in a virtual machine'; Output = '27.5.1|Docker Desktop'; Warns = $false }
            @{ Case = 'says nothing about a version it cannot read'; Output = 'dev|Ubuntu 24.04.1 LTS'; Warns = $false }
        ) {
            Mock Invoke-NativeWithin { New-NativeResult -Output $Output }

            $warning = Get-DockerEngineWarning

            [bool]$warning | Should -Be $Warns
            if ($Warns) { $warning | Should -BeLike '*27.5.1*127.0.0.1*28*' }
        }

        It 'says nothing when Docker does not answer: the preflight reports that' {
            Mock Invoke-NativeWithin { New-NativeResult -Problem 'did not answer within 20 s' }

            Get-DockerEngineWarning | Should -BeNullOrEmpty
        }
    }

    Context 'Get-ServiceLogTail' {
        It 'says why when Docker fails without a word' {
            Mock Invoke-NativeWithin { New-NativeResult -ExitCode 1 }

            Get-ServiceLogTail 'vc-platform-web' | Should -BeExactly "'docker compose logs vc-platform-web' failed: exit code 1"
        }

        It 'gives the last lines of both streams' {
            Mock Invoke-NativeWithin { New-NativeResult -Output 'out line' -ErrorOutput 'err line' }

            Get-ServiceLogTail 'vc-platform-web' | Should -Be @('out line', 'err line')

            Should -Invoke Invoke-NativeWithin -Times 1 -Exactly -ParameterFilter { ($Arguments -join ' ') -ceq 'compose logs --tail 50 vc-platform-web' }
        }

        It 'says why there is no log: <Problem>' -ForEach @(@{ Problem = 'did not answer within 20 s' }, @{ Problem = 'could not be started: no such file' }) {
            Mock Invoke-NativeWithin { New-NativeResult -Problem $Problem }

            Get-ServiceLogTail 'vc-platform-web' | Should -BeExactly "'docker compose logs vc-platform-web' $Problem"
        }
    }
}
