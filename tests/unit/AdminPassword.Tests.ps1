BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"

    # What Get-ServiceRestartCount returns: a count, or the reason there is none.
    function script:New-RestartCount {
        param([AllowNull()][object]$RestartCount, $Problem)
        [pscustomobject]@{ RestartCount = $RestartCount; Problem = $Problem }
    }
}

Describe 'AdminPassword' -Tag 'Unit' {
    Context 'Get-AdminLoginCandidates' {
        It 'puts a set password before the seeded one' {
            $candidates = Get-AdminLoginCandidates -AdminPassword 's3cret'
            $candidates | Should -HaveCount 2
            $candidates[0] | Should -BeExactly 's3cret'
            $candidates[1] | Should -BeExactly 'store'
        }

        It 'returns only the seeded password for an empty one' {
            $candidates = Get-AdminLoginCandidates -AdminPassword ''
            $candidates | Should -HaveCount 1
            $candidates[0] | Should -BeExactly 'store'
        }

        It 'returns only the seeded password when no value is given' {
            $candidates = Get-AdminLoginCandidates
            $candidates | Should -HaveCount 1
            $candidates[0] | Should -BeExactly 'store'
        }

        It 'does not repeat the seeded password' {
            $candidates = Get-AdminLoginCandidates -AdminPassword 'store'
            $candidates | Should -HaveCount 1
            $candidates[0] | Should -BeExactly 'store'
        }
    }

    Context 'Get-AdminToken' {
        It 'falls back to store' {
            Mock Get-AuthToken { $null } -ParameterFilter { $Password -ceq 's3cret' }
            Mock Get-AuthToken { 'tok' } -ParameterFilter { $Password -ceq 'store' }

            Get-AdminToken -ApiUrl 'http://localhost:8090' -AdminPassword 's3cret' | Should -BeExactly 'tok'

            Should -Invoke Get-AuthToken -Times 1 -Exactly -ParameterFilter {
                $Password -ceq 's3cret' -and $Username -ceq 'admin' -and $AppAuthUrl -ceq 'http://localhost:8090/connect/token'
            }
        }

        It 'stops at the first candidate that works' {
            Mock Get-AuthToken { 'first' }

            Get-AdminToken -ApiUrl 'http://localhost:8090' -AdminPassword 's3cret' | Should -BeExactly 'first'

            Should -Invoke Get-AuthToken -Times 1 -Exactly
        }

        It 'returns null when no candidate works' {
            Mock Get-AuthToken { $null }

            Get-AdminToken -ApiUrl 'http://localhost:8090' -AdminPassword 's3cret' | Should -BeNullOrEmpty

            Should -Invoke Get-AuthToken -Times 2 -Exactly
        }

        It 'sends one sign-in request per candidate and never retries a refusal' {
            Mock Invoke-WebRequest { throw 'invalid_grant' } -ParameterFilter { $Body.password -ceq 's3cret' }
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{"access_token":"tok"}' } } -ParameterFilter { $Body.password -ceq 'store' }

            Get-AdminToken -ApiUrl 'http://localhost:8090' -AdminPassword 's3cret' | Should -BeExactly 'tok'

            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Body.password -ceq 's3cret' }
            Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $MaximumRetryCount -gt 0 }
        }
    }

    Context 'Get-AuthToken' {
        It 'returns null when the request fails' {
            Mock Invoke-WebRequest { throw 'connection refused' }

            Get-AuthToken -AppAuthUrl 'http://localhost:8090/connect/token' -Username 'admin' -Password 'x' | Should -BeNullOrEmpty
        }

        It 'returns null when the response has no access token' {
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{"error":"invalid_grant"}' } }

            Get-AuthToken -AppAuthUrl 'http://localhost:8090/connect/token' -Username 'admin' -Password 'x' | Should -BeNullOrEmpty
        }

        It 'returns the access token' {
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '{"access_token":"abc"}' } }

            Get-AuthToken -AppAuthUrl 'http://localhost:8090/connect/token' -Username 'admin' -Password 'x' | Should -BeExactly 'abc'
        }
    }

    Context 'Set-AdminPassword' {
        It 'posts the reset' {
            Mock Invoke-RestMethod { [pscustomobject]@{ succeeded = $true } }

            Set-AdminPassword -ApiUrl 'http://localhost:8090' -Token 'tok' -NewPassword 'n3w' | Should -BeTrue

            Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter {
                $Uri -ceq 'http://localhost:8090/api/platform/security/users/admin/resetpassword' -and
                $Method -eq 'Post' -and
                $Headers.Authorization -ceq 'Bearer tok' -and
                ($Body | ConvertFrom-Json).newPassword -ceq 'n3w' -and
                ($Body | ConvertFrom-Json).forcePasswordChangeOnNextSignIn -eq $false
            }
        }

        It 'returns false when the platform rejects the password' {
            Mock Invoke-RestMethod { [pscustomobject]@{ succeeded = $false; errors = @('too weak') } }
            Mock Write-Warning {}

            Set-AdminPassword -ApiUrl 'http://localhost:8090' -Token 'tok' -NewPassword 'n3w' | Should -BeFalse
        }

        It 'returns false when the request fails' {
            Mock Invoke-RestMethod { throw 'unauthorized' }
            Mock Write-Warning {}

            Set-AdminPassword -ApiUrl 'http://localhost:8090' -Token 'tok' -NewPassword 'n3w' | Should -BeFalse
        }
    }

    Context 'Watch-Url-Up' {
        BeforeEach {
            Mock Start-Sleep {}
            Mock Write-Host {}
        }

        It 'returns false on timeout and calls OnFailureLog' {
            Mock Invoke-WebRequest { throw 'connection refused' }
            $script:logCalls = 0

            $result = Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 0 -OnFailureLog { $script:logCalls++ }

            $result | Should -BeFalse
            $script:logCalls | Should -BeGreaterThan 0
            Should -Invoke Invoke-WebRequest -Times 4 -Exactly
        }

        It 'returns only a bool when OnFailureLog writes output' {
            Mock Invoke-WebRequest { throw 'connection refused' }

            $result = @(Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 30 -WaitSeconds 0 -OnFailureLog { 'log line' })

            $result | Should -HaveCount 1
            $result[0] | Should -BeFalse
        }

        It 'returns true once the platform answers 200' {
            $script:attempts = 0
            Mock Invoke-WebRequest {
                $script:attempts++
                if ($script:attempts -lt 2) { throw 'connection refused' }
                [pscustomobject]@{ StatusCode = 200 }
            }

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 0 | Should -BeTrue

            Should -Invoke Invoke-WebRequest -Times 2 -Exactly -ParameterFilter { $SkipCertificateCheck }
        }

        It 'does not hang on a server that accepts the request and never answers' {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            try {
                $watch = [System.Diagnostics.Stopwatch]::StartNew()

                Watch-Url-Up -ApiUrl "http://127.0.0.1:$($listener.LocalEndpoint.Port)" -TimeoutMinutes 1 -RetrySeconds 60 -WaitSeconds 0 -RequestTimeoutSeconds 1 | Should -BeFalse

                $watch.Elapsed.TotalSeconds | Should -BeLessThan 20
            }
            finally {
                $listener.Stop()
            }
        }

        It 'stops waiting after four checks that each found the container restarted, and shows its log' {
            Mock Invoke-WebRequest { throw 'connection refused' }
            $script:restarts = 0
            $script:logCalls = 0

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 0 -OnFailureLog { $script:logCalls++ } -GetRestartCount { New-RestartCount ($script:restarts++) } | Should -BeFalse

            Should -Invoke Invoke-WebRequest -Times 4 -Exactly
            # On the third failed check, as always, and on giving up.
            $script:logCalls | Should -Be 2
        }

        It 'shows the log once when it gives up on a check that shows the log anyway' {
            Mock Invoke-WebRequest { throw 'connection refused' }
            # The count when the wait starts, then one per failed check: the fourth new restart is on the sixth check.
            $script:counts = [System.Collections.Generic.Queue[int]]::new([int[]]@(0, 0, 0, 1, 2, 3, 4))
            $script:logCalls = 0

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 0 -OnFailureLog { $script:logCalls++ } -GetRestartCount { New-RestartCount $script:counts.Dequeue() } | Should -BeFalse

            Should -Invoke Invoke-WebRequest -Times 6 -Exactly
            # On the third and on the sixth check.
            $script:logCalls | Should -Be 2
        }

        It 'says once that it cannot see crashes, with the reason' {
            Mock Invoke-WebRequest { throw 'connection refused' }

            $script:printed = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:printed.Add("$Object") }

            $null = Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 0 -GetRestartCount { New-RestartCount $null "'docker compose ps' failed: permission denied" }

            @($script:printed | Where-Object { $_ -like '*permission denied*' }) | Should -HaveCount 1
            $script:printed -join "`n" | Should -BeLike '*cannot see whether*keeps crashing*permission denied*'
        }

        It 'ends at the time limit when requests hang, and gives the last one only the time that is left' {
            $script:clock = 0
            Mock Get-Date { [datetime]::UnixEpoch.AddSeconds($script:clock) }
            Mock Start-Sleep { $script:clock += $Seconds + $Milliseconds / 1000 }
            Mock Invoke-WebRequest { $script:clock += $ConnectionTimeoutSeconds; throw 'timed out' }

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 0 -RequestTimeoutSeconds 30 | Should -BeFalse

            # 0 to 30 s, a pause to 45 s, and the 15 s left.
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $ConnectionTimeoutSeconds -eq 15 -and $OperationTimeoutSeconds -eq 15 }
            $script:clock | Should -Be 60
            # Local time would move the end when summer time starts or ends.
            Should -Invoke Get-Date -ParameterFilter { $AsUTC }
        }

        It 'counts the first wait, and the first question to Docker, in the time limit' {
            $script:clock = 0
            Mock Get-Date { [datetime]::UnixEpoch.AddSeconds($script:clock) }
            Mock Start-Sleep { $script:clock += $Seconds + $Milliseconds / 1000 }
            Mock Invoke-WebRequest { throw 'connection refused' }
            $script:questions = 0

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 25 -GetRestartCount { if ($script:questions++ -eq 0) { $script:clock += 10 }; New-RestartCount 0 } | Should -BeFalse

            # At 35 s and at 50 s; the next one would be at 65 s.
            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        }

        It 'checks at least once, even when the first wait takes all the time' {
            $script:clock = 0
            Mock Get-Date { [datetime]::UnixEpoch.AddSeconds($script:clock) }
            Mock Start-Sleep { $script:clock += $Seconds + $Milliseconds / 1000 }
            Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200 } }

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 15 -WaitSeconds 90 | Should -BeTrue
        }

        It 'never asks a proxy' {
            Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200 } }

            Watch-Url-Up -ApiUrl 'http://127.0.0.1:8090' -WaitSeconds 0 | Should -BeTrue

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $NoProxy }
        }

        It 'names -DisplayUrl, not -ApiUrl, when <Case>' -ForEach @(
            @{ Case = 'the platform answers'; Reply = { [pscustomobject]@{ StatusCode = 200 } }; Crashes = $false }
            @{ Case = 'the platform never answers'; Reply = { throw 'Connection refused (127.0.0.1:8090)' }; Crashes = $false }
            @{ Case = 'the container keeps crashing'; Reply = { throw 'Connection refused (127.0.0.1:8090)' }; Crashes = $true }
        ) {
            Mock Invoke-WebRequest $Reply
            # The context's mock of Write-Host would hide the messages.
            $script:printed = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:printed.Add("$Object") }
            $script:restarts = 0

            $null = Watch-Url-Up -ApiUrl 'http://127.0.0.1:8090' -DisplayUrl 'http://localhost:8090' -TimeoutMinutes 2 -RetrySeconds 15 -WaitSeconds 0 -GetRestartCount { New-RestartCount $(if ($Crashes) { ($script:restarts++) } else { 0 }) }

            $script:printed -join "`n" | Should -BeLike '*http://localhost:8090*http://localhost:8090*'
            $script:printed -join "`n" | Should -Not -BeLike '*http://127.0.0.1*'
        }

        It 'keeps waiting for a container that restarted before, or a few times, and then answers' {
            $script:attempts = 0
            Mock Invoke-WebRequest {
                $script:attempts++
                if ($script:attempts -lt 8) { throw 'connection refused' }
                [pscustomobject]@{ StatusCode = 200 }
            }
            # The count when the wait starts, then one per failed check: nine earlier restarts, three more, then steady.
            $script:counts = [System.Collections.Generic.Queue[int]]::new([int[]]@(9, 10, 10, 11, 12, 12, 12, 12))

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 0 -GetRestartCount { New-RestartCount $script:counts.Dequeue() } | Should -BeTrue
        }

        It 'counts the restarts it can see when some counts are unknown: <Case>' -ForEach @(
            @{ Case = 'an unanswered check loses no restart'; Counts = @(0, 1, $null, 2, 3, 4) }
            @{ Case = 'the first known count is the baseline'; Counts = @($null, 9, 10, 11, 12, 13) }
        ) {
            Mock Invoke-WebRequest { throw 'connection refused' }
            $script:counts = [System.Collections.Generic.Queue[object]]::new([object[]]$Counts)

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 0 -GetRestartCount { New-RestartCount $script:counts.Dequeue() } | Should -BeFalse

            Should -Invoke Invoke-WebRequest -Times 5 -Exactly
        }

        It 'waits as before when Docker cannot tell the restart count' {
            Mock Invoke-WebRequest { throw 'connection refused' }

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 2 -RetrySeconds 15 -WaitSeconds 0 -GetRestartCount { New-RestartCount $null 'no answer' } | Should -BeFalse

            Should -Invoke Invoke-WebRequest -Times 8 -Exactly
        }

        It 'gives up after the timeout when the answer is never 200' {
            Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 204 } }

            Watch-Url-Up -ApiUrl 'http://localhost:8090' -TimeoutMinutes 1 -RetrySeconds 30 -WaitSeconds 0 | Should -BeFalse

            Should -Invoke Invoke-WebRequest -Times 2 -Exactly
        }
    }
}
