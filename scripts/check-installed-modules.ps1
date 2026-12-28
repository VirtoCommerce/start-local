Param(
    # [parameter(Mandatory = $true)]
    $ApiUrl = 'http://localhost:8090',
    $Username = "admin",
    $Password = "store",
    $ContainerId = "",
    $watchUrlScriptPath = "./scripts/watch-url-up.ps1",
    [int]$MinInstalledModules = 23,
    [switch]$CustomBuild # A custom package manifest may contain fewer modules: only warn about it
)

$ErrorActionPreference = "Stop"

function Get-ContainerIdByImage {
    param (
        [string]$ContainerName = "platform"
    )
    
    try {
        $containers = docker ps --filter "name=$ContainerName" --format "table {{.ID}}\t{{.Image}}\t{{.Names}}" 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to get container information: $containers"
            return $null
        }
        
        $containerLines = $containers -split "`n" | Where-Object { $_ -match '\S' }
        
        if ($containerLines.Count -eq 0) {
            Write-Error "No containers found with image '$ContainerName'"
            return $null
        }
        
        # Skip header line and get the first container ID
        $containerInfo = $containerLines[1] -split '\s+'
        $containerId = $containerInfo[0]
        
        Write-Host "Found container with image '$ContainerName': $containerId"
        return $containerId
    }
    catch {
        Write-Error "Error getting container ID: $_"
        return $null
    }
}

# Get container ID if not provided
if ([string]::IsNullOrEmpty($ContainerId)) {
    $ContainerId = Get-ContainerIdByImage -ContainerName "platform"
    if ([string]::IsNullOrEmpty($ContainerId)) {
        Write-Error "Could not find container with 'platform' image. Please provide ContainerId parameter or ensure the platform container is running."
        exit 1
    }
}

. $watchUrlScriptPath

$appAuthUrl = "$ApiUrl/connect/token"
$checkModulesUrl = "$ApiUrl/api/platform/modules"

. "$PSScriptRoot/auth-helper.ps1"

$platformIsUp = (Watch-Url-Up -ApiUrl $ApiUrl -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 15 -ContainerId $ContainerId)

if (-not $platformIsUp) {
    Write-Host "Error: Platform at $ApiUrl did not become available in time." -ForegroundColor Red
    exit 1
}

$authToken = Get-AuthToken $appAuthUrl $Username $Password
if ([string]::IsNullOrWhiteSpace($authToken)) {
    # The platform is up, and changing the default password is expected.
    Write-Host "Warning: The installed modules were not checked, because the default login of '$Username' was rejected. This is expected after a password change." -ForegroundColor Yellow
    exit 0
}

$headers = @{}
$headers.Add("Authorization", "Bearer $authToken")
try {
    $modules = Invoke-RestMethod $checkModulesUrl -Method Get -Headers $headers -SkipCertificateCheck -MaximumRetryCount 5 -RetryIntervalSec 5
}
catch {
    Write-Host "Error: Failed to check modules status at $checkModulesUrl" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
$installedModules = 0
if ($modules.Length -le 0) {
    Write-Host "Error: No module info returned from $checkModulesUrl" -ForegroundColor Red
    exit 1
}
Foreach ($module in $modules) {
    if ($module.isInstalled) {
        Write-Host "`e[32m$($module.id) version $($module.version) is installed"
        $installedModules++
    }
    if ($module.validationErrors.Length -gt 0) {
        Write-Host "Error: Module $($module.id) has validation errors:" -ForegroundColor Red
        Write-Output $module.validationErrors
        exit 1
    }
}
Write-Output "Modules installed: $installedModules"
if ($CustomBuild -and $installedModules -gt 0 -and $installedModules -lt $MinInstalledModules) {
    Write-Host "Warning: $installedModules modules are installed, a standard build has at least $MinInstalledModules." -ForegroundColor Yellow
}
elseif ($installedModules -lt $MinInstalledModules) {
    Write-Host "Error: Expected at least $MinInstalledModules installed modules, found $installedModules." -ForegroundColor Red
    exit 1
}

# start-VC-solution.ps1 checks the exit code: do not leak the one of the last docker command.
exit 0

