Param(
    [Parameter(Mandatory)][string]$ApiUrl,
    # The admin token of the caller (start.ps1), which has waited until the platform answers and signed in once: Identity
    # locks admin for 15 minutes after 5 failed sign-ins, so the scripts do not sign in on their own.
    [Parameter(Mandatory)][string]$Token,
    # The modules the platform should load (Get-ExpectedModuleIds); not compared when not given.
    [string[]]$ExpectedModuleIds,
    # The expected ones that the admin UI uninstalled (Get-UninstalledModuleIds): reported, not missed.
    [string[]]$UninstalledModuleIds = @(),
    # The file in which the user lists the modules (Get-PackageSourceName), for the messages.
    [string]$PackageSource = 'vc-package.json',
    # What to do about a missing module, when the caller knows.
    [string]$MissingAdvice,
    # What start watches while it waits for an answer (New-PlatformMonitor).
    [pscustomobject]$Monitor
)

# Reads the platform's diagnostics, which list only what is installed. The modules list (/api/platform/modules) also
# loads the external modules catalog, so it fails offline or behind a TLS-intercepting proxy.
# There is no minimum count: a solution may hold only a few modules. A module that failed to load is in the errors list.

$ErrorActionPreference = "Stop"

$systemInfoUrl = "$ApiUrl/api/platform/diagnostics/systeminfo"
$errorsUrl = "$ApiUrl/api/platform/diagnostics/errors"

# Safe to repeat: a platform that has just started may answer an error at first.
$callOptions = @{ MaximumRetryCount = 5; RetryIntervalSec = 5; Monitor = $Monitor }
$requestUrl = $systemInfoUrl
try {
    $systemInfo = Invoke-PlatformApi $systemInfoUrl -Headers @{ Authorization = "Bearer $Token" } @callOptions
    $requestUrl = $errorsUrl
    # Anonymous. The platform gives the error details in the Development environment only, a generic text otherwise.
    $failedModules = Invoke-PlatformApi $errorsUrl @callOptions
}
catch {
    Write-OutputStep "Error: Failed to check modules status at $requestUrl" -Style Error
    Write-OutputStep $_.Exception.Message -Style Error
    exit 1
}

$installedModules = @($systemInfo.installedModules)
if ($installedModules.Count -eq 0) {
    Write-OutputStep "Error: No installed modules reported by $systemInfoUrl" -Style Error
    exit 1
}

$installedIds = [System.Collections.Generic.HashSet[string]]::new([string[]]@($installedModules | ForEach-Object { $_.id }), [System.StringComparer]::OrdinalIgnoreCase)
$leftOutIds = @($ExpectedModuleIds | Where-Object { $UninstalledModuleIds -contains $_ -and -not $installedIds.Contains($_) } | Sort-Object -Unique)
if ($leftOutIds.Count -gt 0) {
    # Before the errors: a module that needs one of these fails to load. The two causes look the same on the volume, since the
    # platform removes the old version of a module before it installs the new one.
    Write-OutputStep "Not in the platform: $($leftOutIds -join ', '). They were uninstalled in the admin UI, or an update there failed halfway. To get one back, install it in the admin UI. To keep it out of the next builds too, remove it from $PackageSource and run ./build.ps1." -Style Warning
}

$failedModules = @($failedModules | Where-Object { $_ })
foreach ($module in $failedModules) {
    Write-OutputStep "Error: Module $($module.id) has errors:" -Style Error
    foreach ($validationError in @($module.validationErrors)) {
        Write-OutputStep "  $validationError" -Style Error
    }
}
if ($failedModules.Count -gt 0) {
    exit 1
}
# One line for all the modules: their count, and against the expected ones, the extra ones by id.
$summary = "Modules installed: $($installedModules.Count)"
if ($PSBoundParameters.ContainsKey('ExpectedModuleIds')) {
    # A module the platform never found (a missing folder, a mount that failed) is in neither list above.
    $expectedIds = [System.Collections.Generic.HashSet[string]]::new([string[]]@($ExpectedModuleIds | Where-Object { $leftOutIds -notcontains $_ }), [System.StringComparer]::OrdinalIgnoreCase)
    $missingIds = @($expectedIds | Where-Object { -not $installedIds.Contains($_) } | Sort-Object -Unique)
    if ($missingIds.Count -gt 0) {
        Write-OutputStep "Error: Modules expected but not installed: $($missingIds -join ', ')$(if ($MissingAdvice) { ". $MissingAdvice" })" -Style Error
        exit 1
    }
    # Installed from the admin UI, or a module of the platform's own: not an error, but the count would not add up.
    $extraIds = @($installedModules | ForEach-Object { $_.id } | Where-Object { -not $expectedIds.Contains($_) } | Sort-Object -Unique)
    $extra = if ($extraIds.Count -gt 0) { "; also installed: $($extraIds -join ', ')" } else { '' }
    $summary += " ($($expectedIds.Count) expected$extra)"
}
Write-OutputStep $summary
