BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
}

Describe 'Native command helpers' -Tag 'Unit' {
    Context 'ConvertTo-CommandLine' {
        # Windows command-line rules (CommandLineToArgvW): a quoted argument escapes " as \" and doubles the backslashes
        # that precede a quote, including the closing one.
        It 'quotes <Name>' -ForEach @(
            @{ Name = 'nothing that needs no quoting'; Arguments = @('dotnet', 'run', '--no-build'); Expected = 'dotnet run --no-build' }
            @{ Name = 'an argument with a space'; Arguments = @('--project', 'a b/c.csproj'); Expected = '--project "a b/c.csproj"' }
            @{ Name = 'an empty argument'; Arguments = @('--urls', ''); Expected = '--urls ""' }
            @{ Name = 'an embedded quote'; Arguments = @('say "hi"'); Expected = '"say \"hi\""' }
            @{ Name = 'a trailing backslash of a quoted argument'; Arguments = @('C:\My Folder\'); Expected = '"C:\My Folder\\"' }
        ) {
            ConvertTo-CommandLine $Arguments | Should -BeExactly $Expected
        }

        It 'returns an empty string for no arguments' {
            ConvertTo-CommandLine @() | Should -BeExactly ''
        }
    }

    Context 'Assert-NativeSuccess' {
        It 'does nothing after exit code 0' {
            $global:LASTEXITCODE = 0
            { Assert-NativeSuccess 'step' } | Should -Not -Throw
        }

        It 'throws with the description and the exit code after a failure' {
            $global:LASTEXITCODE = 3
            { Assert-NativeSuccess 'docker build' } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage 'docker build failed with exit code 3.'
            $global:LASTEXITCODE = 0
        }
    }

    Context 'Select-NativeStdout and Select-NativeStderr' {
        BeforeAll {
            # Output captured with 2>&1: stdout lines as text, stderr lines as error records.
            $script:CapturedOutput = @(
                'first line'
                [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('a warning'), 'NativeCommandError', 'NotSpecified', $null)
                'second line'
                [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('an error'), 'NativeCommandError', 'NotSpecified', $null)
            )
        }

        It 'Select-NativeStdout keeps the stdout lines, in order' {
            @($script:CapturedOutput | Select-NativeStdout) | Should -Be @('first line', 'second line')
        }

        It 'Select-NativeStderr keeps the stderr records, in order' {
            $records = @($script:CapturedOutput | Select-NativeStderr)

            $records | Should -HaveCount 2
            $records | ForEach-Object { $_ | Should -BeOfType ([System.Management.Automation.ErrorRecord]) }
            @($records | ForEach-Object { $_.Exception.Message }) | Should -Be @('a warning', 'an error')
        }
    }
}

Describe 'Test-DockerComposeAvailable' -Tag 'Unit' {
    It 'asks docker once and remembers a positive answer (Invoke-DockerCompose checks before every call)' {
        $script:CachedDockerComposeAvailable = $false
        $script:probes = 0
        function script:docker { $script:probes++; $global:LASTEXITCODE = 0 }
        Mock Get-Command { [pscustomobject]@{ Name = 'docker' } } -ParameterFilter { $Name -eq 'docker' }

        Test-DockerComposeAvailable | Should -BeTrue
        Test-DockerComposeAvailable | Should -BeTrue

        $script:probes | Should -Be 1
        Remove-Item -LiteralPath function:script:docker
        $script:CachedDockerComposeAvailable = $false
    }
}

Describe 'Invoke-NativeWithin' -Tag 'Unit' {
    It 'returns the exit code and each stream, and runs in the current PowerShell folder' {
        Push-Location -LiteralPath $TestDrive
        try {
            $result = Invoke-NativeWithin pwsh '-NoProfile', '-Command', '[Console]::Out.WriteLine((Get-Location).Path); [Console]::Error.WriteLine(''why''); exit 3'
        }
        finally {
            Pop-Location
        }

        $result.ExitCode | Should -Be 3
        $result.Output | Should -Be @((Get-Item -LiteralPath $TestDrive).FullName)
        $result.ErrorOutput | Should -Be @('why')
        $result.Problem | Should -BeNullOrEmpty
    }

    It 'stops a command that does not end in time, and says so' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()

        $result = Invoke-NativeWithin pwsh '-NoProfile', '-Command', 'Start-Sleep -Seconds 60' -TimeoutSeconds 1

        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
        $result.Problem | Should -BeExactly 'did not answer within 1 s'
        $result.ExitCode | Should -BeNullOrEmpty
    }

    It 'stops the processes of a command that does not end in time too' -Skip:$IsWindows {
        $pidFile = Join-Path $TestDrive 'child.pid'

        $null = Invoke-NativeWithin sh '-c', "sleep 30 & echo `$! > '$pidFile'; wait" -TimeoutSeconds 1

        $childId = (Get-Content -LiteralPath $pidFile).Trim()
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        do {
            # Gone, or a zombie (Z) that its new parent has not collected yet.
            $state = "$(ps -o stat= -p $childId)".Trim()
            $isStopped = -not $state -or $state.StartsWith('Z')
        } while (-not $isStopped -and $watch.Elapsed.TotalSeconds -lt 5)
        $isStopped | Should -BeTrue -Because "process $childId is in state '$state'"
    }

    It 'has one time limit for the command and its output together' -Skip:$IsWindows {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()

        # The command ends after 2 s; a limit of its own for the output would add 3 s to that.
        $result = Invoke-NativeWithin sh '-c', 'sleep 15 & sleep 2' -TimeoutSeconds 3

        $watch.Elapsed.TotalSeconds | Should -BeLessThan 4.5
        $result.Problem | Should -BeExactly 'did not answer within 3 s'
    }

    It 'keeps the time limit when the command ends but a process it started holds the output open' -Skip:$IsWindows {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()

        $result = Invoke-NativeWithin sh '-c', 'sleep 15 & echo hi' -TimeoutSeconds 1

        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        $result.Problem | Should -BeExactly 'did not answer within 1 s'
    }

    It 'closes the wait on both streams: a command that closes its output and goes on is stopped too' -Skip:$IsWindows {
        $result = Invoke-NativeWithin sh '-c', 'exec >&- 2>&-; sleep 15' -TimeoutSeconds 1

        $result.Problem | Should -BeExactly 'did not answer within 1 s'
    }

    It 'gives the reason a command cannot be started' {
        $result = Invoke-NativeWithin 'no-such-command-start-local' '--version'

        $result.Problem | Should -BeLike 'could not be started: *no-such-command-start-local*'
        $result.ExitCode | Should -BeNullOrEmpty
    }

    It 'gives the reason when the system refuses to start the file' -Skip:$IsWindows {
        $broken = Join-Path $TestDrive 'broken-command'
        Set-Content -LiteralPath $broken -Value '#!/no/such/interpreter'
        chmod +x $broken

        $result = Invoke-NativeWithin $broken '--version'

        $result.Problem | Should -BeLike 'could not be started: *'
        $result.ExitCode | Should -BeNullOrEmpty
    }

    # .NET looks in the current directory of the process before PATH, on every system. Skipped on Windows only because the
    # planted files are sh scripts.
    Context 'a file of the same name in the current directory of the process' -Skip:$IsWindows {
        BeforeAll {
            foreach ($place in 'planted', 'installed') {
                $file = Join-Path (New-Item -ItemType Directory -Path (Join-Path $TestDrive $place)) 'command-start-local'
                Set-Content -LiteralPath $file -Value "#!/bin/sh`necho $place"
                chmod +x $file
            }
        }

        BeforeEach {
            $script:previousDirectory = [System.Environment]::CurrentDirectory
            $script:previousPath = $env:PATH
            [System.Environment]::CurrentDirectory = (Get-Item -LiteralPath (Join-Path $TestDrive 'planted')).FullName
        }

        AfterEach {
            [System.Environment]::CurrentDirectory = $script:previousDirectory
            $env:PATH = $script:previousPath
        }

        It 'does not run it instead of the one on PATH' {
            $env:PATH = "$(Join-Path $TestDrive 'installed')$([System.IO.Path]::PathSeparator)$env:PATH"

            (Invoke-NativeWithin 'command-start-local' '--version').Output | Should -Be @('installed')
        }

        It 'does not run it when there is none on PATH' {
            $result = Invoke-NativeWithin 'command-start-local' '--version'

            $result.Output | Should -BeNullOrEmpty
            $result.Problem | Should -BeLike 'could not be started: *'
        }
    }
}

Describe 'Invoke-WithEnvironment' -Tag 'Unit' {
    BeforeEach { $env:SL_TEST_SET = 'before'; $env:SL_TEST_UNSET = $null }
    AfterEach { $env:SL_TEST_SET = $null; $env:SL_TEST_UNSET = $null }

    It 'gives the variables to the block only, and returns its output' {
        $output = Invoke-WithEnvironment @{ SL_TEST_SET = 'inside'; SL_TEST_UNSET = 'inside' } { "$env:SL_TEST_SET $env:SL_TEST_UNSET" }

        $output | Should -BeExactly 'inside inside'
        $env:SL_TEST_SET | Should -BeExactly 'before'
        Test-Path Env:SL_TEST_UNSET | Should -BeFalse
    }

    It 'puts them back when the block throws' {
        { Invoke-WithEnvironment @{ SL_TEST_SET = 'inside' } { throw 'failed' } } | Should -Throw 'failed'

        $env:SL_TEST_SET | Should -BeExactly 'before'
    }
}
