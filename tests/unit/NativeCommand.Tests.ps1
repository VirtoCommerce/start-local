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

    It 'keeps the time limit when the command ends but a process it started holds the output open' -Skip:$IsWindows {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()

        $result = Invoke-NativeWithin sh '-c', 'sleep 15 & echo hi' -TimeoutSeconds 1

        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        $result.Problem | Should -BeExactly 'did not answer within 1 s'
    }

    It 'gives the reason a command cannot be started' {
        $result = Invoke-NativeWithin 'no-such-command-start-local' '--version'

        $result.Problem | Should -BeLike 'could not be started: *no-such-command-start-local*'
        $result.ExitCode | Should -BeNullOrEmpty
    }

    # .NET looks in the current directory of the process before PATH, on every system.
    It 'does not run a file of that name from the folder the script was started in' -Skip:$IsWindows {
        $planted = Join-Path $TestDrive 'planted-command-start-local'
        Set-Content -LiteralPath $planted -Value "#!/bin/sh`necho planted"
        chmod +x $planted
        $previous = [System.Environment]::CurrentDirectory
        [System.Environment]::CurrentDirectory = (Get-Item -LiteralPath $TestDrive).FullName
        try {
            $result = Invoke-NativeWithin 'planted-command-start-local' '--version'
        }
        finally {
            [System.Environment]::CurrentDirectory = $previous
        }

        $result.Output | Should -BeNullOrEmpty
        $result.Problem | Should -BeLike 'could not be started: *'
    }
}
