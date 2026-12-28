function Watch-Url-Up {
    # Polls $ApiUrl until it answers 200. Returns $false when it does not within the timeout, or when its container keeps
    # crashing.
    # $OnFailureLog (for example { Get-ServiceLogTail vc-platform-web }) runs on every third failed attempt, and
    # when the wait ends because the container keeps crashing.
    # $GetRestartCount (for example { Get-ServiceRestartCount vc-platform-web }) returns how often Docker restarted the
    # container, as @{ RestartCount; Problem }: RestartCount is $null when that is not known, and Problem says why. A crash
    # or two can heal (a server that was not ready yet), so the wait ends only at the fourth failed attempt that finds a new
    # restart (VCST-7414).
    # After WaitSeconds it checks every RetrySeconds, at least once, until TimeoutMinutes have passed. The number of checks in
    # the messages is an upper bound: slow requests leave time for fewer. TimeoutMinutes covers WaitSeconds, the pauses and
    # the requests. What can come on top: an answer that starts and then stalls (Get-PlatformCallOptions), and what
    # $GetRestartCount and $OnFailureLog take after the last request.
    # In a terminal the attempts redraw one progress line; otherwise each failed attempt is a line of its own.
    param (
        [Parameter(Mandatory, Position = 0)]
        [string]$ApiUrl,
        # The URL the messages name, when $ApiUrl is not the one to open (Get-ProbeUrl). The reason a request failed can still
        # name the address it called.
        [string]$DisplayUrl = $ApiUrl,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$TimeoutMinutes = 15,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$RetrySeconds = 15,
        [ValidateRange(0, [int]::MaxValue)]
        [int]$WaitSeconds = 6,
        [scriptblock]$OnFailureLog,
        [scriptblock]$GetRestartCount,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$RequestTimeoutSeconds = 30
    )

    $printLogAttempt = 3
    $maxCrashes = 4
    $crashes = 0
    # Universal time: a change to or from summer time must not move the end.
    $deadline = (Get-Date -AsUTC).AddMinutes($TimeoutMinutes)
    [int]$maxRepeat = [Math]::Max(1, [Math]::Floor($TimeoutMinutes * 60 / $RetrySeconds))
    $restarts = if ($GetRestartCount) { & $GetRestartCount }
    $restartCount = $restarts.RestartCount
    $problemShown = $false

    $waitText = "Waiting for ${DisplayUrl} (up to $maxRepeat checks, $RetrySeconds seconds apart)"
    Write-OutputProgress $waitText
    Wait-OutputProgress -Seconds $WaitSeconds -Text $waitText

    $lastReason = 'no answer'
    for ($attempt = 1; $attempt -le $maxRepeat; $attempt++) {
        $logShown = $false
        $secondsLeft = [Math]::Ceiling(($deadline - (Get-Date -AsUTC)).TotalSeconds)
        $callOptions = Get-PlatformCallOptions -TimeoutSeconds ([Math]::Clamp($secondsLeft, 1, $RequestTimeoutSeconds))
        try {
            $response = Invoke-WebRequest -Uri $ApiUrl -Method Get @callOptions
            if ([int]$response.StatusCode -eq 200) {
                Write-OutputStep "$DisplayUrl is up"
                return $true
            }
            $lastReason = "status $([int]$response.StatusCode)"
        }
        catch {
            $lastReason = $_.Exception.Message
            if ($OnFailureLog -and $attempt % $printLogAttempt -eq 0) {
                Clear-OutputProgress
                & $OnFailureLog | Out-Host
                $logShown = $true
            }
        }
        $restarts = if ($GetRestartCount) { & $GetRestartCount }
        if ($null -ne $restarts.RestartCount) {
            if ($null -ne $restartCount -and $restarts.RestartCount -gt $restartCount) {
                $crashes++
                $lastReason = "its container stopped and Docker restarted it ($crashes of $maxCrashes)"
            }
            $restartCount = $restarts.RestartCount
        }
        elseif ($restarts.Problem -and -not $problemShown) {
            Write-OutputStep "Cannot see whether the container keeps crashing: $($restarts.Problem)" -Style Warning
            $problemShown = $true
        }
        if ($crashes -ge $maxCrashes) {
            Clear-OutputProgress
            if ($OnFailureLog -and -not $logShown) {
                & $OnFailureLog | Out-Host
            }
            Write-OutputStep "The container behind $DisplayUrl keeps stopping, so waiting longer will not help." -Style Error
            return $false
        }
        $attemptText = "Attempt $attempt of ${maxRepeat}: $lastReason"
        Write-OutputProgress $attemptText
        if ($attempt -eq $maxRepeat -or (Get-Date -AsUTC).AddSeconds($RetrySeconds) -ge $deadline) {
            break
        }
        Wait-OutputProgress -Seconds $RetrySeconds -Text $attemptText
    }

    Write-OutputStep "$DisplayUrl did not answer 200 in time (last: $lastReason). It may be down, please check!" -Style Error
    return $false
}
