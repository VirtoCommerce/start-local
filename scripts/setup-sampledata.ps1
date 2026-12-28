Param(
    [parameter(Mandatory = $true)]
    $ApiUrl,
    $SampleDataSrc,
    # The admin token of the caller (start.ps1), which signs in once per run: Identity locks admin for 15 minutes after
    # 5 failed sign-ins, so this script does not sign in on its own.
    [Parameter(Mandatory)][string]$Token
)

$ErrorActionPreference = "Stop"

$sdStateUrl = "$ApiUrl/api/platform/pushnotifications"
if ([string]::IsNullOrWhiteSpace($SampleDataSrc)) {
    $sdInstallUrl = "$ApiUrl/api/platform/sampledata/autoinstall"
}
else {
    $sdInstallUrl = "$ApiUrl/api/platform/sampledata/import?url=$SampleDataSrc"
}
$headers = @{ Authorization = "Bearer $Token" }
# The call that starts the import may answer slowly, and must not be repeated: it gets more time than the others.
$installOptions = Get-PlatformCallOptions -TimeoutSeconds 300
$callOptions = Get-PlatformCallOptions

try {
    # Sent once: it starts an import, so a retry after a slow reply could start a second one.
    $installResult = Invoke-RestMethod -Uri $sdInstallUrl -ContentType "application/json" -Method Post -Headers $headers @installOptions
}
catch {
    Write-OutputStep "Error: Failed to start sample data installation at $sdInstallUrl" -Style Error
    Write-OutputStep $_.Exception.Message -Style Error
    exit 1
}

$notificationId = $installResult.id
if ([string]::IsNullOrEmpty($notificationId)) {
    # The platform answers with an empty 200 when it has nothing to install: sample data is installed already, or none is
    # available. There is no import job to wait for.
    Write-OutputStep 'The platform reports nothing to install (sample data is installed already, or none is available).'
    exit 0
}
$NotificationStateJson = @"
     {"Ids":["$notificationId"],"start":0, "count": 1}
"@

$notify = @{}
$lastDescription = $null
$cycleCount = 0
$maxCycles = 180   # 180 * 3s sleep ≈ 9 minutes
do {
    Start-Sleep -s 3
    try {
        $state = Invoke-RestMethod "$sdStateUrl" -Body $NotificationStateJson -Method Post -ContentType "application/json" -Headers $headers @callOptions
    }
    catch {
        Write-OutputStep "Error: Failed to query sample data installation state at $sdStateUrl" -Style Error
        Write-OutputStep $_.Exception.Message -Style Error
        exit 1
    }
    if ($state.notifyEvents -ne $null ) {
        $notify = $state.notifyEvents
        if ($notify.errorCount -gt 0) {
            Write-OutputStep ($notify | Out-String).Trim() -Style Dim
            Write-OutputStep 'Error: Sample data installation failed.' -Style Error
            exit 1
        }
        # The import's own progress text; outside a terminal, a line only when it changes.
        $description = "$($notify.description)".Trim()
        if ($description -and $description -cne $lastDescription) {
            Write-OutputProgress $description
            $lastDescription = $description
        }
    }
    $cycleCount++
}
while (([string]::IsNullOrEmpty($notify.finished)) -and $cycleCount -lt $maxCycles)

if ([string]::IsNullOrEmpty($notify.finished)) {
    Write-OutputStep "Error: Sample data installation did not complete within $($maxCycles * 3) seconds." -Style Error
    exit 1
}
Write-OutputStep 'Sample data installation complete.'
