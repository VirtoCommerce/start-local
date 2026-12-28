param (
    [string]$targetFolder = "VirtoLocal",
    [ValidateSet("latest-stable", "edge", "custom")]
    [string]$vcSolutionVersion = "latest-stable",
    [string]$customPackagesJson,
    [string]$customFrontendUrl,
    [bool]$skipSampleData = $false
)

# Stop at the first failed step (for example, a file that was not downloaded) instead of continuing without it.
$ErrorActionPreference = "Stop"

function New-Folder($folder) {
    try {
        $folder = Resolve-Path $folder -ErrorAction Stop
        Write-Host "Folder exists: $folder" -ForegroundColor Green
    }
    catch {
        Write-Host "Target folder '$folder' does not exist, creating it..." -ForegroundColor Yellow
        New-Item $folder -ItemType Directory
    }
}

if ($vcSolutionVersion -eq "latest-stable") {
    $vcModulesBundle = "latest"
    $packagesJsonUrl = "https://raw.githubusercontent.com/VirtoCommerce/vc-modules/refs/heads/master/bundles/$vcModulesBundle/package.json"
    $frontendZipUrl = (Invoke-WebRequest -Uri $packagesJsonUrl).Content | ConvertFrom-Json | Select-Object -ExpandProperty "ThemeB2BVue"
}
elseif ($vcSolutionVersion -eq "edge") {
    $vcModulesBundle = "edge"
    $releaseInfo = Invoke-RestMethod -Uri "https://api.github.com/repos/VirtoCommerce/vc-frontend/releases/latest"
    $frontendZipUrl = $releaseInfo.assets.browser_download_url
}
else {
    if ([string]::IsNullOrWhiteSpace($customPackagesJson)) {
        Write-Host "Error: -customPackagesJson is required when -vcSolutionVersion is 'custom'." -ForegroundColor Red
        exit 1
    }
    # Only prompts on direct CLI invocation. VirtoLocal_create_local_files.ps1 always
    # passes -customFrontendUrl (possibly empty), so ContainsKey() is true and this is skipped.
    if ([string]::IsNullOrWhiteSpace($customFrontendUrl) -and -not $PSBoundParameters.ContainsKey('customFrontendUrl')) {
        $customFrontendUrl = Read-Host "Enter custom frontend ZIP URL (leave empty to use the latest vc-frontend GitHub release)"
    }
    if ([string]::IsNullOrWhiteSpace($customFrontendUrl)) {
        $releaseInfo = Invoke-RestMethod -Uri "https://api.github.com/repos/VirtoCommerce/vc-frontend/releases/latest"
        $frontendZipUrl = $releaseInfo.assets.browser_download_url
    }
    else {
        $frontendZipUrl = $customFrontendUrl
    }
}

# build backend
$backendDir = Join-Path $targetFolder "backend"
$customPackagesJsonPath = Join-Path $backendDir "custom-packages.json"
New-Folder $backendDir

if ($vcSolutionVersion -eq "custom") {
    if ($customPackagesJson -match '^https?://') {
        Write-Host "Downloading custom package manifest from $customPackagesJson..." -ForegroundColor Yellow
        try {
            Invoke-WebRequest -Uri $customPackagesJson -OutFile $customPackagesJsonPath -ErrorAction Stop
        }
        catch {
            Write-Host "Error: failed to download custom package manifest from '$customPackagesJson': $($_.Exception.Message)" -ForegroundColor Red
            exit 1
        }
    }
    else {
        try {
            $resolvedSource = (Resolve-Path -Path $customPackagesJson -ErrorAction Stop).Path
        }
        catch {
            Write-Host "Error: custom package manifest not found at '$customPackagesJson'." -ForegroundColor Red
            exit 1
        }
        # the installed manifest itself can be passed, for example after editing its versions
        if ($resolvedSource -ne (Join-Path (Resolve-Path $backendDir).Path "custom-packages.json")) {
            Copy-Item -Path $resolvedSource -Destination $customPackagesJsonPath -Force
        }
    }

    # Verify the manifest is well-formed JSON and has the required fields
    try {
        $manifest = Get-Content -Raw -Path $customPackagesJsonPath | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-Host "Error: custom package manifest at '$customPackagesJsonPath' is not valid JSON: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    if (-not $manifest.PlatformVersion) {
        Write-Host "Error: custom package manifest is missing required field 'PlatformVersion'." -ForegroundColor Red
        exit 1
    }
    Write-Host "Custom manifest verified: PlatformVersion = $($manifest.PlatformVersion)" -ForegroundColor Green
    try {
        [void][System.Version]::Parse(($manifest.PlatformVersion -split '-', 2)[0])
    }
    catch {
        Write-Host "Warning: PlatformVersion '$($manifest.PlatformVersion)' may not be parseable by vc-build (System.Version expects numeric major.minor[.build[.revision]] before any prerelease suffix)." -ForegroundColor Yellow
    }
}

if ($vcSolutionVersion -eq "latest-stable") {
    $stablePackagesJsonPath = Join-Path $backendDir "stable-packages.json"
    Invoke-WebRequest -Uri $packagesJsonUrl -OutFile $stablePackagesJsonPath
}

Write-Host "Building backend ($vcSolutionVersion)..." -ForegroundColor Yellow
# @(): a single value must stay an array to be splatted
$sourceArgs = @(switch ($vcSolutionVersion) {
        "latest-stable" { "--package-manifest-path", $stablePackagesJsonPath }
        "edge" { "-Edge" }
        "custom" { "--package-manifest-path", $customPackagesJsonPath }
    })
$publishDir = Join-Path (Resolve-Path $backendDir).Path "publish"
$vcBuildLocation = "."
if ($vcSolutionVersion -eq "edge") {
    # vc-build -Edge saves the versions to vc-package.json in the current folder and takes them from there next time,
    # so it runs in a folder that is empty before every build.
    $vcBuildLocation = Join-Path $backendDir "edge-build"
    if (Test-Path -Path $vcBuildLocation) {
        Remove-Item -Recurse -Force $vcBuildLocation
    }
    New-Item -ItemType Directory -Path $vcBuildLocation | Out-Null
}
# The platform image is linux/amd64. Without the explicit architecture vc-build takes the one of the host,
# and on arm64 no module assembly gets to the probing path.
Push-Location $vcBuildLocation
try {
    vc-build install @sourceArgs `
        --probing-path $publishDir/app_data/modules `
        --discovery-path $publishDir/modules `
        --root $publishDir `
        --skip-dependency-solving `
        --target-architecture X64
}
finally {
    Pop-Location
}
if ($LASTEXITCODE -ne 0) {
    Write-Host "Error: Failed to build backend" -ForegroundColor Red
    Write-Host "Build command failed with exit code: $LASTEXITCODE" -ForegroundColor Red
    exit 1
}
Write-Host "... Backend built successfully" -ForegroundColor Green

# build backend Docker image
Write-Host "Building backend Docker image..." -ForegroundColor Yellow
docker build --no-cache -t "vc-platform:local-latest" -f $backendDir/Dockerfile $backendDir
if ($LASTEXITCODE -ne 0) {
    Write-Host "Error: Failed to build backend Docker image" -ForegroundColor Red
    Write-Host "Build command failed with exit code: $LASTEXITCODE" -ForegroundColor Red
    exit 1
}
Write-Host "... Backend Docker image built successfully" -ForegroundColor Green

# start-VC-solution.ps1 reads it to check the modules of a custom build less strictly
Set-Content -Path (Join-Path $backendDir "solution-version.txt") -Value $vcSolutionVersion

#remove publish folder
Write-Host "Removing publish folder..." -ForegroundColor Yellow
if (Test-Path -Path $backendDir/publish) {
    Remove-Item -Recurse -Force $backendDir/publish
}
Write-Host "... Publish folder removed" -ForegroundColor Green

# download and extract frontend files
Write-Host "Downloading and extracting frontend files..." -ForegroundColor Yellow
$frontendDir = Join-Path $targetFolder "frontend"
New-Folder $frontendDir
Invoke-WebRequest -Uri $frontendZipUrl -OutFile $frontendDir/frontend.zip
# Left over if a previous build failed
if (Test-Path -Path $frontendDir/artifact) {
    Remove-Item -Recurse -Force $frontendDir/artifact
}
Expand-Archive -Path $frontendDir/frontend.zip -DestinationPath $frontendDir/artifact
Remove-Item -Path $frontendDir/frontend.zip -Force
Write-Host "... Frontend files downloaded and extracted" -ForegroundColor Green

# build frontend Docker image
Write-Host "Building frontend Docker image..." -ForegroundColor Yellow
docker build -t "vc-frontend:local-latest" -f $frontendDir/Dockerfile $frontendDir
if ($LASTEXITCODE -ne 0) {
    Write-Host "Error: Failed to build frontend Docker image" -ForegroundColor Red
    Write-Host "Build command failed with exit code: $LASTEXITCODE" -ForegroundColor Red
    exit 1
}
Write-Host "... Frontend Docker image built successfully" -ForegroundColor Green
Remove-Item -Recurse -Force $frontendDir/artifact

# Ask user to proceed with running the solution
$proceed = Read-Host "Do you want to proceed with running the VirtoCommerce solution? (Y/n)"
if ($proceed -eq "" -or $proceed -eq "y" -or $proceed -eq "Y") {
    Write-Host "Starting run process..." -ForegroundColor Yellow
    & "./$targetFolder/start-VC-solution.ps1" -skipSampleData $skipSampleData
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}
else {
    Write-Host "Run process skipped. You can run it manually later using: ./$targetFolder/start-VC-solution.ps1" -ForegroundColor Yellow
}
