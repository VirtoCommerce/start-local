# Returns the output lines of a docker command. Docker can stop responding while a container is restarting,
# so the command is stopped after a timeout.
function Get-DockerOutput {
    param([string[]]$Arguments, [int]$TimeoutSeconds = 20)

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new("docker")
    $Arguments | ForEach-Object { $startInfo.ArgumentList.Add($_) }
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        $process.Kill($true)
        Write-Host "'docker $($Arguments[0])' did not respond in $TimeoutSeconds seconds." -ForegroundColor Yellow
        return
    }
    return ($output.Result + $errors.Result) -split '\r?\n' | Where-Object { $_ }
}

function Watch-Url-Up {
    param 
    (
        [string]$ApiUrl = "http://localhost:8090", # Host URL
        [int]$TimeoutMinutes = 1, # Max period of time for retry attempts in minutes
        [int]$RetrySeconds = 1, # Period of time between retry attempts in seconds
        [int]$WaitSeconds = 6, # Period of time before start retry attempts in seconds
        [string]$ContainerId = "virtocommerce-vc-platform-web-1" # $ContainerId to write host container log on each 3 unsuccess attempt
    )

    $printLogAttempt = 3
    $restartContainerAttempt = 9
    $maxCrashes = 4 # The container restarts after a crash and may recover, for example when the database was not ready yet
    $crashes = 0

    $responseStatus = 0
    [int]$maxRepeat = $TimeoutMinutes * 60 / $RetrySeconds


    Write-Host "`e[33mWait before $ApiUrl check status attempts for $WaitSeconds seconds."
    Start-Sleep -s $WaitSeconds

    $attempt = 1
    $responseStatus = 0
    do {
        Write-Host "`e[33mTry to open $ApiUrl. Attempt # $attempt of $maxRepeat."
        try {
            # Without a timeout, the request can wait forever if the container stops while it is being served
            $response = Invoke-WebRequest $ApiUrl -Method Get -TimeoutSec 30
            $responseStatus = [int] $response.StatusCode
        }
        catch {
            # Out-Host: anything written to the output would become a part of the function result
            # --since: ignore crashes that happened before the last start of the container
            $startedAt = Get-DockerOutput "inspect", "--format", "{{.State.StartedAt}}", $ContainerId
            $logs = @(Get-DockerOutput "logs", "--since", "$startedAt", $ContainerId)
            $crash = $logs -cmatch 'Unhandled exception\.' | Select-Object -First 1
            if ($crash) {
                $crashes++
                if ($crashes -ge $maxCrashes) {
                    $logs | Out-Host
                    Write-Host "Error: The platform keeps crashing: $crash" -ForegroundColor Red
                    exit 1
                }
                Write-Host "The platform has crashed, waiting for it to restart ($crashes of $maxCrashes): $crash" -ForegroundColor Yellow
            }
            if ($attempt % $printLogAttempt -eq 0) {
                Write-Host "Current $ContainerId container log is:"
                $logs | Out-Host
            }
            if ($attempt % $restartContainerAttempt -eq 0) {
                Write-Host "`e[31mForce to restart container $ContainerId"
                docker restart $ContainerId | Out-Host
            }
            if ($maxRepeat -gt $attempt) {
                Start-Sleep -s $RetrySeconds
            }
            $attempt ++
        }
    } until ($responseStatus -eq 200 -or $maxRepeat -lt $attempt)

    if ($responseStatus -eq 200) {
        Write-Host "`e[32m$ApiUrl is up!"
        $result = $true
    }
    else {
        Write-Host "`e[31m$ApiUrl may be down, please check!"
        $result = $false
    }

    return $result
}
