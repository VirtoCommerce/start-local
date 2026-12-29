# How the scripts call the platform on this machine.
#
# A call has no time limit of its own: a slow answer is waited for, never taken for a failure. While it waits, the script
# checks that the platform is still there. Waiting ends only when the platform ended (its container restarted or stopped, its
# process exited), when it is stuck (/health is silent too), or after half an hour with no answer (env-first amendment of
# 2026-12-28, "waiting for the platform").

function Get-ProbeUrl {
    # The address the scripts call for a localhost URL: 127.0.0.1. For localhost, PowerShell tries ::1 first, and on Windows
    # it can wait there until the connection times out (VCST-7414). An IPv6 BIND_ADDRESS keeps localhost: 127.0.0.1 may
    # not reach it.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues
    )

    if (([string]$EnvValues['BIND_ADDRESS']).Contains(':')) {
        return $Url
    }
    $Url -replace '^(https?://)localhost(?=[:/]|$)', '${1}127.0.0.1'
}

function Get-PlatformCallOptions {
    # The options of a short question to the platform (is it up yet, does /health answer), to splat into Invoke-WebRequest or
    # Invoke-RestMethod. A call that must not be cut off goes through Invoke-PlatformRequest instead.
    # - Its certificate is the development one.
    # - No proxy: PowerShell uses the system's, which may exempt localhost but not 127.0.0.1 (Get-ProbeUrl).
    # - A time limit, for the answer to start and for each pause while it is read: without one, a call waits forever when
    #   the container stops while it is being served (VCST-7414).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [ValidateRange(1, [int]::MaxValue)][int]$TimeoutSeconds = 30
    )

    @{
        SkipCertificateCheck     = $true
        NoProxy                  = $true
        ConnectionTimeoutSeconds = $TimeoutSeconds
        OperationTimeoutSeconds  = $TimeoutSeconds
    }
}

function New-PlatformMonitor {
    # What Invoke-PlatformRequest watches while it waits for an answer.
    # -GetEndReason: a script block that returns why the platform will not answer any more ("its container restarted"), or
    # nothing while it runs or when that is not known. -ShowLog: prints the end of the platform's log.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ApiUrl,
        [scriptblock]$GetEndReason,
        [scriptblock]$ShowLog,
        [ValidateRange(1, [int]::MaxValue)][int]$CheckSeconds = 10,
        # How long /health may stay silent before the platform counts as stuck.
        [ValidateRange(1, [int]::MaxValue)][int]$StuckSeconds = 300,
        # The backstop for a call, or an import without progress, that never ends although /health answers.
        [ValidateRange(1, [int]::MaxValue)][int]$GiveUpSeconds = 1800
    )

    [pscustomobject]@{
        ApiUrl        = $ApiUrl
        GetEndReason  = $GetEndReason
        ShowLog       = $ShowLog
        CheckSeconds  = $CheckSeconds
        StuckSeconds  = $StuckSeconds
        GiveUpSeconds = $GiveUpSeconds
    }
}

function Test-PlatformAnswers {
    # True when /health answers at all. Its status does not matter: an unhealthy platform (a module that failed to load,
    # Redis away) answers 503, and is still working.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory, Position = 0)][pscustomobject]$Monitor)

    $callOptions = Get-PlatformCallOptions -TimeoutSeconds ([Math]::Min(10, $Monitor.StuckSeconds))
    try {
        $null = Invoke-WebRequest -Uri "$($Monitor.ApiUrl)/health" -SkipHttpErrorCheck @callOptions
        $true
    }
    catch {
        Write-Verbose "/health does not answer: $($_.Exception.Message)"
        $false
    }
}

function Invoke-PlatformRequest {
    # Sends one request to the platform, once, and waits for the answer as long as the platform is alive (see the top of this
    # file). Returns [pscustomobject]@{ StatusCode; Content }, for an error status too. A -Body that is a dictionary is sent as
    # a form. Throws InvalidOperationException, with the reason, when there will be no answer: the platform may have done what
    # it was asked all the same. Without -Monitor only /health is watched.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Uri,
        [string]$Method = 'Get',
        [System.Collections.IDictionary]$Headers = @{},
        [object]$Body,
        [string]$ContentType = 'application/json',
        [AllowNull()][pscustomobject]$Monitor
    )

    $address = [uri]$Uri
    if (-not $Monitor) {
        $Monitor = New-PlatformMonitor -ApiUrl $address.GetLeftPart([System.UriPartial]::Authority)
    }
    $noAnswer = { param($reason) [System.InvalidOperationException]::new("The platform gave no answer to $($Method.ToUpperInvariant()) $($address.AbsolutePath): $reason") }

    $handler = [System.Net.Http.HttpClientHandler]::new()
    # As in Get-PlatformCallOptions: no proxy, and the development certificate.
    $handler.UseProxy = $false
    $handler.ServerCertificateCustomValidationCallback = [System.Net.Http.HttpClientHandler]::DangerousAcceptAnyServerCertificateValidator
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method.ToUpperInvariant()), $address)
    try {
        foreach ($name in $Headers.Keys) {
            $null = $request.Headers.TryAddWithoutValidation($name, [string]$Headers[$name])
        }
        if ($Body -is [System.Collections.IDictionary]) {
            $fields = [System.Collections.Generic.Dictionary[string, string]]::new()
            foreach ($name in $Body.Keys) {
                $fields[$name] = [string]$Body[$name]
            }
            $request.Content = [System.Net.Http.FormUrlEncodedContent]::new($fields)
        }
        elseif ($null -ne $Body) {
            $request.Content = [System.Net.Http.StringContent]::new([string]$Body, [System.Text.Encoding]::UTF8, $ContentType)
        }

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $silence = [System.Diagnostics.Stopwatch]::StartNew()
        $nextCheck = $Monitor.CheckSeconds
        $isAnnounced = $false
        $answer = $client.SendAsync($request)
        # Half a second at a time, so that Ctrl+C works.
        while ([System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]@($answer), 500) -lt 0) {
            if ($watch.Elapsed.TotalSeconds -lt $nextCheck) {
                continue
            }
            $reason = if ($Monitor.GetEndReason) { & $Monitor.GetEndReason }
            if (-not $reason) {
                if (Test-PlatformAnswers $Monitor) {
                    $silence.Restart()
                }
                if ($silence.Elapsed.TotalSeconds -ge $Monitor.StuckSeconds) {
                    $reason = "it is stuck, /health has been silent for $(Format-OutputDuration ([timespan]::FromSeconds($Monitor.StuckSeconds))) too"
                }
                elseif ($watch.Elapsed.TotalSeconds -ge $Monitor.GiveUpSeconds) {
                    $reason = "nothing came for $(Format-OutputDuration ([timespan]::FromSeconds($Monitor.GiveUpSeconds))), although /health answers"
                }
            }
            if ($reason) {
                if ($Monitor.ShowLog) {
                    Clear-OutputProgress
                    & $Monitor.ShowLog | Out-Host
                }
                throw (& $noAnswer $reason)
            }
            if (-not $isAnnounced -and $watch.Elapsed.TotalSeconds -ge 30) {
                Write-OutputStep "The platform takes its time to answer $($address.AbsolutePath). Waiting as long as it runs." -Style Dim
                $isAnnounced = $true
            }
            $nextCheck = $watch.Elapsed.TotalSeconds + $Monitor.CheckSeconds
        }
        if ($answer.IsFaulted) {
            # A connection that breaks is most often a platform that ended: that says more than the socket's error.
            $reason = if ($Monitor.GetEndReason) { & $Monitor.GetEndReason }
            throw (& $noAnswer $(if ($reason) { $reason } else { $answer.Exception.GetBaseException().Message }))
        }
        $response = $answer.Result
        try {
            [pscustomobject]@{
                StatusCode = [int]$response.StatusCode
                Content    = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
        }
        finally {
            $response.Dispose()
        }
    }
    finally {
        # Also drops a request that is still waiting.
        $client.Dispose()
        $request.Dispose()
    }
}

function Invoke-PlatformApi {
    # Invoke-PlatformRequest for the platform's JSON API: returns the parsed reply, or nothing for an empty one. Throws
    # HttpRequestException, which has the StatusCode, for an error status; one is retried -MaximumRetryCount times, for a call
    # that is safe to repeat, except a 401, which only a new sign-in helps, and a 404. A call that gets no answer is not retried
    # (InvalidOperationException).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Uri,
        [string]$Method = 'Get',
        [System.Collections.IDictionary]$Headers = @{},
        [object]$Body,
        [ValidateRange(0, [int]::MaxValue)][int]$MaximumRetryCount = 0,
        [ValidateRange(0, [int]::MaxValue)][int]$RetryIntervalSec = 5,
        [AllowNull()][pscustomobject]$Monitor
    )

    for ($attempt = 0; ; $attempt++) {
        $response = Invoke-PlatformRequest -Uri $Uri -Method $Method -Headers $Headers -Body $Body -Monitor $Monitor
        if ($response.StatusCode -lt 400) {
            break
        }
        if ($attempt -ge $MaximumRetryCount -or $response.StatusCode -in 401, 404) {
            $status = [System.Net.HttpStatusCode]$response.StatusCode
            throw [System.Net.Http.HttpRequestException]::new("The platform answered with status $($response.StatusCode) ($status).", $null, $status)
        }
        Start-Sleep -Seconds $RetryIntervalSec
    }
    if (-not [string]::IsNullOrWhiteSpace($response.Content)) {
        $response.Content | ConvertFrom-Json
    }
}

function Get-SampleDataState {
    # What the platform says about its sample data: Undefined (never imported), Processing or Completed (which says nothing
    # about errors). It needs no sign-in. Nothing when the platform cannot import any (a 404: it has no such module). Throws
    # InvalidOperationException when the platform does not say: a caller must not take that for "no import runs".
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ApiUrl,
        [AllowNull()][pscustomobject]$Monitor
    )

    try {
        $state = Invoke-PlatformApi "$ApiUrl/api/platform/sampledata/state" -MaximumRetryCount 5 -Monitor $Monitor
    }
    catch [System.Net.Http.HttpRequestException] {
        if ($_.Exception.StatusCode -eq [System.Net.HttpStatusCode]::NotFound) {
            return $null
        }
        throw [System.InvalidOperationException]::new("The platform does not say whether a sample data import runs. $($_.Exception.Message)", $_.Exception)
    }
    switch ("$state") {
        '0' { 'Undefined' }
        '1' { 'Processing' }
        '2' { 'Completed' }
        default { "$state" }
    }
}
