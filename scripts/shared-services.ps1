# Preflight for the stack roles (S9, S11, S17, S18, P3, P15): the .env rules of a platform stack, the checks of a services
# stack and of a platform stack, and the helpers they ask Docker, the certificate and the resolver with. Also what start
# and stop of a stack role ask: the certificate check of start, the stop guards, the platform's public URL.
#
# Loaded after preflight.ps1; Invoke-Preflight calls Get-StackPreflightErrors and Get-ComposeProjectArguments. Every
# $EnvValues here is the stack's own .env table (what start reads), never the merged table Compose sees.

# The services of a standalone stack's own servers (S18), and the suffixes of their data volumes.
$script:StandaloneServerServices = @('vc-db', 'es', 'es-setup', 'kibana', 'redis')
$script:StandaloneServerVolumeSuffixes = @('postgres_data', 'mysql_data', 'mssql_data', 'esdata01', 'redisdata')

# S6: a single lower case label before .dev.internal, as the development certificate's wildcard covers one label.
$script:PlatformHostnamePattern = '^[a-z0-9]([a-z0-9-]*[a-z0-9])?\.dev\.internal$'

function Get-ComposeProjectArguments {
    # The arguments that make `docker compose` read the stack's project (P3): a platform stack's project reads the
    # services folder's .env as well as its own, and `--project-directory .` would load no services .env. Any other
    # role: `--project-directory .`, the current folder. Throws InvalidOperationException for a platform stack with no
    # SERVICES_FOLDER.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 2)][string]$ProjectName
    )

    if ((Get-StackRole -EnvValues $EnvValues) -cne 'platform') {
        return , [string[]]@('--project-directory', '.')
    }
    $servicesValue = ([string]$EnvValues['SERVICES_FOLDER']).Trim()
    if (-not $servicesValue) {
        throw [System.InvalidOperationException]::new('SERVICES_FOLDER is empty in .env: a platform stack needs the folder of its services stack.')
    }
    $servicesFolder = Resolve-ServicesFolder -Value $servicesValue -SolutionFolder $SolutionFolder
    $platformFolder = [System.IO.Path]::TrimEndingDirectorySeparator($PSCmdlet.GetUnresolvedProviderPathFromPSPath($SolutionFolder))
    , [string[]]@('-p', $ProjectName, '--project-directory', $servicesFolder, '--env-file', (Join-Path $servicesFolder '.env'), '--env-file', (Join-Path $platformFolder '.env'))
}

function Get-ServicesHealthProblems {
    # What keeps the servers a platform stack needs from serving, as one message each: not running (`ps` lists running
    # containers only), restarting or otherwise not 'running', unhealthy, or still starting. -Needs: vc-db, es, redis.
    # Run `docker compose ps` in the services folder, so it reads that stack's own .env. Throws InvalidOperationException
    # with Compose's message when Compose cannot list the containers.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][ValidateSet('vc-db', 'es', 'redis')][string[]]$Needs
    )

    Push-Location -LiteralPath $ServicesFolder
    try {
        $output = & docker compose ps --format json 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }
    if ($exitCode -ne 0) {
        $message = ConvertTo-NativeMessage @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) "exit code $exitCode"
        throw [System.InvalidOperationException]::new("'docker compose ps' in the services folder '$ServicesFolder' failed: $message")
    }
    $containers = ConvertFrom-ComposePsJson -Json ([string[]]@($output | Select-NativeStdout | ForEach-Object { [string]$_ }))

    $problems = foreach ($server in $Needs) {
        $container = $containers | Where-Object { $_.Service -ceq $server } | Select-Object -First 1
        if (-not $container) {
            "The services stack's $server is not running. Start the services stack: run ./start.ps1 in '$ServicesFolder'."
        }
        elseif ($container.State -cne 'running') {
            "The services stack's $server is $($container.State), not running. Start it: run ./start.ps1 in '$ServicesFolder', or see docker compose logs $server there."
        }
        elseif ($container.Health -cin 'unhealthy', 'starting') {
            "The services stack's $server is $($container.Health). Wait for it to be healthy, or see docker compose logs $server in '$ServicesFolder'."
        }
    }
    , [string[]]@($problems)
}

function Get-StandaloneServerLeftovers {
    # The names of the project's own server containers (any state: vc-db, es, es-setup, kibana, redis, found by the
    # Compose project label) and of the server volumes of the prefix, the leftovers of a standalone start (S18).
    # Containers first, as Docker lists them; then volumes. Throws InvalidOperationException with Docker's message when
    # Docker fails.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$VolumePrefix,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $output = & docker container ls --all --filter "label=com.docker.compose.project=$ProjectName" --format '{{json .}}' 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'docker container ls' failed: $(ConvertTo-NativeMessage @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) "exit code $LASTEXITCODE")")
    }
    $containerNames = foreach ($line in @($output | Select-NativeStdout | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
        $container = [string]$line | ConvertFrom-Json
        # Labels is one text, 'key=value,key=value'.
        $service = [regex]::Match([string]$container.Labels, '(^|,)com\.docker\.compose\.service=(?<service>[^,]+)').Groups['service'].Value
        if ($service -cin $script:StandaloneServerServices) {
            [string]$container.Names
        }
    }

    $output = & docker volume ls --quiet --filter "name=${VolumePrefix}_" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'docker volume ls' failed: $(ConvertTo-NativeMessage @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) "exit code $LASTEXITCODE")")
    }
    # Docker's name filter matches a part of the name: compare the whole name.
    $existingVolumes = @($output | Select-NativeStdout | ForEach-Object { "$_".Trim() })
    $volumeNames = $script:StandaloneServerVolumeSuffixes | ForEach-Object { "${VolumePrefix}_$_" } | Where-Object { $existingVolumes -ccontains $_ }

    , [string[]]@(@($containerNames) + @($volumeNames))
}

function Get-CertificateDnsNames {
    # The DNS names in a certificate's subject alternative names (none without that extension), read with the
    # framework's X509SubjectAlternativeNameExtension (.NET 7 and later). Throws CryptographicException for a damaged one.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate
    )

    $extension = $Certificate.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
    if (-not $extension) {
        return , [string[]]@()
    }
    , [string[]]@([System.Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension]::new($extension.RawData, $extension.Critical).EnumerateDnsNames())
}

function Test-CertificateCoversHostname {
    # True when the certificate lists the host name as a DNS name: equal, or matched by a '*.' wildcard, which covers
    # exactly one label. $false for a certificate with no subject alternative names, or a damaged one (S11).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate,
        [Parameter(Mandatory, Position = 1)][string]$Hostname
    )

    try {
        $dnsNames = Get-CertificateDnsNames -Certificate $Certificate
    }
    catch [System.Security.Cryptography.CryptographicException] {
        return $false
    }
    foreach ($name in $dnsNames) {
        if ($name -ieq $Hostname) {
            return $true
        }
        if ($name.StartsWith('*.', [System.StringComparison]::Ordinal)) {
            $suffix = $name.Substring(1)
            if ($Hostname.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $label = $Hostname.Substring(0, $Hostname.Length - $suffix.Length)
                if ($label -and -not $label.Contains('.')) {
                    return $true
                }
            }
        }
    }
    $false
}

function Test-DevCertificateCoversHostname {
    # True when the PEM certificate file lists the host name as a DNS name (Test-CertificateCoversHostname). $false for a
    # file that is missing or holds no certificate (S11).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$CertificatePath,
        [Parameter(Mandatory, Position = 1)][string]$Hostname
    )

    try {
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([System.IO.File]::ReadAllText($CertificatePath))
    }
    catch [System.IO.IOException], [System.UnauthorizedAccessException], [System.ArgumentException], [System.Security.Cryptography.CryptographicException] {
        return $false
    }
    Test-CertificateCoversHostname -Certificate $certificate -Hostname $Hostname
}

function Get-DevCertificateCoverageError {
    # S11: the message when the development certificate in <SolutionFolder>/backend/certs (the one Sync-DevCertificate just
    # exported, or the earlier export it kept when dotnet is missing) does not cover the platform's name; $null when it does.
    # Start checks it there, after the export: the private key never leaves the solution folder (https-certs.ps1).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 1)][string]$Hostname
    )

    $certificatePath = Join-Path (Join-Path (Join-Path $SolutionFolder 'backend') 'certs') $script:DevCertificateFileName
    if (Test-DevCertificateCoversHostname -CertificatePath $certificatePath -Hostname $Hostname) {
        return $null
    }
    "The development certificate of dotnet does not cover PLATFORM_HOSTNAME $Hostname, so callers would reject https://${Hostname}. The certificate needs a .NET SDK 10 or later. Run: dotnet dev-certs https --clean, then dotnet dev-certs https --trust."
}

function Test-HostnameLoopback {
    # True when the name resolves, and every address it resolves to is a loopback one (S11).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Hostname
    )

    try {
        $addresses = [System.Net.Dns]::GetHostAddresses($Hostname)
    }
    catch [System.Net.Sockets.SocketException] {
        return $false
    }
    $addresses.Count -gt 0 -and @($addresses | Where-Object { -not [System.Net.IPAddress]::IsLoopback($_) }).Count -eq 0
}

function Get-HostsLine {
    # The hosts-file line that points the names at this machine.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string[]]$Hostnames
    )

    "127.0.0.1 $($Hostnames -join ' ')"
}

function Get-ServicesStackOrProblem {
    # The services stack of a platform stack's SERVICES_FOLDER: [pscustomobject]@{ Folder; Info; Problem }. Info is
    # Get-ServicesStackInfo's (null when the folder is no services stack); Problem names the services .env when it can't
    # be read, for a STACK_ROLE or a COMPOSE_FILE that makes it throw.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder
    )

    $folder = Resolve-ServicesFolder -Value ([string]$EnvValues['SERVICES_FOLDER']) -SolutionFolder $SolutionFolder
    try {
        [pscustomobject]@{ Folder = $folder; Info = (Get-ServicesStackInfo -ServicesFolder $folder); Problem = $null }
    }
    catch [System.InvalidOperationException] {
        $problem = "The services stack's .env ($(Join-Path $folder '.env')) cannot be used: $($_.Exception.Message) Fix it there."
        [pscustomobject]@{ Folder = $folder; Info = $null; Problem = $problem }
    }
}

function Test-StackRoleValues {
    # The .env rules of the stack's role, as one message per problem, each naming its key and its fix.
    #   any:      STACK_ROLE is valid (Get-StackRole).
    #   platform: SERVICES_FOLDER is set, and its stack can be read and lists a database provider; PLATFORM_HOSTNAME,
    #             DB_NAME, SEARCH_SCOPE and REDIS_DATABASE have values the platform, Elasticsearch and Redis take; no key the
    #             services stack owns is present, even empty, as it would override the services value (P2). A services
    #             folder that is missing or no services stack is the stack check's message (Get-StackPreflightErrors).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder
    )

    try {
        $role = Get-StackRole -EnvValues $EnvValues
    }
    catch [System.InvalidOperationException] {
        return , [string[]]@($_.Exception.Message)
    }
    if ($role -cne 'platform') {
        return , [string[]]@()
    }

    $errors = [System.Collections.Generic.List[string]]::new()
    $valueOf = { param([string]$Key) ([string]$EnvValues[$Key]).Trim() }

    $servicesValue = & $valueOf 'SERVICES_FOLDER'
    if (-not $servicesValue) {
        $errors.Add('SERVICES_FOLDER is empty in .env. Set it to the folder of the services stack, absolute or relative to this folder.')
    }
    else {
        $services = Get-ServicesStackOrProblem -EnvValues $EnvValues -SolutionFolder $SolutionFolder
        if ($services.Problem) {
            $errors.Add($services.Problem)
        }
        # Task 3: a services stack with no provider has no list for the platform stack to follow.
        elseif ($services.Info -and -not $services.Info.Features.Provider) {
            $errors.Add("The services stack in '$($services.Folder)' lists no database in its COMPOSE_FILE, so a platform stack has none to follow. Add one of $(($script:DbProviders | ForEach-Object { Get-ComposeFileName "$_.yml" }) -join ', ') to COMPOSE_FILE in its .env.")
        }
    }

    $hostname = & $valueOf 'PLATFORM_HOSTNAME'
    if ($hostname -cnotmatch $script:PlatformHostnamePattern) {
        $errors.Add("PLATFORM_HOSTNAME in .env is '$hostname'; it must be one lower case label before .dev.internal (letters, digits and '-', not starting or ending with '-'), for example tenant.dev.internal. The development certificate's wildcard covers one label. Change it.")
    }
    $databaseName = & $valueOf 'DB_NAME'
    if ($databaseName -notmatch '^[A-Za-z0-9_]+$') {
        $errors.Add("DB_NAME in .env is '$databaseName'; it must be letters, digits and '_' (the database of this platform), for example VirtoCommerce_tenant. Change it: an empty one would name the standalone database.")
    }
    $searchScope = & $valueOf 'SEARCH_SCOPE'
    if ($searchScope -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
        $errors.Add("SEARCH_SCOPE in .env is '$searchScope'; it must start with a lower case letter or digit, then lower case letters, digits, '_' and '-' (Elasticsearch lowercases index names). Change it.")
    }
    $redisDatabase = & $valueOf 'REDIS_DATABASE'
    $index = 0
    if ($redisDatabase -and (-not [int]::TryParse($redisDatabase, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$index) -or $index -gt 15)) {
        $errors.Add("REDIS_DATABASE in .env is '$redisDatabase'; it must be a whole number from 0 to 15, or empty to take the lowest free one. Change it.")
    }

    $ownedKeys = Get-ServicesOwnedKeys
    foreach ($key in @($EnvValues.Keys | Where-Object { $ownedKeys -ccontains $_ })) {
        $errors.Add("$key in .env would override the services stack's value of the same name. Remove it from this .env: the services stack owns it.")
    }
    , $errors.ToArray()
}

function Get-ExtraCaErrors {
    # An EXTRA_CA_CERTS entry that is not an existing file (S13), a relative one against the solution folder.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder
    )

    $plan = Get-ExtraCaMountPlan -Value ([string]$EnvValues['EXTRA_CA_CERTS']) -BaseDirectory $SolutionFolder
    $errors = foreach ($mount in $plan) {
        if (-not (Test-Path -LiteralPath $mount.Source -PathType Leaf)) {
            "EXTRA_CA_CERTS in .env names '$($mount.Source)', which is not a file. Fix the path, or remove the entry."
        }
    }
    , [string[]]@($errors)
}

function Get-StandaloneLeftoverErrors {
    # S18: one message per server container or volume of a standalone start that the stack's folder still holds, or one
    # message when Docker cannot tell. The volume prefix is VOLUME_PREFIX, else the project name.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $volumePrefix = ([string]$EnvValues['VOLUME_PREFIX']).Trim()
    if (-not $volumePrefix) { $volumePrefix = $ProjectName }
    try {
        $leftovers = Get-StandaloneServerLeftovers -VolumePrefix $volumePrefix -ProjectName $ProjectName
    }
    catch [System.InvalidOperationException] {
        return , [string[]]@("Docker could not tell whether this folder holds servers from a standalone start. Fix the cause, then run again. $($_.Exception.Message)")
    }
    , [string[]]@($leftovers | ForEach-Object { "The folder holds $_ from a standalone start. Run ./remove.ps1 first, or use a fresh folder." })
}

function Get-ServicesRoleErrors {
    # S18 in a services stack (P17): its server volumes, or containers, from a standalone start while SERVICES_NETWORK_NAME
    # is empty in .env, as start reads it. Once start has written the key, they are its own.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    if (-not [string]::IsNullOrWhiteSpace([string]$EnvValues['SERVICES_NETWORK_NAME'])) {
        return , [string[]]@()
    }
    Get-StandaloneLeftoverErrors -EnvValues $EnvValues -ProjectName $ProjectName
}

function Get-PlatformRegistrationErrors {
    # S9 and P15 for a platform stack: its registration against the registry of the services folder. An empty
    # REDIS_DATABASE takes the lowest free index, as start will (P15). A stack that uses no Redis holds no index, so its
    # REDIS_DATABASE, and that of a registered stack that uses none, clashes with nothing.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 3)][string]$ProjectName,
        [Parameter(Mandatory, Position = 4)][pscustomobject]$ServicesInfo
    )

    try {
        $registration = New-StackRegistration -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $ProjectName
    }
    catch [System.InvalidOperationException] {
        return , [string[]]@($_.Exception.Message)
    }
    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $others = Get-StackRegistrations -ServicesFolder $ServicesInfo.Folder
    $freshOthers = @($others | Where-Object { -not $_.Stale -and $_.project -cne $ProjectName })

    if ($registration.usesRedis -and [string]::IsNullOrWhiteSpace([string]$EnvValues['REDIS_DATABASE'])) {
        $free = Get-FreeRedisDatabase -Registrations $others -ProjectName $ProjectName
        if ($null -eq $free) {
            $projects = ($freshOthers | Sort-Object -Property redisDatabase | ForEach-Object { $_.project }) -join ', '
            return , [string[]]@("All 16 Redis databases of the services stack are used by registered stacks: $projects. Remove one first.")
        }
        $registration.redisDatabase = $free
    }
    # A sentinel apart from every index and from the other sentinel: it equals nothing.
    if (-not $registration.usesRedis) {
        $registration.redisDatabase = -1
    }
    $comparable = foreach ($other in $others) {
        if (-not $other.usesRedis) {
            $copy = $other.PSObject.Copy()
            $copy.redisDatabase = -2
            $copy
        }
        else {
            $other
        }
    }

    $volumePrefix = ([string]$ServicesInfo.EnvTable['VOLUME_PREFIX']).Trim()
    if (-not $volumePrefix) { $volumePrefix = $ServicesInfo.ProjectName }
    $conflicts = Get-IsolationConflicts -Registration $registration -Others ([pscustomobject[]]@($comparable)) -ServicesVolumePrefix $volumePrefix
    , [string[]]@($conflicts)
}

function Get-PlatformRoleErrors {
    # A platform stack's checks, in the order of S11, S17, S9, S18 and the peer names; each one that needs the services
    # stack waits for it, so a missing one is reported once. -WithoutDocker leaves out what asks Docker.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 3)][string]$ProjectName,
        [switch]$WithoutDocker
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles
    $services = Get-ServicesStackOrProblem -EnvValues $EnvValues -SolutionFolder $SolutionFolder
    $info = $services.Info

    # 1. A services stack that was started has written its network name (P5).
    if ($services.Problem) {
        $errors.Add($services.Problem)
    }
    elseif (-not $info -or -not $info.NetworkName) {
        $errors.Add("The services folder '$($services.Folder)' is not a services stack, or it has not been started yet. Start it first: run ./start.ps1 in it (its .env needs STACK_ROLE=services).")
    }
    else {
        # 2. S17: the servers this stack uses are the ones the services stack runs.
        $needs = [System.Collections.Generic.List[string]]::new()
        $needs.Add('vc-db')
        $serverChecks = @(
            @{ Feature = 'Elasticsearch'; Service = 'es'; Switch = '-skipElasticsearch'; Name = 'Elasticsearch' }
            @{ Feature = 'Redis'; Service = 'redis'; Switch = '-skipRedis'; Name = 'Redis' }
        )
        foreach ($check in $serverChecks) {
            if (-not $features.($check.Feature)) {
                continue
            }
            if ($info.Features.($check.Feature)) {
                $needs.Add($check.Service)
            }
            else {
                $errors.Add("This stack uses $($check.Name), which the services stack in '$($info.Folder)' does not run. Pass $($check.Switch), or add $($check.Name) to the services stack.")
            }
        }
        # 3. The servers it uses are up and healthy.
        if (-not $WithoutDocker) {
            try {
                foreach ($problem in (Get-ServicesHealthProblems -ServicesFolder $info.Folder -Needs $needs.ToArray())) {
                    $errors.Add($problem)
                }
            }
            catch [System.InvalidOperationException] {
                $errors.Add("Docker could not tell whether the services stack is running. Fix the cause, then run again. $($_.Exception.Message)")
            }
        }
        # 4. S9, P15.
        foreach ($message in (Get-PlatformRegistrationErrors -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $ProjectName -ServicesInfo $info)) {
            $errors.Add($message)
        }
    }

    # 5. S18: no server of a standalone start in this folder.
    if (-not $WithoutDocker) {
        foreach ($message in (Get-StandaloneLeftoverErrors -EnvValues $EnvValues -ProjectName $ProjectName)) {
            $errors.Add($message)
        }
    }

    # 6. S11: the platform is not its own peer from source. (The certificate that covers its name is checked by start,
    # right after it exports the certificate: Get-DevCertificateCoverageError.)
    $hostname = ([string]$EnvValues['PLATFORM_HOSTNAME']).Trim()
    if (-not $hostname) { $hostname = (Get-IsolationDefaults -ProjectName $ProjectName)['PLATFORM_HOSTNAME'] }
    if ((Get-PeerHostnames -Value ([string]$EnvValues['PEER_PLATFORMS_FROM_SOURCE'])) -ccontains $hostname.ToLowerInvariant()) {
        $errors.Add("PEER_PLATFORMS_FROM_SOURCE in .env lists this stack's own name $hostname. Remove it: a platform reaches itself on its own port, not through the host.")
    }
    , $errors.ToArray()
}

function Get-StackPreflightErrors {
    # The checks of the stack's role, then of its CA files, as one message per problem, each naming its fix.
    #   services (S18, P17): no server of a standalone start in the folder while SERVICES_NETWORK_NAME is empty.
    #   platform (S9, S11, S17, S18, P15): the services stack is started, runs and keeps healthy the servers this stack
    #             uses; the isolation keys are its own; the folder holds no standalone server; the peer names.
    #   any:      the EXTRA_CA_CERTS files exist (S13).
    # -WithoutDocker leaves out the checks that ask Docker (a stack with no Docker answers none of them). -SolutionFolder
    # is the folder of $EnvValues, the stack's own .env table; -ProjectName its Compose project.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 3)][string]$ProjectName,
        [switch]$WithoutDocker
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    switch (Get-StackRole -EnvValues $EnvValues) {
        'services' {
            if (-not $WithoutDocker) {
                $errors.AddRange([string[]](Get-ServicesRoleErrors -EnvValues $EnvValues -ProjectName $ProjectName))
            }
        }
        'platform' {
            $errors.AddRange([string[]](Get-PlatformRoleErrors -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $ProjectName -WithoutDocker:$WithoutDocker))
        }
    }
    $errors.AddRange([string[]](Get-ExtraCaErrors -EnvValues $EnvValues -SolutionFolder $SolutionFolder))
    , $errors.ToArray()
}

function Get-StackPreflightWarnings {
    # What start prints without stopping (S11): a platform stack whose PLATFORM_HOSTNAME doesn't resolve to this machine
    # gets the hosts line to add. The same arguments as Get-StackPreflightErrors; the compose list isn't read yet.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    if ((Get-StackRole -EnvValues $EnvValues) -ceq 'platform') {
        $hostname = ([string]$EnvValues['PLATFORM_HOSTNAME']).Trim()
        if ($hostname -and -not (Test-HostnameLoopback -Hostname $hostname)) {
            $warnings.Add("$hostname does not resolve to this machine, so the browser and the platforms run from source cannot reach https://$hostname. Add this line to your hosts file: $(Get-HostsLine -Hostnames @($hostname))")
        }
    }
    , $warnings.ToArray()
}

function Get-RunningStackProjects {
    # S12: the registered platform stacks whose Compose project has running containers, by project name. A stale
    # registration (its folder is gone) is never asked about. Throws InvalidOperationException with Docker's message when
    # Docker cannot list the containers.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations
    )

    $running = foreach ($registration in $Registrations) {
        if ($registration.Stale) {
            continue
        }
        # Without --all: a stopped container is no running stack (stop is `down`, which removes them anyway).
        $output = & docker container ls --quiet --filter "label=com.docker.compose.project=$($registration.project)" 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw [System.InvalidOperationException]::new("'docker container ls' failed: $(ConvertTo-NativeMessage @($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }) "exit code $LASTEXITCODE")")
        }
        if (@($output | Select-NativeStdout | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
            [string]$registration.project
        }
    }
    , [string[]]@($running)
}

function Format-RunningStacks {
    # "<project> (<folder>)" for each running project, the folder from its registration: how stop and remove name the
    # stacks that run on a services stack. -Projects is what Get-RunningStackProjects returned.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$Projects
    )

    , [string[]]@(foreach ($project in $Projects) {
            $folder = ($Registrations | Where-Object { $_.project -ceq $project } | Select-Object -First 1).folder
            "$project ($folder)"
        })
}

function Get-PlatformPublicUrl {
    # The URL a caller of the platform uses, and the one start prints (S19). A platform stack: its name on PLATFORM_PORT,
    # https://<PLATFORM_HOSTNAME>:<port>, valid from the browser, from the platforms in Docker and from those run from
    # source. Any other stack: the Platform service URL on localhost. $null for a services stack, which has no platform.
    # $EnvValues is the merged table (Get-StackEnvTable).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles
    )

    # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
    $serviceUrls = Get-ServiceUrls -EnvValues $EnvValues -ComposeFiles $ComposeFiles
    $platformUrl = ($serviceUrls | Where-Object { $_.Name -ceq 'Platform' }).Url
    if (-not $platformUrl -or (Get-StackRole -EnvValues $EnvValues) -cne 'platform') {
        return $platformUrl
    }
    $scheme = if ((Get-ComposeFeatures -ComposeFiles $ComposeFiles).Https) { 'https' } else { 'http' }
    $hostname = Get-EnvSettingValue -EnvValues $EnvValues -Key 'PLATFORM_HOSTNAME' -Default 'localhost'
    $port = Get-EnvSettingValue -EnvValues $EnvValues -Key 'PLATFORM_PORT' -Default (Get-PortDefault 'PLATFORM_PORT')
    "${scheme}://${hostname}:$port"
}

function Get-StackComposeVersionError {
    # P18, Review Focus 6: stop and remove refuse in a services or platform folder on a Compose older than the minimum,
    # before any Compose call: such a Compose reads a platform folder as the services project. The message names the
    # version Compose reports ('not found' when it does not answer); $null for a standalone stack (STACK_ROLE empty),
    # which keeps working on an older Compose, and when the version is enough.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues
    )

    $role = Get-StackRole -EnvValues $EnvValues
    if (-not $role) {
        return $null
    }
    $version = Get-ComposeVersionOrEmpty
    if (Test-ComposeVersion $version) {
        return $null
    }
    $shown = if ($version) { $version } else { 'not found' }
    "Docker Compose $shown is too old for a $role stack: $($script:ComposeMinimumVersion) or later is required. An older Compose reads a platform stack's folder as the services stack's project, so a command here could act on the wrong stack. Update Docker Desktop, or install the Compose plugin v$($script:ComposeMinimumVersion)+ (https://docs.docker.com/compose/install/)."
}

function Get-StackProjectNameError {
    # Review Focus 5: a platform stack's .env without COMPOSE_PROJECT_NAME. Its first compose file is in the services folder,
    # so Compose would name the project after that folder, and `down` would stop the services stack. Stop and remove refuse.
    # $null for any other role, and for a platform stack that has the name.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues
    )

    if ((Get-StackRole -EnvValues $EnvValues) -cne 'platform' -or -not [string]::IsNullOrWhiteSpace([string]$EnvValues['COMPOSE_PROJECT_NAME'])) {
        return $null
    }
    'COMPOSE_PROJECT_NAME is empty in .env, so Compose would name this stack''s project after the services stack''s folder, and `down` would stop the services stack. Run ./start.ps1 in this folder first (it writes COMPOSE_PROJECT_NAME), or set it in .env.'
}

function Write-StaleRegistrationWarnings {
    # S10: one warning per stale registration (its folder is gone, or its file cannot be read), which stop and remove then
    # ignore. -Registrations is what Get-StackRegistrations returned.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations
    )

    foreach ($registration in $Registrations | Where-Object { $_.Stale }) {
        if ($registration.PSObject.Properties['Error']) {
            Write-Warning "Ignoring a stale stack registration: $($registration.Error)"
        }
        else {
            Write-Warning "Ignoring the stale registration of stack '$($registration.project)': its folder '$($registration.folder)' no longer exists."
        }
    }
}

function Select-StackIndexNames {
    # P8: the Elasticsearch indexes that belong to a stack's search scope, by exact name. Own aliases match
    # ^<scope>-[^-]+-(active|backup)$ and give the indexes they point to; their middle part is the stack's doc types. An
    # orphan (an index no alias points to) is the stack's only when it matches ^<scope>-(<own doc types>)(-[a-z0-9]{10})?$.
    # So another stack whose scope starts with '<scope>-' (tenant-2 next to tenant) is never touched, and neither is
    # an index of a doc type the scope never aliased. The scope is lowercased (Elasticsearch lowercases names) and escaped.
    # -Aliases is GET /_alias read as index name -> alias names; -IndexNames is GET /_cat/indices. The aliased indexes come
    # first, in name order, then the orphans in the order given; each is listed once.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Scope,
        [Parameter(Mandatory, Position = 1)][hashtable]$Aliases,
        [Parameter(Mandatory, Position = 2)][AllowEmptyCollection()][string[]]$IndexNames
    )

    $escapedScope = [regex]::Escape($Scope.ToLowerInvariant())
    $aliasPattern = "^$escapedScope-(?<type>[^-]+)-(active|backup)$"
    $docTypes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $selected = [System.Collections.Generic.List[string]]::new()

    $indexesOfAliases = [string[]]@($Aliases.Keys)
    [System.Array]::Sort($indexesOfAliases, [System.StringComparer]::Ordinal)
    foreach ($indexName in $indexesOfAliases) {
        foreach ($aliasName in @($Aliases[$indexName])) {
            $match = [regex]::Match([string]$aliasName, $aliasPattern)
            if ($match.Success) {
                $null = $docTypes.Add($match.Groups['type'].Value)
                if (-not $selected.Contains($indexName)) {
                    $selected.Add($indexName)
                }
            }
        }
    }

    if ($docTypes.Count -gt 0) {
        $typeAlternatives = ($docTypes | ForEach-Object { [regex]::Escape($_) }) -join '|'
        $orphanPattern = "^$escapedScope-($typeAlternatives)(-[a-z0-9]{10})?$"
        foreach ($indexName in $IndexNames) {
            if ($indexName -cmatch $orphanPattern -and -not $selected.Contains($indexName)) {
                $selected.Add($indexName)
            }
        }
    }
    , $selected.ToArray()
}

function Remove-StackSearchIndexes {
    # S12: deletes the indexes of a search scope from the services stack's Elasticsearch, by exact name, one by one (never
    # a wildcard: `action.destructive_requires_name`). -EnvValues is the services stack's .env table: ES_PORT,
    # ELASTIC_PASSWORD (both required, never defaulted: another service may listen on the standard port) and its
    # COMPOSE_FILE, which says whether Elasticsearch answers https. Reads the aliases and the indexes (GET /_alias, GET
    # /_cat/indices), selects them (Select-StackIndexNames), then deletes. An index that is already gone counts as deleted.
    # Returns $null on success, else the reason, after trying every index.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$Scope
    )

    foreach ($key in 'ES_PORT', 'ELASTIC_PASSWORD') {
        if ([string]::IsNullOrWhiteSpace([string]$EnvValues[$key])) {
            return "$key is empty in the services stack's .env, so the search indexes of '$Scope' cannot be reached."
        }
    }
    $separator = if ([string]::IsNullOrEmpty([string]$EnvValues['COMPOSE_PATH_SEPARATOR'])) { ';' } else { [string]$EnvValues['COMPOSE_PATH_SEPARATOR'] }
    $isHttps = (Get-ComposeFileList ([string]$EnvValues['COMPOSE_FILE']) $separator) -ccontains (Get-ComposeFileName 'https.yml')
    $baseUri = "$(if ($isHttps) { 'https' } else { 'http' })://localhost:$(([string]$EnvValues['ES_PORT']).Trim())"
    $credential = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("elastic:$($EnvValues['ELASTIC_PASSWORD'])"))
    $headers = @{ Authorization = "Basic $credential" }
    $getMessage = { param($ErrorRecord) if ($ErrorRecord.ErrorDetails.Message) { $ErrorRecord.ErrorDetails.Message } else { $ErrorRecord.Exception.Message } }

    try {
        $aliasResponse = Invoke-RestMethod -Uri "$baseUri/_alias" -Method Get -Headers $headers -SkipCertificateCheck -TimeoutSec 30
        $indexResponse = Invoke-RestMethod -Uri "$baseUri/_cat/indices?format=json&h=index" -Method Get -Headers $headers -SkipCertificateCheck -TimeoutSec 30
    }
    catch [System.Net.Http.HttpRequestException], [System.Threading.Tasks.TaskCanceledException] {
        return "Elasticsearch at $baseUri did not list the indexes: $(& $getMessage $_)"
    }
    $aliases = @{}
    foreach ($index in $aliasResponse.PSObject.Properties) {
        $aliases[$index.Name] = [string[]]@($index.Value.aliases.PSObject.Properties | ForEach-Object { $_.Name })
    }
    $indexNames = [string[]]@($indexResponse | ForEach-Object { [string]$_.index })

    $failures = foreach ($name in (Select-StackIndexNames -Scope $Scope -Aliases $aliases -IndexNames $indexNames)) {
        try {
            $null = Invoke-RestMethod -Uri "$baseUri/$([System.Uri]::EscapeDataString($name))" -Method Delete -Headers $headers -SkipCertificateCheck -TimeoutSec 30
        }
        catch [System.Net.Http.HttpRequestException], [System.Threading.Tasks.TaskCanceledException] {
            if ($_.Exception.StatusCode -ne [System.Net.HttpStatusCode]::NotFound) {
                "index ${name}: $(& $getMessage $_)"
            }
        }
    }
    if ($failures) { @($failures) -join '; ' }
}

function Remove-StackDatabase {
    # S12: drops a platform stack's database from the services stack's database server: `docker compose exec -T vc-db sh -c
    # '<command>'` in the services folder, so the command reads the superuser password from the container's own
    # environment and none passes through here. Open connections are cut (FORCE, SINGLE_USER ... ROLLBACK IMMEDIATE); a
    # database that is already gone is no failure. -DbName is letters, digits and '_', since it goes into the command:
    # throws ArgumentException otherwise. Returns $null on success, else Docker's reason.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][ValidateSet('postgres', 'mysql', 'sqlserver')][string]$Provider,
        [Parameter(Mandatory, Position = 2)][AllowEmptyString()][string]$DbName
    )

    if ($DbName -cnotmatch '^[A-Za-z0-9_]+$') {
        throw [System.ArgumentException]::new("'$DbName' is not a database name (letters, digits and '_').", 'DbName')
    }
    $template = switch ($Provider) {
        'postgres' { 'psql -U postgres -c ''DROP DATABASE IF EXISTS "<db>" WITH (FORCE)''' }
        'mysql' { 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e ''DROP DATABASE IF EXISTS `<db>`''' }
        'sqlserver' { '/opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -b -Q "IF DB_ID(''<db>'') IS NOT NULL BEGIN ALTER DATABASE [<db>] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [<db>] END"' }
    }

    Push-Location -LiteralPath $ServicesFolder
    try {
        $output = & docker compose exec -T vc-db sh -c $template.Replace('<db>', $DbName) 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }
    if ($exitCode -eq 0) {
        return $null
    }
    ConvertTo-NativeMessage $output "'docker compose exec' failed with exit code $exitCode"
}
