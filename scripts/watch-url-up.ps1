function Watch-Url-Up {
    # Polls $ApiUrl until it answers 200. Returns $false when it does not within the timeout, or when its container keeps
    # crashing.
    # $OnFailureLog (for example { Get-ServiceLogTail vc-platform-web }) runs on every third failed attempt, and
    # when the wait ends because the container keeps crashing.
    # $GetRestartCount (for example { Get-ServiceRestartCount vc-platform-web }) returns how often Docker restarted the
    # container, or $null when that is not known. A crash or two can heal (a server that was not ready yet), so the wait ends
    # only at the fourth failed attempt that finds a new restart (VCST-7414).
    # After WaitSeconds it tries floor(TimeoutMinutes * 60 / RetrySeconds) times (at least once), RetrySeconds apart,
    # so the total time is approximate: the wait and each request's own time come on top.
    # In a terminal the attempts redraw one progress line; otherwise each failed attempt is a line of its own.
    param (
        [Parameter(Mandatory, Position = 0)]
        [string]$ApiUrl,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$TimeoutMinutes = 15,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$RetrySeconds = 15,
        [ValidateRange(0, [int]::MaxValue)]
        [int]$WaitSeconds = 6,
        [scriptblock]$OnFailureLog,
        [scriptblock]$GetRestartCount,
        # Without a limit, a request waits forever when the container stops while it is being served.
        [ValidateRange(1, [int]::MaxValue)]
        [int]$RequestTimeoutSeconds = 30
    )

    $printLogAttempt = 3
    $maxCrashes = 4
    $crashes = 0
    $restartCount = if ($GetRestartCount) { & $GetRestartCount }
    [int]$maxRepeat = [Math]::Max(1, [Math]::Floor($TimeoutMinutes * 60 / $RetrySeconds))

    $waitText = "Waiting for ${ApiUrl} (up to $maxRepeat checks, $RetrySeconds seconds apart)"
    Write-OutputProgress $waitText
    Wait-OutputProgress -Seconds $WaitSeconds -Text $waitText

    $lastReason = 'no answer'
    for ($attempt = 1; $attempt -le $maxRepeat; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $ApiUrl -Method Get -SkipCertificateCheck -ConnectionTimeoutSeconds $RequestTimeoutSeconds -OperationTimeoutSeconds $RequestTimeoutSeconds
            if ([int]$response.StatusCode -eq 200) {
                Write-OutputStep "$ApiUrl is up"
                return $true
            }
            $lastReason = "status $([int]$response.StatusCode)"
        }
        catch {
            $lastReason = $_.Exception.Message
            if ($OnFailureLog -and $attempt % $printLogAttempt -eq 0) {
                Clear-OutputProgress
                & $OnFailureLog | Out-Host
            }
        }
        if ($GetRestartCount) {
            $newRestartCount = & $GetRestartCount
            if ($null -ne $newRestartCount) {
                if ($null -ne $restartCount -and $newRestartCount -gt $restartCount) {
                    $crashes++
                    $lastReason = "its container stopped and Docker restarted it ($crashes of $maxCrashes)"
                }
                $restartCount = $newRestartCount
            }
            if ($crashes -ge $maxCrashes) {
                Clear-OutputProgress
                if ($OnFailureLog) {
                    & $OnFailureLog | Out-Host
                }
                Write-OutputStep "The container behind $ApiUrl keeps stopping, so waiting longer will not help. The log above should say why." -Style Error
                return $false
            }
        }
        $attemptText = "Attempt $attempt of ${maxRepeat}: $lastReason"
        Write-OutputProgress $attemptText
        if ($attempt -lt $maxRepeat) {
            Wait-OutputProgress -Seconds $RetrySeconds -Text $attemptText
        }
    }

    Write-OutputStep "$ApiUrl did not answer 200 in time (last: $lastReason). It may be down, please check!" -Style Error
    return $false
}
