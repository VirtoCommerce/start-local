param (
    [string]$solutionFolder = "VirtoLocal",
    [bool]$skipSampleData = $true
)

$ErrorActionPreference = "Stop"

function Test-PortInUse {
    param([int]$Port)

    if ($IsWindows) {
        # Windows: use netstat
        $listeningPorts = netstat -an | Where-Object { $_ -match "LISTENING" }
        return $listeningPorts | Where-Object { $_ -match ":$Port\s" }
    }
    else {
        # Linux/macOS: use ss command (modern replacement for netstat)
        try {
            $ssOutput = ss -tuln | Where-Object { $_ -match "LISTEN" }
            return $ssOutput | Where-Object { $_ -match ":$Port\s" }
        }
        catch {
            # Fallback: try lsof if ss is not available
            try {
                $lsofOutput = lsof -i :$Port 2>$null
                return $lsofOutput | Where-Object { $_ -match "LISTEN" }
            }
            catch {
                Write-Warning "Could not check port $Port - port checking tools not available"
                return $null
            }
        }
    }
}

# Windows only: tries to bind the port and returns the socket error, or nothing if the port can be used.
# Finds what netstat does not show: ports held by Docker Desktop (AddressAlreadyInUse)
# and port ranges reserved by Hyper-V/WinNAT (AccessDenied).
function Get-PortBindError {
    param([int]$Port)

    if (-not $IsWindows) { return }

    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    try {
        $listener.Start()
    }
    catch {
        return $_.Exception.InnerException.SocketErrorCode
    }
    finally {
        $listener.Stop()
    }
}

$startCommand = "./$solutionFolder/start-VC-solution.ps1"
if (-not $skipSampleData) {
    $startCommand += ' -skipSampleData $false'
}

# A direct start skips sample data by default, so remind how to install it on the next attempt.
function Write-RestartHint {
    if (-not $skipSampleData) {
        Write-Host "Sample data was not installed. After changing the port, run: $startCommand" -ForegroundColor Yellow
    }
}

# The containers keep running after a failed check, so that their logs can be reviewed.
function Exit-WithFailedStep {
    param([string]$Message)

    Write-Host "Error: $Message" -ForegroundColor Red
    Write-Host "The containers are still running. Review the platform log: docker logs $platformContainer" -ForegroundColor Yellow
    Write-Host "To try again, run:" -ForegroundColor Yellow
    Write-Host "  ./$solutionFolder/stop-VC-solution.ps1" -ForegroundColor Yellow
    Write-Host "  $startCommand" -ForegroundColor Yellow
    exit 1
}

$scriptsDir = Join-Path $solutionFolder "scripts"
$dockerComposePath = "$solutionFolder/docker-compose.yml"
if (-not (Test-Path -Path $dockerComposePath)) {
    Write-Host "Error: Docker compose file not found: $dockerComposePath" -ForegroundColor Red
    exit 1
}

. "$scriptsDir/docker-compose-helper.ps1"

$envFile = Join-Path $solutionFolder ".env"
if (-not (Test-Path -Path $envFile)) {
    Write-Host "Error: .env file not found: $envFile" -ForegroundColor Red
    exit 1
}

# Parse .env into a hashtable the way compose reads it: without surrounding quotes and inline comments.
$envValues = @{}
foreach ($envLine in Get-Content $envFile) {
    if ($envLine -match '^\s*([^#=\s][^=]*)=(.*)$') {
        $envName = $matches[1].Trim()
        $envValue = $matches[2].Trim()
        if ($envValue -match '^(["''])(.*?)\1') {
            $envValue = $matches[2]
        }
        else {
            $envValue = $envValue -replace '(^|\s+)#.*$'
        }
        $envValues[$envName] = $envValue
    }
}

if (-not $envValues["DB_PROVIDER"]) {
    Write-Host "Error: DB_PROVIDER is not set in $envFile" -ForegroundColor Red
    exit 1
}
$dbProvider = $envValues["DB_PROVIDER"].ToLower()
$validProviders = @("postgres", "mysql", "sqlserver")
if ($dbProvider -notin $validProviders) {
    Write-Host "Error: Invalid DB_PROVIDER '$dbProvider' in .env file. Must be one of: $($validProviders -join ', ')" -ForegroundColor Red
    exit 1
}

$dbOverridePath = "$solutionFolder/docker-compose.$dbProvider.yml"
if (-not (Test-Path -Path $dbOverridePath)) {
    Write-Host "Error: Docker compose override file not found: $dbOverridePath" -ForegroundColor Red
    exit 1
}

Write-Host "Using database provider: $dbProvider" -ForegroundColor Cyan

# DB port variable and its default for the active provider
$dbPorts = @{
    "postgres"  = @{ Name = "PGSQL_PORT"; Default = "5432" }
    "mysql"     = @{ Name = "MYSQL_PORT"; Default = "3306" }
    "sqlserver" = @{ Name = "MSSQL_PORT"; Default = "1433" }
}
$dbPort = $dbPorts[$dbProvider]

Write-Host "Checking required ports..." -ForegroundColor Yellow
# Published ports with the same defaults as in the compose files; values from .env take precedence.
$ports = [ordered]@{
    PLATFORM_PORT     = "8090"
    ES_PORT           = "9200"
    KIBANA_PORT       = "5601"
    REDIS_PORT        = "6379"
    FRONTEND_PORT     = "80"
    MAILPIT_PORT      = "8025"
    MAILPIT_SMTP_PORT = "1025"
}
$ports[$dbPort.Name] = $dbPort.Default
foreach ($varName in @($ports.Keys)) {
    if ($envValues[$varName]) {
        $ports[$varName] = $envValues[$varName]
    }
}

foreach ($port in $ports.Values) {
    Write-Host "Checking port '$port'..."
    $portInUse = Test-PortInUse -Port $port
    $bindError = Get-PortBindError -Port $port
    if ($portInUse -or $bindError -eq "AddressAlreadyInUse") {
        Write-Host "Local TCP port $port is busy, please review ports configuration in '.env' file" -ForegroundColor Red
        Write-RestartHint
        exit 1
    }
    elseif ($bindError -eq "AccessDenied") {
        Write-Host "Local TCP port $port is reserved by Windows, please choose another port in '.env' file" -ForegroundColor Red
        Write-Host "Reserved ranges: netsh int ipv4 show excludedportrange protocol=tcp" -ForegroundColor Red
        Write-RestartHint
        exit 1
    }
    else {
        Write-Host "... port '$port' is free"
    }
}
Write-Host "Ports check completed" -ForegroundColor Green

# 127.0.0.1, not localhost: PowerShell tries IPv6 (::1) first and can hang on it until the connection times out.
$platformApiUrl = "http://127.0.0.1:$($ports.PLATFORM_PORT)"

Write-Host "Starting VC solution..." -ForegroundColor Yellow
Invoke-DockerCompose -f $dockerComposePath -f $dbOverridePath up -d
if ($LASTEXITCODE -ne 0) {
    Write-Host "Error: Failed to start VC solution" -ForegroundColor Red
    Write-Host "docker compose command failed with exit code: $LASTEXITCODE" -ForegroundColor Red
    exit 1
}
Write-Host "... VC solution started" -ForegroundColor Green

Write-Host "Checking installed modules..." -ForegroundColor Yellow
# Written by build-VC-solution.ps1
$solutionVersionPath = "$solutionFolder/backend/solution-version.txt"
$customBuild = (Test-Path -Path $solutionVersionPath) -and (Get-Content $solutionVersionPath -TotalCount 1) -eq "custom"
$platformContainer = "$($solutionFolder.ToLower())-vc-platform-web-1"
& "./$scriptsDir/check-installed-modules.ps1" -ApiUrl $platformApiUrl -ContainerId $platformContainer -watchUrlScriptPath "$scriptsDir/watch-url-up.ps1" -CustomBuild:$customBuild
if ($LASTEXITCODE -ne 0) {
    Exit-WithFailedStep "The platform is not available or its modules are not installed correctly"
}
Write-Host "... Installed modules checked" -ForegroundColor Green

if ($skipSampleData) {
    Write-Host "Skipping sampledata setup (--skipSampleData)" -ForegroundColor Yellow
}
else {
    Write-Host "Setting up sampledata..." -ForegroundColor Yellow
    & "./$scriptsDir/setup-sampledata.ps1" -ApiUrl $platformApiUrl -Verbose -Debug
    if ($LASTEXITCODE -ne 0) {
        Exit-WithFailedStep "Sample data was not installed"
    }
    Write-Host "... Sampledata set up" -ForegroundColor Green
}

Write-Host ""
Write-Host "Virto Commerce is running:" -ForegroundColor Green
Write-Host "  Frontend:          http://localhost:$($ports.FRONTEND_PORT)"
Write-Host "  Platform:          http://localhost:$($ports.PLATFORM_PORT)"
Write-Host "  Kibana:            http://localhost:$($ports.KIBANA_PORT)"
Write-Host "  Mailpit (e-mails): http://localhost:$($ports.MAILPIT_PORT)"

# Callers check the exit code: do not leak the one of the last docker command.
exit 0
