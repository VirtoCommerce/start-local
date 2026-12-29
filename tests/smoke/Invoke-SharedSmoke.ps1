#Requires -Version 7.4
# Shared-services smoke (DESIGN §8 Smoke): a services stack (PostgreSQL, HTTPS, Elasticsearch, Redis) and two platform
# stacks on it, `mgmt` (without Elasticsearch) and `tenant`, each installed non-interactively and then started again.
# Both platforms trust the development certificate through EXTRA_CA_CERTS. Then:
#   - both platforms answer /health on localhost, and both sit on the services stack's shared network;
#   - each platform has its own database on the services stack's server (§15.5), and its own registration;
#   - each platform's DataProtection key ring is in its own Redis database (P15);
#   - from the tenant's container, openssl verifies mgmt.dev.internal against the mounted EXTRA_CA_CERTS file (§15.1,
#     short of .NET: F3 runs the .NET client);
#   - a full remove of the tenant leaves mgmt healthy, with its database and registration.
# The stacks are left running: CI runners are discarded, and locally each folder's remove.ps1 takes it down (platform
# stacks first, then the services stack).
param (
    # Holds services/, mgmt/ and tenant/; outside the repository, and not yet there.
    [Parameter(Mandatory)][string]$WorkFolder,
    # The published ports are BasePort + 1 and up, away from the defaults a stack of your own may be using.
    [ValidateRange(1024, 65000)][int]$BasePort = 28000
)

$ErrorActionPreference = 'Stop'

$repositoryRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../..')).ProviderPath
. (Join-Path $repositoryRoot 'scripts/_init.ps1')
. (Join-Path $PSScriptRoot '_smoke.ps1')

function Get-ProjectContainerId {
    # The ids of the running containers of one Compose service of a project.
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Service
    )

    $global:LASTEXITCODE = 0
    $containerIds = @(docker ps --quiet --filter "label=com.docker.compose.project=$Project" --filter "label=com.docker.compose.service=$Service")
    Assert-NativeSuccess "docker ps for $Project/$Service"
    , [string[]]$containerIds
}

function Invoke-InContainer {
    # Runs a shell command in the one running container of a project's service. Never throws for the command's own failure:
    # the caller asserts on ExitCode and Output. docker exec attaches no stdin, so a client that waits for input ends.
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][string]$Command
    )

    $containerIds = Get-ProjectContainerId -Project $Project -Service $Service
    if ($containerIds.Count -ne 1) {
        throw [System.InvalidOperationException]::new("Expected one running container of $Project/$Service, found $($containerIds.Count).")
    }
    $global:LASTEXITCODE = 0
    $output = docker exec $containerIds[0] sh -c $Command 2>&1
    [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output   = (@($output | ForEach-Object { "$_" }) -join [Environment]::NewLine).Trim()
    }
}

function Wait-Smoke {
    # True once the condition holds, false when it does not within the timeout.
    param(
        [Parameter(Mandatory)][scriptblock]$Condition,
        [int]$TimeoutSeconds = 90,
        [int]$RetrySeconds = 5
    )

    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        if (& $Condition) {
            return $true
        }
        if ([datetime]::UtcNow -ge $deadline) {
            return $false
        }
        Start-Sleep -Seconds $RetrySeconds
    }
}

function Invoke-SmokeStart {
    # The folder's start.ps1, as a user runs it again after the installer started the stack (a registered platform stack
    # must not trip over its own registration).
    param([Parameter(Mandatory)][string]$Folder)

    $global:LASTEXITCODE = 0
    & (Join-Path $Folder 'start.ps1') -nonInteractive
    $exitCode = $LASTEXITCODE
    Assert-Smoke ($exitCode -eq 0) "start.ps1 in $(Split-Path -Leaf $Folder) exited with code $exitCode"
}

function Get-ServerDatabase {
    # The databases of the services stack's PostgreSQL server. docker exec runs psql over the container's local socket.
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$ServicesProject)

    $result = Invoke-InContainer -Project $ServicesProject -Service 'vc-db' -Command 'psql -U postgres -At -c "SELECT datname FROM pg_database"'
    Assert-Smoke ($result.ExitCode -eq 0) "psql listed the databases ($($result.Output))"
    , [string[]]@($result.Output -split '\r?\n' | Where-Object { $_ })
}

function Test-DataProtectionKeyInRedis {
    # True when the platform's DataProtection key ring (the fixed key VirtoCommerce-Keys) is in this Redis database. The
    # password is expanded inside the container, so it is on no command line of this host. A redis-cli that does not
    # answer fails the smoke: its silence must not pass for "no key ring".
    param(
        [Parameter(Mandatory)][string]$ServicesProject,
        [Parameter(Mandatory)][int]$Database
    )

    $command = 'redis-cli --no-auth-warning -a "$REDIS_PASSWORD" -n {0} exists VirtoCommerce-Keys' -f $Database
    $result = Invoke-InContainer -Project $ServicesProject -Service 'redis' -Command $command
    Assert-Smoke ($result.ExitCode -eq 0 -and $result.Output -cin '0', '1') "redis-cli answered for Redis database $Database (exit $($result.ExitCode): $($result.Output))"
    $result.Output -ceq '1'
}

function Get-NetworkMember {
    # The Compose projects and services on one network, as "<project>/<service>".
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Network)

    $global:LASTEXITCODE = 0
    $members = @(docker ps --filter "network=$Network" --format '{{.Label "com.docker.compose.project"}}/{{.Label "com.docker.compose.service"}}')
    Assert-NativeSuccess "docker ps on the network $Network"
    , [string[]]$members
}

function Write-StackEnv {
    # The .env a user writes before the first install: the role and the keys the role does not derive. The installer
    # keeps the file and adds the rest.
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string[]]$Line
    )

    $null = New-Item -ItemType Directory -Path $Folder
    Set-Content -LiteralPath (Join-Path $Folder '.env') -Value (@('COMPOSE_PATH_SEPARATOR=;') + $Line) -Encoding utf8NoBOM
}

$work = [System.IO.Path]::GetFullPath($WorkFolder)
Assert-OutsideRepository -Path $work -RepositoryRoot $repositoryRoot -ParameterName 'WorkFolder'
if (Test-Path -LiteralPath $work) {
    throw [System.ArgumentException]::new("WorkFolder '$work' already exists. The shared smoke starts from an empty folder.", 'WorkFolder')
}
$services = Join-Path $work 'services'
$mgmt = Join-Path $work 'mgmt'
$tenant = Join-Path $work 'tenant'
$stackFolders = @($services, $mgmt, $tenant)

# The three stacks use the Compose projects services, mgmt and tenant, and so the volumes <project>_*, the network
# services-shared and the images vc-platform:<project>-latest. Never run over what is already there.
$projects = @($stackFolders | ForEach-Object { Split-Path -Leaf $_ })
foreach ($project in $projects) {
    $global:LASTEXITCODE = 0
    $volumes = @(docker volume ls --format '{{.Name}}' | Where-Object { $_ -clike "${project}_*" })
    Assert-NativeSuccess "docker volume ls for $project"
    $containers = @(docker ps --all --quiet --filter "label=com.docker.compose.project=$project")
    Assert-NativeSuccess "docker ps for $project"
    $hasImage = (Test-DockerImage -Name "vc-platform:$project-latest") -or (Test-DockerImage -Name "vc-frontend:$project-latest")
    if ($volumes.Count -gt 0 -or $containers.Count -gt 0 -or $hasImage) {
        throw [System.InvalidOperationException]::new("Refusing to run: Docker already holds containers, volumes or images of the Compose project '$project', and the smoke would use them. Run this on a clean Docker host, or remove them first.")
    }
}

# Ports: the services stack, then the two platform stacks (S9 wants every platform port and storefront port apart).
$ports = @{
    PGSQL = $BasePort + 1; ES = $BasePort + 2; KIBANA = $BasePort + 3; REDIS = $BasePort + 4
    MAILPIT = $BasePort + 5; MAILPIT_SMTP = $BasePort + 6
    MgmtPlatform = $BasePort + 10; MgmtFrontend = $BasePort + 11
    TenantPlatform = $BasePort + 20; TenantFrontend = $BasePort + 21
}
# The development certificate that build.ps1 exports into each platform folder, which is also the certificate both
# platforms serve (the services stack's certificates volume holds one copy). Each platform trusts it as its own CA file.
$mgmtCa = Join-Path (Get-DevCertificateFolder -SolutionFolder $mgmt) $script:DevCertificateFileName
$tenantCa = Join-Path (Get-DevCertificateFolder -SolutionFolder $tenant) $script:DevCertificateFileName

$null = New-Item -ItemType Directory -Path $work
# Entry scripts never run with the repository root as the working directory; a tenant remove deletes its own folder.
Push-Location -LiteralPath $work
try {
    # 1. The services stack. The default services list, with Kibana off and Elasticsearch single-node (CI runners cap the
    # kernel limits the clustered one wants). A COMPOSE_FILE and a STACK_ROLE in .env are what a wrapper writes.
    $servicesFiles = Get-DefaultComposeFiles -Provider postgres -Https $true -Role services
    $servicesFiles = Set-ComposeFeature $servicesFiles kibana $false -Role services
    $servicesFiles = Set-ComposeFeature $servicesFiles esLimited $true -Role services
    Write-Host "services COMPOSE_FILE: $($servicesFiles -join '; ')" -ForegroundColor Cyan
    Write-StackEnv -Folder $services -Line @(
        'STACK_ROLE=services', "COMPOSE_FILE=$(ConvertTo-ComposeFileValue $servicesFiles ';')",
        "PGSQL_PORT=$($ports.PGSQL)", "ES_PORT=$($ports.ES)", "KIBANA_PORT=$($ports.KIBANA)", "REDIS_PORT=$($ports.REDIS)"
        "MAILPIT_PORT=$($ports.MAILPIT)", "MAILPIT_SMTP_PORT=$($ports.MAILPIT_SMTP)"
    )
    Invoke-SmokeInstall -Target $services -RepositoryRoot $repositoryRoot -ReleaseChannel ''
    Invoke-SmokeStart -Folder $services

    # 2. mgmt uses no Elasticsearch (RND-167); tenant uses every shared server. Both trust the development certificate.
    Write-StackEnv -Folder $mgmt -Line @(
        'STACK_ROLE=platform', 'SERVICES_FOLDER=../services', "EXTRA_CA_CERTS=$mgmtCa",
        "PLATFORM_PORT=$($ports.MgmtPlatform)", "FRONTEND_PORT=$($ports.MgmtFrontend)"
    )
    Invoke-SmokeInstall -Target $mgmt -RepositoryRoot $repositoryRoot -Option @{ skipElasticsearch = $true }
    Invoke-SmokeStart -Folder $mgmt

    Write-StackEnv -Folder $tenant -Line @(
        'STACK_ROLE=platform', 'SERVICES_FOLDER=../services', "EXTRA_CA_CERTS=$tenantCa",
        "PLATFORM_PORT=$($ports.TenantPlatform)", "FRONTEND_PORT=$($ports.TenantFrontend)"
    )
    Invoke-SmokeInstall -Target $tenant -RepositoryRoot $repositoryRoot
    Invoke-SmokeStart -Folder $tenant

    # 3. What the three stacks wrote.
    $servicesEnv = Get-EnvTable -Document (Read-EnvFile -Path (Join-Path $services '.env'))
    $mgmtEnv = Get-EnvTable -Document (Read-EnvFile -Path (Join-Path $mgmt '.env'))
    $tenantEnv = Get-EnvTable -Document (Read-EnvFile -Path (Join-Path $tenant '.env'))
    $servicesProject = [string]$servicesEnv['COMPOSE_PROJECT_NAME']
    $mgmtProject = [string]$mgmtEnv['COMPOSE_PROJECT_NAME']
    $tenantProject = [string]$tenantEnv['COMPOSE_PROJECT_NAME']
    Assert-Smoke ((($servicesProject, $mgmtProject, $tenantProject) -join ' ') -ceq 'services mgmt tenant') "the projects are services, mgmt and tenant ($servicesProject, $mgmtProject, $tenantProject)"
    $networkName = [string]$servicesEnv['SERVICES_NETWORK_NAME']
    Assert-Smoke ($networkName -ceq 'services-shared') "the services stack names its shared network services-shared (got '$networkName')"
    Assert-Smoke ([string]$mgmtEnv['REDIS_DATABASE'] -cne [string]$tenantEnv['REDIS_DATABASE']) "the platforms have their own Redis databases ($($mgmtEnv['REDIS_DATABASE']) and $($tenantEnv['REDIS_DATABASE']))"
    $mgmtHostname = [string]$mgmtEnv['PLATFORM_HOSTNAME']
    Assert-Smoke ($mgmtHostname -ceq 'mgmt.dev.internal') "mgmt's URL is https://${mgmtHostname}:$($ports.MgmtPlatform)"

    # 4. Both platforms answer on localhost, without the hosts line and without trusting the certificate.
    foreach ($platform in @(@{ Name = 'mgmt'; Port = $ports.MgmtPlatform }, @{ Name = 'tenant'; Port = $ports.TenantPlatform })) {
        $healthUrl = "https://localhost:$($platform.Port)/health"
        Assert-Smoke (Watch-Url-Up -ApiUrl $healthUrl -TimeoutMinutes 5 -RetrySeconds 10 -WaitSeconds 0) "$($platform.Name): $healthUrl answers 200"
    }

    # 5. Both platform containers are on the services stack's shared network, next to the servers.
    $networkMembers = Get-NetworkMember -Network $networkName
    foreach ($member in 'mgmt/vc-platform-web', 'tenant/vc-platform-web', 'services/vc-db', 'services/redis') {
        Assert-Smoke ($networkMembers -ccontains $member) "$member is on $networkName ($($networkMembers -join ', '))"
    }

    # 6. §15.5: each platform created its own database on the one server. And each registered itself (S10).
    $databases = Get-ServerDatabase -ServicesProject $servicesProject
    foreach ($key in 'mgmt', 'tenant') {
        $expectedDatabase = "VirtoCommerce_$key"
        Assert-Smoke ($databases -ccontains $expectedDatabase) "the database $expectedDatabase exists ($($databases -join ', '))"
        $registrationPath = Get-StackRegistryPath -ServicesFolder $services -ProjectName $key
        Assert-Smoke (Test-Path -LiteralPath $registrationPath -PathType Leaf) "$registrationPath registers the stack"
    }

    # 7. P15: the key ring is in each platform's own Redis database. The platform writes it when it first needs it,
    # which can be a moment after /health.
    foreach ($stack in @(@{ Name = 'mgmt'; Database = [int]$mgmtEnv['REDIS_DATABASE'] }, @{ Name = 'tenant'; Database = [int]$tenantEnv['REDIS_DATABASE'] })) {
        $hasKeyRing = Wait-Smoke { Test-DataProtectionKeyInRedis -ServicesProject $servicesProject -Database $stack.Database }
        Assert-Smoke $hasKeyRing "$($stack.Name): VirtoCommerce-Keys is in its Redis database $($stack.Database)"
    }
    $unusedDatabase = 15
    Assert-Smoke (-not (Test-DataProtectionKeyInRedis -ServicesProject $servicesProject -Database $unusedDatabase)) "no key ring is in the unused Redis database $unusedDatabase"

    # 8. §15.1 short of .NET: from the tenant's container, mgmt's URL verifies by name against the mounted CA file.
    $caInContainer = (Get-ExtraCaMountPlan -Value $tenantCa -BaseDirectory $tenant)[0].Target
    $verifyCommand = "openssl s_client -connect ${mgmtHostname}:$($ports.MgmtPlatform) -servername $mgmtHostname -verify_return_error -verify_hostname $mgmtHostname -CAfile $caInContainer </dev/null 2>&1"
    $verified = Invoke-InContainer -Project $tenantProject -Service 'vc-platform-web' -Command $verifyCommand
    Assert-Smoke ($verified.ExitCode -eq 0 -and $verified.Output -match 'Verify return code: 0 \(ok\)') `
        "from tenant, openssl verifies ${mgmtHostname}:$($ports.MgmtPlatform) against $caInContainer (exit $($verified.ExitCode)): $($verified.Output -split '\r?\n' | Select-String -Pattern 'Verif|verify|error|not found' | Select-Object -First 6)"

    # 9. A full remove of the tenant leaves mgmt as it was. Its own process: the script deletes its own folder.
    $global:LASTEXITCODE = 0
    & pwsh -NoProfile -File (Join-Path $tenant 'remove.ps1') -nonInteractive
    Assert-NativeSuccess 'remove.ps1 in tenant'
    Assert-Smoke (-not (Test-Path -LiteralPath $tenant)) 'the tenant folder is gone'
    Assert-Smoke (-not (Test-Path -LiteralPath (Get-StackRegistryPath -ServicesFolder $services -ProjectName $tenantProject))) 'the tenant is unregistered'
    Assert-Smoke (Test-Path -LiteralPath (Get-StackRegistryPath -ServicesFolder $services -ProjectName $mgmtProject) -PathType Leaf) 'mgmt is still registered'
    Assert-Smoke (Watch-Url-Up -ApiUrl "https://localhost:$($ports.MgmtPlatform)/health" -TimeoutMinutes 2 -RetrySeconds 10 -WaitSeconds 0) 'mgmt still answers /health after the tenant was removed'
    $databasesAfter = Get-ServerDatabase -ServicesProject $servicesProject
    Assert-Smoke ($databasesAfter -ccontains 'VirtoCommerce_mgmt') "VirtoCommerce_mgmt is still there ($($databasesAfter -join ', '))"
    Assert-Smoke ($databasesAfter -cnotcontains 'VirtoCommerce_tenant') 'VirtoCommerce_tenant went with the tenant'
    Assert-Smoke (Test-DataProtectionKeyInRedis -ServicesProject $servicesProject -Database ([int]$mgmtEnv['REDIS_DATABASE'])) "mgmt's key ring is still in its Redis database"

    Write-Host 'Shared smoke passed.' -ForegroundColor Green
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    foreach ($folder in $stackFolders) {
        Write-SmokeDiagnostics -Folder $folder
    }
    exit 1
}
finally {
    Pop-Location
}
exit 0
