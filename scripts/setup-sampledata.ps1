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
    [pscustomobject]$Monitor
)

# Installs the sample data and waits until the import ends, by the platform's own word: its state, and the push notification
# the admin UI shows. There is no time limit while the import makes progress.
# Exit codes: 0 done (or nothing to install); 1 failed; 2 no longer followed, so the import may still be running. The caller
# must not set the admin password then: the import's Users section would overwrite it.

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
    # The import's push notification: by -Id, else the one of an import that has not finished. Nothing when the platform has
    # none (it keeps them in memory, so a restart loses them).
    param([string]$Id)

    $query = if ($Id) { @{ Ids = @($Id); start = 0; count = 1 } } else { @{ start = 0; count = 50 } }
    # A search, so it is safe to repeat.
    $reply = Invoke-PlatformApi $sdStateUrl -Method Post -Body ($query | ConvertTo-Json) -Headers $headers -MaximumRetryCount 5 -Monitor $Monitor
    $imports = @($reply.notifyEvents | Where-Object { $_ })
    if (-not $Id) {
        $imports = @($imports | Where-Object { $_.notifyType -eq 'SampleDataImportPushNotification' -and -not $_.finished })
    }
    $imports | Select-Object -First 1
}

$notificationId = $null
try {
    $isRunning = (Get-SampleDataState -ApiUrl $ApiUrl -Monitor $Monitor) -eq 'Processing'
    if ($isRunning) {
        Write-OutputStep 'A sample data import is already running. Waiting for it to end.'
    }
    else {
        # Not repeated on an error status: the platform has refused it.
        $installResult = Invoke-PlatformApi $sdInstallUrl -Method Post -Headers $headers -Monitor $Monitor
        $notificationId = [string]$installResult.id
        if (-not $notificationId) {
            # The platform answers with an empty 200 when it has nothing to install: sample data is installed already, or none
            # is available. There is no import job to wait for.
            Write-OutputStep 'The platform reports nothing to install (sample data is installed already, or none is available).'
            exit 0
        }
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
        if ($_.Exception.StatusCode -eq [System.Net.HttpStatusCode]::Unauthorized -and $GetToken -and -not $isRenewed) {
            $headers = @{ Authorization = "Bearer $(& $GetToken)" }
            $isRenewed = $true
            continue
        }
        Write-OutputStep "Error: Failed to query sample data installation state at $sdStateUrl" -Style Error
        Write-OutputStep $_.Exception.Message -Style Error
        Write-OutputStep $mayBeRunning -Style Error
        exit 2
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
