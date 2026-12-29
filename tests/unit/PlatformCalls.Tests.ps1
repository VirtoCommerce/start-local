# The calls to the platform, against a real HTTP server on 127.0.0.1: a slow answer is waited for, and only a platform that
# ended, is stuck, or never answers ends the wait. The monitors here use seconds where start.ps1 uses minutes.
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    function script:New-TestMonitor {
        # -EndReason: what the check of the container or process says; it is $null for a platform that runs.
        param([string]$Url, [int]$StuckSeconds = 30, [int]$GiveUpSeconds = 60, [string]$EndReason, [scriptblock]$ShowLog)
        $script:TestEndReason = $EndReason
        New-PlatformMonitor -ApiUrl $Url -GetEndReason { $script:TestEndReason } -ShowLog $ShowLog -CheckSeconds 1 -StuckSeconds $StuckSeconds -GiveUpSeconds $GiveUpSeconds
    }
}

Describe 'Calls to the platform' -Tag 'Unit' {
    AfterEach {
        if ($script:platform) {
            Stop-FakePlatform $script:platform
            $script:platform = $null
        }
    }

    Context 'Invoke-PlatformRequest' {
        It 'sends the method, the headers and a form body, and returns the status and the text' {
            $script:platform = Start-FakePlatform @{ '/connect/token' = @{ Body = '{"access_token":"tok"}' } }

            $response = Invoke-PlatformRequest -Uri "$($script:platform.Url)/connect/token" -Method Post -Headers @{ 'X-Test' = 'yes' } `
                -ContentType 'application/x-www-form-urlencoded' -Body @{ password = 'a+b &=c' }

            $response.StatusCode | Should -Be 200
            $response.Content | Should -BeExactly '{"access_token":"tok"}'
            $request = $script:platform.Requests[0]
            $request.Method | Should -Be 'POST'
            $request.Header | Should -Be 'yes'
            $request.ContentType | Should -BeLike 'application/x-www-form-urlencoded*'
            $request.Body | Should -BeExactly 'password=a%2Bb+%26%3Dc'
        }

        It 'returns an error status and its text instead of throwing' {
            $script:platform = Start-FakePlatform @{ '/x' = @{ Status = 400; Body = 'why' } }

            $response = Invoke-PlatformRequest -Uri "$($script:platform.Url)/x"

            $response.StatusCode | Should -Be 400
            $response.Content | Should -BeExactly 'why'
        }

        It 'waits for a slow answer while /health answers, an unhealthy 503 included, and sends the request once' {
            $script:platform = Start-FakePlatform @{ '/slow' = @{ DelaySeconds = 5; Body = 'done' }; '/health' = @{ Status = 503 } }

            $response = Invoke-PlatformRequest -Uri "$($script:platform.Url)/slow" -Method Post -Monitor (New-TestMonitor $script:platform.Url -StuckSeconds 2)

            $response.Content | Should -BeExactly 'done'
            @($script:platform.Requests | Where-Object { $_.Path -eq '/slow' }) | Should -HaveCount 1
        }

        It 'ends when /health stays silent too, says so, and shows the log' {
            $script:platform = Start-FakePlatform @{ '/slow' = @{ Silent = $true }; '/health' = @{ Silent = $true } }
            $script:logShown = 0

            { Invoke-PlatformRequest -Uri "$($script:platform.Url)/slow" -Method Post -Monitor (New-TestMonitor $script:platform.Url -StuckSeconds 2 -ShowLog { $script:logShown++ }) } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no answer to POST /slow*/health*'

            $script:logShown | Should -Be 1
        }

        It 'ends at once, with the reason, when the platform ended' {
            $script:platform = Start-FakePlatform @{ '/slow' = @{ Silent = $true }; '/health' = @{ } }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()

            { Invoke-PlatformRequest -Uri "$($script:platform.Url)/slow" -Monitor (New-TestMonitor $script:platform.Url -EndReason 'its container restarted') } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no answer to GET /slow: its container restarted*'

            $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
        }

        It 'gives up on a call that never ends although /health answers' {
            $script:platform = Start-FakePlatform @{ '/slow' = @{ Silent = $true }; '/health' = @{ } }

            { Invoke-PlatformRequest -Uri "$($script:platform.Url)/slow" -Monitor (New-TestMonitor $script:platform.Url -GiveUpSeconds 3) } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no answer to GET /slow*although /health answers*'
        }

        It 'names the reason a connection fails' {
            $script:platform = Start-FakePlatform @{ }
            $url = $script:platform.Url
            Stop-FakePlatform $script:platform
            $script:platform = $null

            { Invoke-PlatformRequest -Uri "$url/x" } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no answer to GET /x: *'
        }

        It 'never asks a proxy' {
            $script:platform = Start-FakePlatform @{ '/x' = @{ Body = 'direct' } }
            $previous = [System.Net.Http.HttpClient]::DefaultProxy
            # Nothing listens on port 9: a call through this proxy fails.
            [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new('http://127.0.0.1:9', $false)
            try {
                (Invoke-PlatformRequest -Uri "$($script:platform.Url)/x").Content | Should -BeExactly 'direct'
            }
            finally {
                [System.Net.Http.HttpClient]::DefaultProxy = $previous
            }
        }
    }

    Context 'Invoke-PlatformApi' {
        It 'returns the parsed JSON, and nothing for an empty reply' {
            $script:platform = Start-FakePlatform @{ '/json' = @{ Body = '{"id":"n1"}' }; '/empty' = @{ } }

            (Invoke-PlatformApi "$($script:platform.Url)/json").id | Should -BeExactly 'n1'
            Invoke-PlatformApi "$($script:platform.Url)/empty" -Method Post | Should -BeNullOrEmpty
        }

        It 'throws for an error status, with the status' {
            $script:platform = Start-FakePlatform @{ '/x' = @{ Status = 401 } }

            $thrown = { Invoke-PlatformApi "$($script:platform.Url)/x" } | Should -Throw -PassThru -ExceptionType ([System.Net.Http.HttpRequestException])

            $thrown.Exception.StatusCode | Should -Be ([System.Net.HttpStatusCode]::Unauthorized)
            $thrown.Exception.Message | Should -BeLike '*401*'
        }

        It 'repeats a call that got an error status, up to -MaximumRetryCount times' {
            $script:platform = Start-FakePlatform @{ '/x' = @{ Status = 503 } }

            { Invoke-PlatformApi "$($script:platform.Url)/x" -MaximumRetryCount 2 -RetryIntervalSec 0 } | Should -Throw

            $script:platform.Requests | Should -HaveCount 3
        }
    }

    Context 'Invoke-PlatformApi, for a token that no longer counts' {
        It 'does not repeat a 401: only a new sign-in helps' {
            $script:platform = Start-FakePlatform @{ '/x' = @{ Status = 401 } }

            { Invoke-PlatformApi "$($script:platform.Url)/x" -MaximumRetryCount 5 -RetryIntervalSec 0 } | Should -Throw

            $script:platform.Requests | Should -HaveCount 1
        }
    }

    Context 'Get-SampleDataState' {
        It 'reads <Body> as <Expected>' -ForEach @(
            @{ Body = '"Processing"'; Expected = 'Processing' }
            # The enum's number, should a platform be set up to write numbers.
            @{ Body = '1'; Expected = 'Processing' }
            @{ Body = '"Completed"'; Expected = 'Completed' }
            @{ Body = '0'; Expected = 'Undefined' }
        ) {
            $script:platform = Start-FakePlatform @{ '/api/platform/sampledata/state' = @{ Body = $Body } }

            Get-SampleDataState -ApiUrl $script:platform.Url | Should -BeExactly $Expected
        }

        It 'throws when the platform only answers errors: that is not the end of an import' {
            Mock Start-Sleep { }
            $script:platform = Start-FakePlatform @{ '/api/platform/sampledata/state' = @{ Status = 503 } }

            { Get-SampleDataState -ApiUrl $script:platform.Url } | Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*503*'

            $script:platform.Requests | Should -HaveCount 6
        }

        It 'is nothing for a platform that cannot import sample data' {
            $script:platform = Start-FakePlatform @{ '/api/platform/sampledata/state' = @{ Status = 404 } }

            Get-SampleDataState -ApiUrl $script:platform.Url | Should -BeNullOrEmpty
        }
    }
}
