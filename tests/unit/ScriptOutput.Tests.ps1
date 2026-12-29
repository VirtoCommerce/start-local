# The Yarn 4-style output of start.ps1 (script-output.ps1): durations, groups, progress, the closing line, and native
# commands run quietly. The plain cases read the host output (6>&1); the terminal cases mock Test-InteractiveOutput.
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"

    function script:Get-Printed {
        param([Parameter(Mandatory)][scriptblock]$Action)
        (& $Action 6>&1 | ForEach-Object { "$_" }) -join "`n"
    }
}

Describe 'ScriptOutput' -Tag 'Unit' {
    BeforeEach {
        Remove-Variable -Name StartLocalOutput -Scope Global -ErrorAction Ignore
        Mock Test-InteractiveOutput { $false }
    }

    AfterAll {
        Remove-Variable -Name StartLocalOutput -Scope Global -ErrorAction Ignore
    }

    Context 'Format-OutputDuration' {
        # Yarn's formatUtils DURATION: under a minute "<s>s <ms>ms", past it "<m>m <s>s" with the seconds rounded up.
        It 'formats <Milliseconds> ms as <Text>' -ForEach @(
            @{ Milliseconds = 0; Text = '0s' }
            @{ Milliseconds = 949; Text = '0s 949ms' }
            @{ Milliseconds = 1000; Text = '1s' }
            @{ Milliseconds = 10615; Text = '10s 615ms' }
            @{ Milliseconds = 60000; Text = '60s' }
            @{ Milliseconds = 61500; Text = '1m 2s' }
            @{ Milliseconds = 120000; Text = '2m' }
            # Yarn prints "1m 60s" here.
            @{ Milliseconds = 119500; Text = '2m' }
        ) {
            Format-OutputDuration ([timespan]::FromMilliseconds($Milliseconds)) | Should -BeExactly $Text
        }
    }

    Context 'lines and groups' {
        It 'prefixes a step with ➤, and the lines of a group with │' {
            $printed = Get-Printed {
                Start-OutputReport
                Write-OutputStep 'before'
                Open-OutputGroup 'Resolution step'
                Write-OutputStep 'inside'
                Close-OutputGroup
            }

            $printed | Should -BeExactly (@('➤ before', '➤ ┌ Resolution step', '➤ │ inside', '➤ └ Completed') -join "`n")
        }

        It 'gives each line of a multi-line step its own prefix' {
            $printed = Get-Printed { Open-OutputGroup 'G'; Write-OutputStep "one`ntwo" }

            $printed | Should -BeExactly (@('➤ ┌ G', '➤ │ one', '➤ │ two') -join "`n")
        }

        It 'closes a group with its time when it took over 200 ms, and as failed with -Failed' {
            $script:clock = [datetime]'2026-12-11T10:00:00'
            Mock Get-Date { $script:clock }
            $printed = Get-Printed {
                Open-OutputGroup 'Fetch step'
                $script:clock = $script:clock.AddMilliseconds(1399)
                Close-OutputGroup
                Open-OutputGroup 'Link step'
                $script:clock = $script:clock.AddMilliseconds(150)
                Close-OutputGroup
                Open-OutputGroup 'Broken step'
                $script:clock = $script:clock.AddSeconds(3)
                Close-OutputGroup -Failed
            }

            $printed | Should -Match '➤ └ Completed in 1s 399ms'
            $printed | Should -Match '➤ └ Completed\n'
            $printed | Should -Match '➤ └ Failed in 3s$'
        }

        It 'indents the steps of a script run with & inside a group' {
            $child = Join-Path $TestDrive 'child.ps1'
            Set-Content -LiteralPath $child -Value "Write-OutputStep 'from the child'"

            $printed = Get-Printed { Start-OutputReport; Open-OutputGroup 'G'; & $child }

            $printed | Should -Match '➤ │ from the child'
        }

        It 'colours only the prefix and the styled text in a terminal: blue ➤, plain step, yellow warning, red error' {
            Mock Test-InteractiveOutput { $true }
            Mock Write-Host { }

            Write-OutputStep 'plain'
            Write-OutputStep 'careful' -Style Warning
            Write-OutputStep 'broken' -Style Error

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -ceq '➤ ' -and $ForegroundColor -eq 'Blue' }
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -ceq 'plain' -and -not $PesterBoundParameters.ContainsKey('ForegroundColor') }
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -ceq 'careful' -and $ForegroundColor -eq 'Yellow' }
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -ceq 'broken' -and $ForegroundColor -eq 'Red' }
        }
    }

    Context 'Stop-OutputReport' {
        It 'ends with "· <Text> in <time>" in <Color>' -ForEach @(
            @{ Result = 'Done'; Text = 'Done'; Color = 'Green' }
            @{ Result = 'Warnings'; Text = 'Done with warnings'; Color = 'Yellow' }
            @{ Result = 'Failed'; Text = 'Failed with errors'; Color = 'Red' }
        ) {
            Mock Test-InteractiveOutput { $true }
            Mock Write-Host { }
            Start-OutputReport

            Stop-OutputReport $Result

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -clike "· $Text in *" -and $ForegroundColor -eq $Color }
        }

        It 'closes the groups left open, as failed on a failed run, and forgets the run' {
            $printed = Get-Printed { Start-OutputReport; Open-OutputGroup 'Outer'; Open-OutputGroup 'Inner'; Stop-OutputReport Failed }

            $printed | Should -Match '➤ │ └ Failed\n➤ └ Failed\n➤ · Failed with errors in'
            $global:StartLocalOutput | Should -BeNullOrEmpty
        }
    }

    Context 'progress' {
        It 'prints each update as a plain line when the output is not a terminal, and a transient one not at all' {
            $printed = Get-Printed {
                Open-OutputGroup 'Waiting'
                Write-OutputProgress 'Attempt 1 of 3: no answer'
                Write-OutputProgress 'Container x  Started' -Transient
            }

            $printed | Should -BeExactly (@('➤ ┌ Waiting', '➤ │ Attempt 1 of 3: no answer') -join "`n")
        }

        It 'redraws one line with a spinner in a terminal, and clears it before the next line' {
            Mock Test-InteractiveOutput { $true }
            $printed = Get-Printed {
                Write-OutputProgress 'Attempt 1 of 3'
                Write-OutputProgress 'Attempt 2 of 3'
                Write-OutputStep 'is up'
            }

            $printed | Should -Match ([regex]::Escape("`r`e[2K"))
            $printed | Should -Match '[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] Attempt 2 of 3'
            # The step starts on a cleared line.
            $printed | Should -Match ([regex]::Escape("Attempt 2 of 3`n`r`e[2K`n➤ `nis up"))
        }

        It 'waits with Start-Sleep -Seconds when the output is not a terminal' {
            Mock Start-Sleep { }

            Wait-OutputProgress -Seconds 15 -Text 'Waiting'

            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 15 }
        }

        It 'spins the progress line in 80 ms frames in a terminal' {
            Mock Test-InteractiveOutput { $true }
            Mock Start-Sleep { }
            Mock Write-Host { }

            Wait-OutputProgress -Seconds 2 -Text 'Waiting'

            Should -Invoke Start-Sleep -Times 25 -Exactly -ParameterFilter { $Milliseconds -eq 80 }
        }
    }

    Context 'Invoke-NativeQuietly' {
        It 'returns stdout and stderr, keeps the exit code and prints nothing when the output is not a terminal' {
            $printed = Get-Printed {
                $script:lines = Invoke-NativeQuietly { & pwsh -NoProfile -Command '[Console]::Out.WriteLine(''out''); [Console]::Error.WriteLine(''err''); exit 3' }
                $script:exitCode = $LASTEXITCODE
            }

            $script:exitCode | Should -Be 3
            # Two streams: which line arrives first is not fixed.
            @($script:lines | Sort-Object { "$_" }) | Should -Be @('err', 'out')
            $printed | Should -BeNullOrEmpty
        }
    }

    Context 'Write-NativeOutput' {
        It 'prints each held-back line in the current group, and nothing for none' {
            $printed = Get-Printed { Open-OutputGroup 'G'; Write-NativeOutput @('Error response from daemon', ''); Write-NativeOutput @() }

            $printed | Should -BeExactly (@('➤ ┌ G', '➤ │ Error response from daemon') -join "`n")
        }
    }

    Context 'Assert-NativeSuccess' {
        It 'adds the command output to the message when it is given' {
            $global:LASTEXITCODE = 2

            { Assert-NativeSuccess 'docker cp' @('Error response from daemon:', 'no such container') } | Should -Throw 'docker cp failed with exit code 2: Error response from daemon: no such container'
        }

        It 'keeps the message without output' {
            $global:LASTEXITCODE = 2

            { Assert-NativeSuccess 'docker cp' } | Should -Throw 'docker cp failed with exit code 2.'
        }
    }
}
