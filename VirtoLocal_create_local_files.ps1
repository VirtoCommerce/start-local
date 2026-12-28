param (
    [string]$targetFolder = "VirtoLocal",
    [ValidateSet("postgres", "mysql", "sqlserver")]
    [string]$dbProvider = "",
    [string]$elasticsearchVersion = "8.18.0",
    [string]$branch = "dev",
    [int]$timeoutSec = 60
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
        New-Item $folder -ItemType Directory | Out-Null
    }
}

function New-RandomPassword {
    param([int]$Length = 12)
    $chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    $password = ""
    for ($i = 0; $i -lt $Length; $i++) {
        $password += $chars[(Get-Random -Maximum $chars.Length)]
    }
    return $password
}

# create target folder
New-Folder $targetFolder

$envFile = Join-Path $targetFolder ".env"
if (Test-Path -Path $envFile) {
    # New passwords would not match the ones in the existing database volumes
    Write-Host "Keeping the existing $envFile with its passwords, ports and DB_PROVIDER (delete it to create a new one)." -ForegroundColor Yellow
    if ($dbProvider -and -not (Select-String -Path $envFile -Pattern "^\s*DB_PROVIDER=$dbProvider\s*$" -Quiet)) {
        Write-Host "Error: -dbProvider $dbProvider does not match DB_PROVIDER in $envFile. Change it there to switch the database." -ForegroundColor Red
        exit 1
    }
}
else {
    # Prompt for DB provider if not specified via parameter
    if ([string]::IsNullOrWhiteSpace($dbProvider)) {
        Write-Host "Select your database provider:" -ForegroundColor Cyan
        Write-Host "1. PostgreSQL (default)" -ForegroundColor White
        Write-Host "2. MySQL" -ForegroundColor White
        Write-Host "3. SQL Server" -ForegroundColor White
        $dbChoice = Read-Host "Enter your choice (1, 2, or 3, default is 1)"

        switch ($dbChoice) {
            "2" { $dbProvider = "mysql" }
            "3" { $dbProvider = "sqlserver" }
            default { $dbProvider = "postgres" }
        }
    }

    Write-Host "Using database provider: $dbProvider" -ForegroundColor Green

    # create .env file
    Write-Host "Creating .env file..." -ForegroundColor Yellow

    $envFileContent = @"
DB_PROVIDER=$dbProvider

# PostgreSQL
PGSQL_VERSION=18.3
PGSQL_PORT=5432

# MySQL
MYSQL_VERSION=9.3
MYSQL_PORT=3306

# SQL Server
MSSQL_VERSION=2022-latest
MSSQL_PORT=1433

# Shared
DB_PASSWORD=$(New-RandomPassword)
STACK_VERSION=$elasticsearchVersion
PLATFORM_PORT=8090
ES_PORT=9200
KIBANA_PORT=5601
REDIS_PASSWORD=$(New-RandomPassword)
ELASTIC_PASSWORD=$(New-RandomPassword)
KIBANA_PASSWORD=$(New-RandomPassword)
REDIS_PORT=6379
FRONTEND_PORT=80
MAILPIT_VERSION=v1.35.1
MAILPIT_PORT=8025
MAILPIT_SMTP_PORT=1025
ES_CLUSTER_NAME=elasticsearch
ES_LICENSE=basic
ES_MEM_LIMIT=1g
"@
    Set-Content -Path $envFile -Value $envFileContent
    Write-Host "... .env file created" -ForegroundColor Green
}

# On Linux pwsh a rendered Invoke-WebRequest progress bar can stall the request.
$ProgressPreference = 'SilentlyContinue'

$repoUrl = "https://raw.githubusercontent.com/VirtoCommerce/start-local/refs/heads/$branch"
$platformDockerUrl = "https://raw.githubusercontent.com/VirtoCommerce/vc-docker/feat/net10/linux/platform"

function Get-RemoteFiles([string]$description, [string]$baseUrl, [string]$folder, [string[]]$names) {
    Write-Host "Downloading $description..." -ForegroundColor Yellow
    New-Folder $folder
    foreach ($name in $names) {
        Invoke-WebRequest -Uri "$baseUrl/$name" -OutFile (Join-Path $folder $name) -TimeoutSec $timeoutSec
    }
    Write-Host "... $description downloaded" -ForegroundColor Green
}

$backendDir = Join-Path $targetFolder "backend"
$frontendDir = Join-Path $targetFolder "frontend"
$scriptsDir = Join-Path $targetFolder "scripts"
Get-RemoteFiles "management scripts" $repoUrl $targetFolder @("build-VC-solution.ps1", "start-VC-solution.ps1", "stop-VC-solution.ps1", "remove-VC-solution.ps1", "update-VC-solution.ps1")
Get-RemoteFiles "scripts-helpers" "$repoUrl/scripts" $scriptsDir @("check-installed-modules.ps1", "setup-sampledata.ps1", "watch-url-up.ps1", "docker-compose-helper.ps1", "auth-helper.ps1")
Get-RemoteFiles "config files for the backend" $platformDockerUrl $backendDir @("Dockerfile", "wait-for-it.sh")
Get-RemoteFiles "config files for the frontend" "$repoUrl/frontend" $frontendDir @("Dockerfile", "nginx.conf")
Get-RemoteFiles "docker-compose files" $repoUrl $targetFolder @("docker-compose.yml", "docker-compose.postgres.yml", "docker-compose.mysql.yml", "docker-compose.sqlserver.yml")

Write-Host "File operation completed." -ForegroundColor Green

# Update vc-build
$update = Read-Host "Do you want to update vc-build (Recommended)? (Y/n)"
if ($update -eq "" -or $update -eq "y" -or $update -eq "Y") {
    Write-Host "Updating vc-build..." -ForegroundColor Yellow
    dotnet tool update --global VirtoCommerce.GlobalTool
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Error: Failed to update vc-build" -ForegroundColor Red
        Write-Host "dotnet tool update command failed with exit code: $LASTEXITCODE" -ForegroundColor Red
        exit 1
    }
    else {
        Write-Host "... vc-build updated" -ForegroundColor Green
    }
}
else {
    Write-Host "vc-build update skipped." -ForegroundColor Yellow
}

# Ask user to proceed with building the solution
$proceed = Read-Host "Do you want to proceed with building the VirtoCommerce solution? (Y/n)"
if ($proceed -eq "" -or $proceed -eq "y" -or $proceed -eq "Y") {
    Write-Host "Starting build process..." -ForegroundColor Yellow

    # Ask user to select the version
    Write-Host "Select the version to install:" -ForegroundColor Cyan
    Write-Host "1. latest-stable - Latest stable bundle of backend with compatible frontend" -ForegroundColor White
    Write-Host "2. edge - Latest available releases of backend and frontend" -ForegroundColor White
    Write-Host "3. custom - Build with a user-supplied package manifest" -ForegroundColor White
    $versionChoice = Read-Host "Enter your choice (1, 2, or 3, default is 1)"

    $vcSolutionVersion = "latest-stable"  # default
    $customPackagesJson = ""
    $customFrontendUrl = ""
    if ($versionChoice -eq "2") {
        $vcSolutionVersion = "edge"
    }
    elseif ($versionChoice -eq "3") {
        $vcSolutionVersion = "custom"
        while ([string]::IsNullOrWhiteSpace($customPackagesJson)) {
            $customPackagesJson = Read-Host "Enter path or URL to custom package manifest (required)"
        }
        $customFrontendUrl = Read-Host "Enter custom frontend ZIP URL (leave empty to use the latest vc-frontend GitHub release)"
    }

    Write-Host "Using version: $vcSolutionVersion" -ForegroundColor Green

    # Ask user about sample data installation
    $sampleDataChoice = Read-Host "Do you want to install sample data? (Y/n)"
    $skipSampleData = $false
    if ($sampleDataChoice -eq "n" -or $sampleDataChoice -eq "N") {
        $skipSampleData = $true
        Write-Host "Sample data installation will be skipped." -ForegroundColor Yellow
    }
    else {
        Write-Host "Sample data will be installed." -ForegroundColor Green
    }

    $buildArgs = @{
        vcSolutionVersion = $vcSolutionVersion
        skipSampleData    = $skipSampleData
    }
    if ($vcSolutionVersion -eq "custom") {
        $buildArgs.customPackagesJson = $customPackagesJson
        $buildArgs.customFrontendUrl  = $customFrontendUrl
    }
    & "./$targetFolder/build-VC-solution.ps1" @buildArgs
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}
else {
    Write-Host "Build process skipped. You can run it manually later using: ./$targetFolder/build-VC-solution.ps1" -ForegroundColor Yellow
}
