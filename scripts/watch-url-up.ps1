function Watch-Url-Up {
    # Polls $ApiUrl until it answers 200. Returns $false when it does not within the timeout.
    # $OnFailureLog (for example { docker compose logs --tail 50 vc-platform-web }) runs on every third failed attempt.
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
        [scriptblock]$OnFailureLog
    )

    $printLogAttempt = 3
    [int]$maxRepeat = [Math]::Max(1, [Math]::Floor($TimeoutMinutes * 60 / $RetrySeconds))

    $waitText = "Waiting for ${ApiUrl} (up to $maxRepeat checks, $RetrySeconds seconds apart)"
    Write-OutputProgress $waitText
    Wait-OutputProgress -Seconds $WaitSeconds -Text $waitText

    $lastReason = 'no answer'
    for ($attempt = 1; $attempt -le $maxRepeat; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $ApiUrl -Method Get -SkipCertificateCheck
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
        $attemptText = "Attempt $attempt of ${maxRepeat}: $lastReason"
        Write-OutputProgress $attemptText
        if ($attempt -lt $maxRepeat) {
            Wait-OutputProgress -Seconds $RetrySeconds -Text $attemptText
        }
    }

    Write-OutputStep "$ApiUrl did not answer 200 in time (last: $lastReason). It may be down, please check!" -Style Error
    return $false
}
