Param(
    [parameter(Mandatory = $true)]
    $ApiUrl,
    $SampleDataSrc,
    # The admin token of the caller (start.ps1), which signs in once per run: Identity locks admin for 15 minutes after
    # 5 failed sign-ins, so this script does not sign in on its own.
    [Parameter(Mandatory)][string]$Token,
    # Signs in again, for an import that outlives the token (30 minutes by default).
    [scriptblock]$GetToken,
    # What start watches while it waits (New-PlatformMonitor).
    [pscustomobject]$Monitor,
    # The caller has just started the platform, so an import from before runs no more, whatever the platform's state says.
    [switch]$IsPlatformNew
)

# Installs the sample data and waits until the import ends, by the platform's own word: its state, and the push notification
# the admin UI shows. There is no time limit while the import makes progress.
# Exit codes: 0 done (or nothing to install); 1 failed; 2 no longer followed, so the import may still be running; 3 the
# platform says that an import runs, but shows none, so it may be another user's or cut off long ago. The caller must not set
# the admin password after 2 or 3: the import's Users section would overwrite it.

$ErrorActionPreference = "Stop"

$sdStateUrl = "$ApiUrl/api/platform/pushnotifications"
if ([string]::IsNullOrWhiteSpace($SampleDataSrc)) {
    $sdInstallUrl = "$ApiUrl/api/platform/sampledata/autoinstall"
}
else {
    $sdInstallUrl = "$ApiUrl/api/platform/sampledata/import?url=$SampleDataSrc"
}
if (-not $Monitor) {
    $Monitor = New-PlatformMonitor -ApiUrl $ApiUrl
}
$headers = @{ Authorization = "Bearer $Token" }
$mayBeRunning = 'The import may still be running. Once it has ended, run start again.'

function Get-ImportNotification {
    # The import's push notification: by -Id, else the newest one of an import, which may have finished meanwhile (the platform
    # imports once per database). Nothing when the platform has none (it keeps them in memory, so a restart loses them).
    param([string]$Id)

    $query = if ($Id) { @{ Ids = @($Id); start = 0; count = 1 } } else { @{ start = 0; count = 50 } }
    # A search, so it is safe to repeat.
    $reply = Invoke-PlatformApi $sdStateUrl -Method Post -Body ($query | ConvertTo-Json) -Headers $headers -MaximumRetryCount 5 -Monitor $Monitor
    $imports = @($reply.notifyEvents | Where-Object { $_ })
    if (-not $Id) {
        $imports = @($imports | Where-Object { $_.notifyType -eq 'SampleDataImportPushNotification' })
    }
    $imports | Select-Object -First 1
}

$notificationId = $null
try {
    $isRunning = (Get-SampleDataState -ApiUrl $ApiUrl -Monitor $Monitor) -eq 'Processing'
    if (-not $isRunning) {
        # Not repeated on an error status: the platform has refused it.
        $installResult = Invoke-PlatformApi $sdInstallUrl -Method Post -Headers $headers -Monitor $Monitor
        $notificationId = [string]$installResult.id
        # The platform answers with an empty 200 when it has nothing to install: sample data is installed already, or none is
        # available. It does so too for an import that has started since the question above.
        $isRunning = -not $notificationId -and (Get-SampleDataState -ApiUrl $ApiUrl -Monitor $Monitor) -eq 'Processing'
        if (-not $notificationId -and -not $isRunning) {
            Write-OutputStep 'The platform reports nothing to install (sample data is installed already, or none is available).'
            exit 0
        }
    }
    if ($isRunning) {
        Write-OutputStep 'A sample data import is already running. Waiting for it to end.'
    }
}
catch [System.InvalidOperationException] {
    Write-OutputStep "Error: $($_.Exception.Message)" -Style Error
    Write-OutputStep $mayBeRunning -Style Error
    exit 2
}
catch {
    Write-OutputStep "Error: Failed to start sample data installation at $sdInstallUrl" -Style Error
    Write-OutputStep $_.Exception.Message -Style Error
    exit 1
}

$import = $null
$lastProgress = $null
$lastDescription = $null
$isRenewed = $false
$missingPolls = 0
$isOwnImport = [bool]$notificationId
$idle = [System.Diagnostics.Stopwatch]::StartNew()
while ($true) {
    Start-Sleep -Seconds 3
    try {
        $import = Get-ImportNotification -Id $notificationId
        $isRenewed = $false
        if (-not $import -and (Get-SampleDataState -ApiUrl $ApiUrl -Monitor $Monitor) -ne 'Processing') {
            Write-OutputStep 'The sample data import has ended. The platform no longer has its report, so whether it had errors is not known; see the platform log.' -Style Warning
            exit 0
        }
    }
    catch {
        $failure = $_.Exception.Message
        if ($_.Exception.StatusCode -eq [System.Net.HttpStatusCode]::Unauthorized -and $GetToken -and -not $isRenewed) {
            try {
                $newToken = & $GetToken
                if ($newToken) {
                    $headers = @{ Authorization = "Bearer $newToken" }
                    $isRenewed = $true
                    continue
                }
                $failure = 'The token has expired, and the platform refused the new sign-in.'
            }
            catch [System.InvalidOperationException] {
                $failure = $_.Exception.Message
            }
        }
        Write-OutputStep "Error: Failed to query sample data installation state at $sdStateUrl" -Style Error
        Write-OutputStep $failure -Style Error
        Write-OutputStep $mayBeRunning -Style Error
        exit 2
    }

    # The state is stored in the database, but the job and its notification live in the platform's memory: when the platform
    # dies during an import, the state stays Processing for good. The platform also shows a notification only to the user who
    # started the import, so one that this run did not start may go on unseen. A few polls, since it may come a moment later.
    $missingPolls = if ($import) { 0 } else { $missingPolls + 1 }
    if ($missingPolls -ge 5 -and -not $IsPlatformNew -and -not $isOwnImport) {
        Write-OutputStep 'Error: The platform says that a sample data import runs, but shows no progress of it. Another user started it, or the platform restarted while it ran, which ends it for good.' -Style Error
        Write-OutputStep "$mayBeRunning If nobody imports sample data now, run ./stop.ps1, then ./start.ps1." -Style Error
        exit 3
    }
    if ($missingPolls -ge 5) {
        Write-OutputStep 'Error: The sample data import was interrupted: the platform restarted while it ran, and does not continue it. The sample data is incomplete, and the platform imports it only into a database that never had it, so a full import needs a new database.' -Style Error
        exit 1
    }

    if ($import) {
        $notificationId = $import.id
        # The import's own progress text; outside a terminal, a line only when it changes.
        $description = "$($import.description)".Trim()
        if ($description -and $description -cne $lastDescription) {
            Write-OutputProgress $description
            $lastDescription = $description
        }
        if ($import.finished) {
            break
        }
    }
    $progress = "$($import.description)|$($import.processedCount)|$($import.errorCount)|$(@($import.progressLog).Count)"
    if ($progress -cne $lastProgress) {
        $lastProgress = $progress
        $idle.Restart()
    }
    elseif ($idle.Elapsed.TotalSeconds -ge $Monitor.GiveUpSeconds) {
        Write-OutputStep "Error: The sample data import made no progress for $(Format-OutputDuration ([timespan]::FromSeconds($Monitor.GiveUpSeconds)))." -Style Error
        Write-OutputStep $mayBeRunning -Style Error
        exit 2
    }
}

# Only now: the import goes on after an error.
if ($import.errorCount -gt 0) {
    foreach ($importError in @($import.errors)) {
        Write-OutputStep "  $importError" -Style Dim
    }
    Write-OutputStep "Error: Sample data installation failed with $($import.errorCount) error(s)." -Style Error
    exit 1
}
Write-OutputStep 'Sample data installation complete.'
