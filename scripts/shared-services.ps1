# Preflight for the stack roles (S9, S11, S17, S18, P3, P15): the .env rules of a platform stack, the checks of a services
# stack and of a platform stack, and the helpers they ask Docker, the certificate and the resolver with. Also what start
# and stop of a stack role ask: the certificate check of start, the stop guards, the platform's public URL.
#
# Loaded after preflight.ps1; Invoke-Preflight calls Get-StackPreflightErrors and Get-ComposeProjectArguments. An
# $EnvValues parameter here is the stack's own .env table (what start reads), not the merged table Compose sees, unless
# its function says otherwise: Get-PlatformPublicUrl takes the merged table, and Remove-StackSearchIndexes the services
# stack's.

# The services of a standalone stack's own servers (S18), and the suffixes of their data volumes.
$script:StandaloneServerServices = @('vc-db', 'es', 'es-setup', 'kibana', 'redis', 'mailpit')
$script:StandaloneServerVolumeSuffixes = @('postgres_data', 'mysql_data', 'mssql_data', 'esdata01', 'redisdata', 'mailpitdata')

# S17: the servers a platform stack may use besides the database: the feature, its service in the services stack, and the
# switch that leaves it out.
$script:SharedServerChecks = @(
    @{ Feature = 'Elasticsearch'; Service = 'es'; Switch = '-skipElasticsearch' }
    @{ Feature = 'Redis'; Service = 'redis'; Switch = '-skipRedis' }
    @{ Feature = 'Mailpit'; Service = 'mailpit'; Switch = '-skipMailpit' }
)

# S6: a single lower case label before .dev.internal, as the development certificate's wildcard covers one label. A DNS
# label holds at most 63 characters (the resolver refuses a longer one).
$script:PlatformHostnamePattern = '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.dev\.internal$'

# A platform stack's DB_NAME: letters, digits and '_'. Start checks it (Test-StackRoleValues), and remove before it drops
# the database, whose name goes into the drop command (Remove-StackDatabase).
$script:DatabaseNamePattern = '^[A-Za-z0-9_]+$'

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

function Get-StackComposeEnvironment {
    # The process environment for a Compose call that reads a .env which start has not written yet: `ps` in the preflight, and
    # `down`. The links of a platform stack require its isolation keys, but .env may hold them empty: start fills their
    # defaults in memory (P11), and writes REDIS_DATABASE only with the registration (P15). -EnvValues is the stack's own
    # table: an empty key gets the project's default, and REDIS_DATABASE 0, which neither call uses. Empty for the other roles.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder
    )

    if ((Get-StackRole -EnvValues $EnvValues) -cne 'platform') {
        return @{}
    }
    $projectName = Get-ProjectNameValue -EnvValues $EnvValues -SolutionFolder $SolutionFolder
    $redisDatabase = ([string]$EnvValues['REDIS_DATABASE']).Trim()
    $environment = @{ REDIS_DATABASE = if ($redisDatabase) { $redisDatabase } else { '0' } }
    foreach ($key in 'DB_NAME', 'SEARCH_SCOPE', 'REDIS_CHANNEL', 'PLATFORM_HOSTNAME') {
        $environment[$key] = Get-IsolationValue -EnvValues $EnvValues -ProjectName $projectName -Key $key
    }
    $environment
}

function Get-ServicesContainers {
    # The running containers of the services stack, as `docker compose ps` in its folder lists them, so it reads that stack's
    # own .env. Throws InvalidOperationException with Compose's message when Compose cannot list them.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder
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
        $message = ConvertTo-NativeMessage @($output | Select-NativeStderr) "exit code $exitCode"
        throw [System.InvalidOperationException]::new("'docker compose ps' in the services folder '$ServicesFolder' failed: $message")
    }
    ConvertFrom-ComposePsJson -Json ([string[]]@($output | Select-NativeStdout | ForEach-Object { [string]$_ }))
}

function Get-PlatformServerNeeds {
    # The servers a platform stack uses, as services of the services stack: vc-db, and those of its -Features
    # (Get-ComposeFeatures).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Features
    )

    'vc-db'
    foreach ($check in $script:SharedServerChecks) {
        if ($Features.($check.Feature)) {
            $check.Service
        }
    }
}

function Wait-StartingServers {
    # Waits while Docker still checks a needed server that has just started. There is no time limit here: Docker ends
    # "starting" itself, with healthy, or with unhealthy after the health check's own retries. Only a restart sets a server
    # back to starting, so the wait ends when one has restarted three times meanwhile. It also ends, or does not begin, when
    # Docker does not answer or another needed server is down or unhealthy. The preflight then reports what is wrong.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][string[]]$Needs
    )

    $isAnnounced = $false
    $firstRestartCounts = @{}
    while ($true) {
        try {
            $containers = Get-ServicesContainers -ServicesFolder $ServicesFolder
        }
        catch [System.InvalidOperationException], [System.Management.Automation.CommandNotFoundException], [System.Management.Automation.ApplicationFailedException] {
            return
        }
        $needed = @($containers | Where-Object { $_.Service -cin $Needs })
        $starting = @($needed | Where-Object { $_.Health -ceq 'starting' })
        if ($starting.Count -eq 0 -or $needed.Count -lt $Needs.Count -or $needed.Health -ccontains 'unhealthy') {
            return
        }
        foreach ($container in $starting | Where-Object { $_.ID }) {
            $restartCount = (Get-ContainerState $container.ID).RestartCount
            if ($null -eq $restartCount) {
                continue
            }
            if (-not $firstRestartCounts.ContainsKey($container.ID)) {
                $firstRestartCounts[$container.ID] = $restartCount
            }
            elseif ($restartCount -ge $firstRestartCounts[$container.ID] + 3) {
                return
            }
        }
        if (-not $isAnnounced) {
            Write-OutputStep "The services stack in '$ServicesFolder' is still starting ($($starting.Service -join ', ')). Waiting until Docker has checked it."
            $isAnnounced = $true
        }
        Start-Sleep -Seconds 3
    }
}

function Get-ServicesHealthProblems {
    # What keeps the servers a platform stack needs from serving, as one message each: not running (`ps` lists running
    # containers only), restarting or otherwise not 'running', unhealthy, or still starting (start waits for that first:
    # Wait-StartingServers). -Needs: vc-db, es, redis, mailpit. Throws like Get-ServicesContainers.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][ValidateSet('vc-db', 'es', 'redis', 'mailpit')][string[]]$Needs
    )

    $containers = Get-ServicesContainers -ServicesFolder $ServicesFolder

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
    # The leftovers of a standalone start (S18): [pscustomobject]@{ Containers; Volumes }. Containers are the names of the
    # project's own server containers (any state: $script:StandaloneServerServices, found by the Compose project label),
    # as Docker lists them; Volumes the names of the server volumes of the prefix. Throws InvalidOperationException with
    # Docker's message when Docker fails.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$VolumePrefix,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $output = & docker container ls --all --filter "label=com.docker.compose.project=$ProjectName" --format '{{json .}}' 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'docker container ls' failed: $(ConvertTo-NativeMessage @($output | Select-NativeStderr) "exit code $LASTEXITCODE")")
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
        throw [System.InvalidOperationException]::new("'docker volume ls' failed: $(ConvertTo-NativeMessage @($output | Select-NativeStderr) "exit code $LASTEXITCODE")")
    }
    # Docker's name filter matches a part of the name: compare the whole name.
    $existingVolumes = @($output | Select-NativeStdout | ForEach-Object { "$_".Trim() })
    $volumeNames = $script:StandaloneServerVolumeSuffixes | ForEach-Object { "${VolumePrefix}_$_" } | Where-Object { $existingVolumes -ccontains $_ }

    [pscustomobject]@{ Containers = [string[]]@($containerNames); Volumes = [string[]]@($volumeNames) }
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
    # file that is missing or holds no certificate (S11). A file that is there but cannot be read (permissions, a lock)
    # throws InvalidOperationException naming it: renewing the certificate would not help.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$CertificatePath,
        [Parameter(Mandatory, Position = 1)][string]$Hostname
    )

    try {
        $certificate = [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem([System.IO.File]::ReadAllText($CertificatePath))
    }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException], [System.ArgumentException], [System.Security.Cryptography.CryptographicException] {
        return $false
    }
    catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        throw [System.InvalidOperationException]::new("The development certificate '$CertificatePath' cannot be read: $($_.Exception.Message) Check that it is readable, then run start again.", $_.Exception)
    }
    Test-CertificateCoversHostname -Certificate $certificate -Hostname $Hostname
}

function Get-DevCertificateCoverageError {
    # S11: the message when the development certificate in <SolutionFolder>/backend/certs (the one Sync-DevCertificate just
    # exported, or the earlier export it kept when dotnet is missing) does not cover the platform's name; $null when it does.
    # Start checks it there, right after the export and before any copy: the export stages beside it, never in a shared
    # temp folder (https-certs.ps1).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 1)][string]$Hostname
    )

    $certificatePath = Join-Path (Get-DevCertificateFolder -SolutionFolder $SolutionFolder) $script:DevCertificateFileName
    if (Test-DevCertificateCoversHostname -CertificatePath $certificatePath -Hostname $Hostname) {
        return $null
    }
    "The development certificate of dotnet does not cover PLATFORM_HOSTNAME $Hostname, so callers would reject https://${Hostname}. The certificate needs a .NET SDK 10 or later. Run: dotnet dev-certs https --clean, then dotnet dev-certs https --trust."
}

function Test-HostnameLoopback {
    # True when the name resolves, and every address it resolves to is a loopback one (S11). A name the resolver refuses
    # (ArgumentException: too long, say) resolves to nothing.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Hostname
    )

    try {
        $addresses = [System.Net.Dns]::GetHostAddresses($Hostname)
    }
    catch [System.Net.Sockets.SocketException], [System.ArgumentException] {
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
    # The services stack of a platform stack's SERVICES_FOLDER: [pscustomobject]@{ Folder; State; Info; Problem }. Info is
    # Get-ServicesStackInfo's (null when the folder is no services stack); Problem is its message, naming the services
    # .env, when that .env can't be read or used. State (exactly one):
    #   Problem:     the services .env can't be read or used.
    #   Missing:     the folder does not exist.
    #   NotServices: the folder exists, but holds no .env with STACK_ROLE=services.
    #   Ready:       Info is set.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder
    )

    $folder = Resolve-ServicesFolder -Value ([string]$EnvValues['SERVICES_FOLDER']) -SolutionFolder $SolutionFolder
    try {
        $info = Get-ServicesStackInfo -ServicesFolder $folder
    }
    catch [System.InvalidOperationException] {
        return [pscustomobject]@{ Folder = $folder; State = 'Problem'; Info = $null; Problem = $_.Exception.Message }
    }
    $state = if ($info) { 'Ready' } elseif (Test-Path -LiteralPath $folder -PathType Container) { 'NotServices' } else { 'Missing' }
    [pscustomobject]@{ Folder = $folder; State = $state; Info = $info; Problem = $null }
}

function Test-StackRoleValues {
    # The .env rules of the stack's role, as one message per problem, each naming its key and its fix.
    #   any:      STACK_ROLE is valid (Get-StackRole).
    #   platform: SERVICES_FOLDER is set, and its stack can be read and lists a database provider; PLATFORM_HOSTNAME,
    #             DB_NAME, SEARCH_SCOPE and REDIS_DATABASE have values the platform, Elasticsearch and Redis take, and
    #             PLATFORM_PORT one the registry reads back (whatever the platform mode); no key the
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
        # A services stack with no provider has no list for the platform stack to follow (P16): it counts as not answering.
        elseif ($services.Info -and -not $services.Info.Features.Provider) {
            $errors.Add("The services stack in '$($services.Folder)' lists no database in its COMPOSE_FILE, so a platform stack has none to follow. Add one of $(($script:DbProviders | ForEach-Object { Get-ComposeFileName "$_.yml" }) -join ', ') to COMPOSE_FILE in its .env.")
        }
    }

    $hostname = & $valueOf 'PLATFORM_HOSTNAME'
    if ($hostname -cnotmatch $script:PlatformHostnamePattern) {
        $errors.Add("PLATFORM_HOSTNAME in .env is '$hostname'; it must be one lower case label before .dev.internal (letters, digits and '-', not starting or ending with '-', at most 63 characters), for example tenant.dev.internal. The development certificate's wildcard covers one label. Change it.")
    }
    $databaseName = & $valueOf 'DB_NAME'
    if ($databaseName -cnotmatch $script:DatabaseNamePattern) {
        $errors.Add("DB_NAME in .env is '$databaseName'; it must be letters, digits and '_' (the database of this platform), for example VirtoCommerce_tenant. Change it: an empty one would name the standalone database.")
    }
    $searchScope = & $valueOf 'SEARCH_SCOPE'
    if ($searchScope -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
        $errors.Add("SEARCH_SCOPE in .env is '$searchScope'; it must start with a lower case letter or digit, then lower case letters, digits, '_' and '-' (Elasticsearch lowercases index names). Change it.")
    }
    # The registration's ranges (Test-RegistrationNumberText): a value outside them would make this stack's registration
    # unreadable to every other stack.
    $redisDatabase = & $valueOf 'REDIS_DATABASE'
    $redisRange = $script:RegistrationNumberRanges['redisDatabase']
    if ($redisDatabase -and -not (Test-RegistrationNumberText 'redisDatabase' $redisDatabase)) {
        $errors.Add("REDIS_DATABASE in .env is '$redisDatabase'; it must be a whole number from $($redisRange.Minimum) to $($redisRange.Maximum), or empty to take the lowest free one. Change it.")
    }
    # In every platform mode: a skipped platform's port is registered too.
    $platformPort = & $valueOf 'PLATFORM_PORT'
    $portRange = $script:RegistrationNumberRanges['platformPort']
    if (-not (Test-RegistrationNumberText 'platformPort' $platformPort)) {
        $errors.Add("PLATFORM_PORT in .env is '$platformPort'; it must be a whole number from $($portRange.Minimum) to $($portRange.Maximum): the port of this stack's platform, which the stack registry records even when SKIP_PLATFORM=true. Change it.")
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
    # message when Docker cannot tell. The volume prefix is VOLUME_PREFIX, else the project name. A services stack's
    # remove lists the server volumes, so it is the fix there. A platform stack's never does, so its message names the
    # docker command that removes each one; a leftover container is one the platform's files don't define, which its
    # `down --remove-orphans` would take too, so its message names only `docker rm -f`.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $volumePrefix = Get-VolumePrefixValue -EnvValues $EnvValues -ProjectName $ProjectName
    try {
        $leftovers = Get-StandaloneServerLeftovers -VolumePrefix $volumePrefix -ProjectName $ProjectName
    }
    catch [System.InvalidOperationException] {
        return , [string[]]@("Docker could not tell whether this folder holds servers from a standalone start. Fix the cause, then run again. $($_.Exception.Message)")
    }
    if ((Get-StackRole -EnvValues $EnvValues) -cne 'platform') {
        return , [string[]]@(@($leftovers.Containers) + @($leftovers.Volumes) | ForEach-Object { "The folder holds $_ from a standalone start. Run ./remove.ps1 first, or use a fresh folder." })
    }
    , [string[]]@(
        foreach ($container in $leftovers.Containers) { "The folder holds $container from a standalone start. Remove it (docker rm -f $container), or use a fresh folder." }
        foreach ($volume in $leftovers.Volumes) { "The folder holds $volume from a standalone start, which ./remove.ps1 does not remove in a platform stack. Remove it (docker volume rm $volume; its data goes with it), or use a fresh folder." }
    )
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
    # REDIS_DATABASE, and that of a registered stack that uses none, clashes with nothing (Get-IsolationConflicts). A
    # registration of another stack that can't be read may hold any of these values: while one exists, each is named and
    # nothing else is checked, so no Redis index is picked either. The stack's own one is written again by start.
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
    $unreadable = Get-UnreadableRegistrations -Registrations $others -ExceptProject $ProjectName
    if ($unreadable.Count -gt 0) {
        return , [string[]]@($unreadable | ForEach-Object { "A stack registration cannot be read, so this stack's DB_NAME, SEARCH_SCOPE, REDIS_CHANNEL, REDIS_DATABASE, PLATFORM_HOSTNAME, ports and VOLUME_PREFIX cannot be checked against it: $($_.Error) Fix or delete the file, then run start again." })
    }

    if ($registration.usesRedis -and [string]::IsNullOrWhiteSpace([string]$EnvValues['REDIS_DATABASE'])) {
        $free = Get-FreeRedisDatabase -Registrations $others -ProjectName $ProjectName
        if ($null -eq $free) {
            # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
            $liveOthers = Get-LiveRegistrations -Registrations $others -ExceptProject $ProjectName
            $redisHolders = @($liveOthers | Where-Object { $_.usesRedis })
            $projects = ($redisHolders | Sort-Object -Property redisDatabase | ForEach-Object { $_.project }) -join ', '
            return , [string[]]@("All 16 Redis databases of the services stack are used by registered stacks: $projects. Remove one first.")
        }
        $registration.redisDatabase = $free
    }

    $volumePrefix = Get-VolumePrefixValue -EnvValues $ServicesInfo.EnvTable -ProjectName $ServicesInfo.ProjectName
    $conflicts = Get-IsolationConflicts -Registration $registration -Others $others -ServicesVolumePrefix $volumePrefix
    , [string[]]@($conflicts)
}

function Get-PlatformRoleErrors {
    # A platform stack's checks, in the order of S11, S17, S9, S18 and the peer names (S8); each one that needs the services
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

    # 1. The folder exists, is a services stack, and was started: it has written its network name (P5).
    if ($services.State -ceq 'Problem') {
        $errors.Add($services.Problem)
    }
    elseif ($services.State -ceq 'Missing') {
        $errors.Add("The services folder '$($services.Folder)' (SERVICES_FOLDER in .env) does not exist. Fix SERVICES_FOLDER: the folder of the services stack, absolute or relative to this folder.")
    }
    elseif ($services.State -ceq 'NotServices') {
        $errors.Add("The folder '$($services.Folder)' (SERVICES_FOLDER in .env) is not a services stack: it has no .env with STACK_ROLE=services. Set SERVICES_FOLDER to the folder of the services stack.")
    }
    elseif (-not $info.NetworkName) {
        $errors.Add("The services stack in '$($services.Folder)' has not been started yet. Start it first: run ./start.ps1 in it.")
    }
    else {
        # 2. S17: the servers this stack uses are the ones the services stack runs.
        $needs = [System.Collections.Generic.List[string]]::new()
        $needs.Add('vc-db')
        foreach ($check in $script:SharedServerChecks) {
            if (-not $features.($check.Feature)) {
                continue
            }
            if ($info.Features.($check.Feature)) {
                $needs.Add($check.Service)
            }
            else {
                $errors.Add("This stack uses $($check.Feature), which the services stack in '$($info.Folder)' does not run. Pass $($check.Switch), or add $($check.Feature) to the services stack.")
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

    # 6. S8 (DESIGN Amendments 2026-11-25, user confirmed): the platform is not its own peer from source. The certificate
    # that covers its name (S11) is checked by start, right after it exports it: Get-DevCertificateCoverageError.
    $hostname = Get-IsolationValue -EnvValues $EnvValues -ProjectName $ProjectName -Key 'PLATFORM_HOSTNAME'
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
    # What start prints without stopping (S11): [pscustomobject]@{ Messages; UnresolvedHostname }. A platform stack whose
    # PLATFORM_HOSTNAME doesn't resolve to this machine gets a message with the hosts line to add, and that name as
    # UnresolvedHostname ($null otherwise), which start's closing hosts line names again. $EnvValues is the stack's own
    # .env table, as for Get-StackPreflightErrors.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues
    )

    $messages = [System.Collections.Generic.List[string]]::new()
    $unresolved = $null
    if ((Get-StackRole -EnvValues $EnvValues) -ceq 'platform') {
        $hostname = ([string]$EnvValues['PLATFORM_HOSTNAME']).Trim()
        if ($hostname -and -not (Test-HostnameLoopback -Hostname $hostname)) {
            $messages.Add("$hostname does not resolve to this machine, so the browser and the platforms run from source cannot reach https://$hostname. Add this line to your hosts file: $(Get-HostsLine -Hostnames @($hostname))")
            $unresolved = $hostname
        }
    }
    [pscustomobject]@{ Messages = $messages.ToArray(); UnresolvedHostname = $unresolved }
}

function Get-RunningStackProjects {
    # S12: the Live registered platform stacks (Get-LiveRegistrations) whose Compose project has running containers, by
    # project name, in the order of the registrations; with no Live one, Docker is not called. The callers refuse an
    # unreadable registration first (Get-UnreadableRegistrationsError). Throws InvalidOperationException, with Docker's
    # message and the next step, when Docker cannot list the containers.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations
    )

    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $live = Get-LiveRegistrations -Registrations $Registrations
    if ($live.Count -eq 0) {
        return , [string[]]@()
    }
    # One call for every project: the project of each running container. Without --all: a stopped container is no running
    # stack (stop is `down`, which removes them anyway).
    $output = & docker container ls --filter 'label=com.docker.compose.project' --format '{{.Label "com.docker.compose.project"}}' 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("Docker could not list the running stacks ('docker container ls' failed: $(ConvertTo-NativeMessage @($output | Select-NativeStderr) "exit code $LASTEXITCODE")). Start Docker and run again, or pass -ignoreStacks to skip the check.")
    }
    $runningProjects = [System.Collections.Generic.HashSet[string]]::new(
        [string[]]@($output | Select-NativeStdout | ForEach-Object { "$_".Trim() } | Where-Object { $_ }), [System.StringComparer]::Ordinal)
    , [string[]]@($live | Where-Object { $runningProjects.Contains([string]$_.project) } | ForEach-Object { [string]$_.project })
}

function Format-StackRegistration {
    # "<project> (<folder>)": how stop and remove name a registered stack.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Project,
        [Parameter(Position = 1)][string]$Folder
    )

    "$Project ($Folder)"
}

function Format-RunningStacks {
    # Format-StackRegistration for each running project, the folder from its registration: how stop and remove name the
    # stacks that run on a services stack. -Projects is what Get-RunningStackProjects returned.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$Projects
    )

    , [string[]]@(foreach ($project in $Projects) {
            $folder = ($Registrations | Where-Object { $_.project -ceq $project } | Select-Object -First 1).folder
            Format-StackRegistration -Project $project -Folder $folder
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
    # P18: stop and remove refuse in a services or platform folder on a Compose older than the minimum,
    # before any Compose call: such a Compose reads a platform folder as the services project. The message names the
    # version Compose reports; when Compose does not answer, it is the missing-Compose message with Compose's reason.
    # $null for a standalone stack (STACK_ROLE empty), which keeps working on an older Compose, and when the version is
    # enough.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues
    )

    $role = Get-StackRole -EnvValues $EnvValues
    if (-not $role) {
        return $null
    }
    $probe = Get-ComposeVersionResult
    if ($probe.Error) {
        return "$(Get-ComposeMissingMessage) Docker says: $($probe.Error)"
    }
    if (Test-ComposeVersion $probe.Version) {
        return $null
    }
    Get-ComposeTooOldMessage -Version $probe.Version -Role $role
}

function Get-StackProjectNameError {
    # A platform stack's .env without COMPOSE_PROJECT_NAME. Its first compose file is in the services folder,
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

function Get-StackGuardError {
    # The guards stop and remove run before any Compose call: Get-StackComposeVersionError, then Get-StackProjectNameError,
    # which is asked only when the first is $null. $null when both pass.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues
    )

    $versionError = Get-StackComposeVersionError -EnvValues $EnvValues
    if ($versionError) {
        return $versionError
    }
    Get-StackProjectNameError -EnvValues $EnvValues
}

function Write-StaleRegistrationWarnings {
    # S10: one warning per stale registration (State Stale: its folder is gone), which start, stop and remove then
    # ignore. An unreadable one is no stale one: each caller refuses it unless -ignoreStacks overrides the guard
    # (Get-UnreadableRegistrationsError; Get-PlatformRegistrationErrors in start's preflight, which nothing overrides).
    # -Registrations is what Get-StackRegistrations returned; -ExceptProject leaves out that project's own, which its
    # start writes again.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [string]$ExceptProject
    )

    foreach ($registration in $Registrations | Where-Object { $_.State -ceq 'Stale' -and (-not $ExceptProject -or $_.project -cne $ExceptProject) }) {
        Write-Warning "Ignoring the stale registration of stack '$($registration.project)': its folder '$($registration.folder)' no longer exists."
    }
}

function Get-UnreadableRegistrationsError {
    # S10, S12: why stop and remove refuse while a registration file can't be read, naming each file; $null when every
    # registration reads. -Consequence says what the stacks they register may do ("so <Consequence>: <files>"),
    # -Alternative the command to run instead ("or run <Alternative>."). -ExceptProject leaves out that project's own
    # registration (Get-UnreadableRegistrations).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory)][string]$Consequence,
        [Parameter(Mandatory)][string]$Alternative,
        [string]$ExceptProject
    )

    $unreadable = Get-UnreadableRegistrations -Registrations $Registrations -ExceptProject $ExceptProject
    if ($unreadable.Count -eq 0) {
        return $null
    }
    "These stack registrations cannot be read, so ${Consequence}: $(($unreadable | ForEach-Object { $_.Error }) -join ' ') Fix or delete each file, or run $Alternative."
}

function Get-RegisteredStacksGuardError {
    # S10, S12: why stop or remove of a services stack refuses while platform stacks use its servers; $null when it may go
    # on. It warns first about each stale registration (Write-StaleRegistrationWarnings); with -IgnoreStacks that is all.
    # Then it refuses while a registration can't be read (Get-UnreadableRegistrationsError; -Override is the command that
    # goes ahead anyway), and by -Check: Running, while a Live stack runs (Get-RunningStackProjects) or Docker cannot tell;
    # Registered, while a Live stack is registered at all. -NothingDone ('Nothing was stopped.') opens the refusals that
    # come before the check's answer; -Consequence follows the stacks the check names.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory)][ValidateSet('Running', 'Registered')][string]$Check,
        [Parameter(Mandatory)][string]$Override,
        [Parameter(Mandatory)][string]$NothingDone,
        [Parameter(Mandatory)][string]$Consequence,
        [switch]$IgnoreStacks
    )

    Write-StaleRegistrationWarnings -Registrations $Registrations
    if ($IgnoreStacks) {
        return $null
    }
    # One that can't be read is no stale one: its stack may run on these servers and keep its database there.
    $unreadableError = Get-UnreadableRegistrationsError -Registrations $Registrations -Consequence 'the stacks they register may still use this services stack' -Alternative "$Override to go ahead anyway"
    if ($unreadableError) {
        return "$NothingDone $unreadableError"
    }
    if ($Check -ceq 'Registered') {
        # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
        $live = Get-LiveRegistrations -Registrations $Registrations
        if ($live.Count -eq 0) {
            return $null
        }
        $registeredStacks = @($live | ForEach-Object { Format-StackRegistration -Project $_.project -Folder $_.folder })
        return "Platform stacks are registered on this services stack: $($registeredStacks -join ', '). $Consequence"
    }
    try {
        $runningProjects = Get-RunningStackProjects -Registrations $Registrations
    }
    catch [System.InvalidOperationException] {
        return "$NothingDone $($_.Exception.Message)"
    }
    if ($runningProjects.Count -eq 0) {
        return $null
    }
    $runningStacks = Format-RunningStacks -Registrations $Registrations -Projects $runningProjects
    "Platform stacks run on this services stack's servers: $($runningStacks -join ', '). $Consequence"
}

function Format-PlatformDroppedData {
    # What a platform stack's full remove drops from the services stack, as remove names it: "this stack's database
    # '<DB_NAME>'", and " and its own search indexes (scope '<SEARCH_SCOPE>')" when it drops any. -Plan is Get-RemovalPlan's.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Plan
    )

    "this stack's database '$($Plan.DropDatabase)'$(if ($Plan.DropIndexScope) { " and its own search indexes (scope '$($Plan.DropIndexScope)')" })"
}

function Get-PlatformRemovalBlockers {
    # P9, S9, S12: what keeps a platform stack's full remove from dropping exactly its own data from the services stack's
    # servers, checked before anything is removed: [pscustomobject]@{ ServicesInfo; Error; Warning }. Error is the first
    # refusal, in this order: SERVICES_FOLDER empty, a services .env that can't be used, a folder that is no services
    # stack, no database provider, a DB_NAME that is no database name, a registration of another stack that can't be read,
    # a DB_NAME, SEARCH_SCOPE or VOLUME_PREFIX of another registered stack, a DB_NAME or SEARCH_SCOPE other than the one this
    # stack is registered with, and last (it asks Docker) servers that don't run. The caller puts its own "Nothing was
    # removed." before it; each refusal ends with the -keepData way out.
    # Warning: the services folder no longer exists, or holds neither .env nor stacks/ (what a services remove leaves
    # around the platform folders it keeps), so the data went with it and the remove goes on. ServicesInfo
    # (Get-ServicesStackInfo) is set when the drop will run. -Plan is Get-RemovalPlan's of a full remove; -EnvValues the
    # stack's own .env table.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Plan,
        [Parameter(Mandatory, Position = 1)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder
    )

    $blocked = { param([string]$Message) [pscustomobject]@{ ServicesInfo = $null; Error = $Message; Warning = $null } }
    $droppedData = Format-PlatformDroppedData -Plan $Plan
    $keepData = './remove.ps1 -keepData, which drops nothing'
    if (-not $Plan.ServicesFolder) {
        return & $blocked "SERVICES_FOLDER is empty in .env, so $droppedData on the services stack cannot be found to drop. Set SERVICES_FOLDER to the services stack's folder, or run $keepData."
    }
    $services = Get-ServicesStackOrProblem -EnvValues $EnvValues -SolutionFolder $SolutionFolder
    $goneWith = { param([string]$Message) [pscustomobject]@{ ServicesInfo = $null; Error = $null; Warning = $Message } }
    switch ($services.State) {
        'Problem' {
            return & $blocked "$($services.Problem) Or run $keepData."
        }
        'NotServices' {
            # A folder with neither .env nor stacks/ is what a services remove leaves when it keeps the platform folders
            # inside it: the servers went with their volumes, as with a missing folder.
            $hasEnv = Test-Path -LiteralPath (Join-Path $services.Folder '.env')
            $hasRegistry = Test-Path -LiteralPath (Get-StackRegistryFolder -ServicesFolder $services.Folder)
            if (-not $hasEnv -and -not $hasRegistry) {
                return & $goneWith "The services folder '$($services.Folder)' holds no services stack any more (no .env and no stacks/), so $droppedData went with it, and they are not dropped here."
            }
            # Its servers, and this stack's data on them, may well still be there.
            return & $blocked "The services folder '$($services.Folder)' is no longer a services stack (its .env needs STACK_ROLE=services), so $droppedData, which may still be on its servers, cannot be dropped. Fix its .env, or run $keepData."
        }
        'Missing' {
            return & $goneWith "The services folder '$($services.Folder)' no longer exists, so $droppedData went with it, and they are not dropped here."
        }
        'Ready' {
        }
        default {
            throw [System.InvalidOperationException]::new("Unknown services stack state '$($services.State)'.")
        }
    }
    # Without a provider there is no way to drop the database, and `down` would already have run by then.
    if (-not $services.Info.Features.Provider) {
        return & $blocked "The services stack in '$($services.Folder)' lists no database in its COMPOSE_FILE, so this stack's database '$($Plan.DropDatabase)' cannot be dropped. Add the database file back to COMPOSE_FILE in its .env, or run $keepData."
    }
    # The name goes into the drop command (Remove-StackDatabase), which runs only after `down`.
    if ($Plan.DropDatabase -cnotmatch $script:DatabaseNamePattern) {
        return & $blocked "DB_NAME in .env is '$($Plan.DropDatabase)', not a database name (letters, digits and '_'). Set it to this stack's database, or run $keepData."
    }
    # S9: the database, the scope and the volume prefix are this stack's alone; a copied .env can name another registered
    # stack's, and an unreadable registration may hold any of them. The stack's own registration, readable or not, is
    # about to go with it.
    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $registrations = Get-StackRegistrations -ServicesFolder $services.Folder
    $unreadableError = Get-UnreadableRegistrationsError -Registrations $registrations -ExceptProject $Plan.ProjectName -Consequence 'the stacks they register may hold this database or these search indexes' -Alternative $keepData
    if ($unreadableError) {
        return & $blocked $unreadableError
    }
    $volumePrefix = Get-VolumePrefixValue -EnvValues $EnvValues -ProjectName $Plan.ProjectName
    $ownershipErrors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName $Plan.ProjectName -SolutionFolder $SolutionFolder -VolumePrefix $volumePrefix -DbName $Plan.DropDatabase -IndexScope $Plan.DropIndexScope
    if ($ownershipErrors.Count -gt 0) {
        return & $blocked "$($ownershipErrors -join ' ') A full remove would drop another stack's data. Set this stack's own DB_NAME, SEARCH_SCOPE and VOLUME_PREFIX in .env, or run $keepData."
    }
    # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
    $mismatches = Get-RemovalMismatchErrors -Registrations $registrations -ProjectName $Plan.ProjectName -DbName $Plan.DropDatabase -IndexScope $Plan.DropIndexScope
    if ($mismatches.Count -gt 0) {
        return & $blocked "$($mismatches -join ' ') Or run $keepData."
    }
    $servers = @('vc-db') + @(if ($Plan.DropIndexScope) { 'es' })
    try {
        # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
        $problems = Get-ServicesHealthProblems -ServicesFolder $services.Folder -Needs $servers
    }
    catch [System.InvalidOperationException] {
        return & $blocked "Docker could not tell whether the services stack's servers run: $($_.Exception.Message) Fix the cause and run again, or run $keepData."
    }
    if (@($problems).Count -gt 0) {
        return & $blocked "This stack's database and search indexes live on the services stack in '$($services.Folder)', and its servers must be running to drop them. $($problems -join ' ') Then run again, or run $keepData."
    }
    [pscustomobject]@{ ServicesInfo = $services.Info; Error = $null; Warning = $null }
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
    # a wildcard: `action.destructive_requires_name`). -EnvValues is the services stack's .env table: ES_PORT and
    # ELASTIC_PASSWORD (both required, never defaulted: another service may listen on the standard port). -Https says
    # whether Elasticsearch answers https: the services stack's HTTPS mode. Reads the aliases and the indexes (GET /_alias,
    # GET /_cat/indices), selects them (Select-StackIndexNames), then deletes. An answer that fails the shape check below (another
    # service on ES_PORT) is a reason, before any delete. An index that is already gone counts as deleted. Returns $null on
    # success, else the reason, after trying every index.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][string]$Scope,
        [Parameter(Mandatory, Position = 2)][bool]$Https
    )

    foreach ($key in 'ES_PORT', 'ELASTIC_PASSWORD') {
        if ([string]::IsNullOrWhiteSpace([string]$EnvValues[$key])) {
            return "$key is empty in the services stack's .env, so the search indexes of '$Scope' cannot be reached."
        }
    }
    $baseUri = "$(if ($Https) { 'https' } else { 'http' })://localhost:$(([string]$EnvValues['ES_PORT']).Trim())"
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
    # Something else on ES_PORT may answer 200 too. Only a JSON alias map, and an index list whose every entry names its
    # index (none when Elasticsearch holds no index), pass as Elasticsearch's answers; the message names the one that
    # failed.
    $notElasticsearch = {
        param([string]$Request, [string]$Expected)

        "$baseUri did not answer as Elasticsearch ($Request returned no $Expected), so the search indexes of '$Scope' were not listed. Check ES_PORT in the services stack's .env."
    }
    if ($aliasResponse -isnot [System.Management.Automation.PSCustomObject]) {
        return & $notElasticsearch 'GET /_alias' 'alias map'
    }
    $indexEntries = if ($null -eq $indexResponse) { @() } else { @($indexResponse) }
    $unnamed = @($indexEntries | Where-Object { $_ -isnot [System.Management.Automation.PSCustomObject] -or $_.index -isnot [string] -or -not $_.index })
    if ($unnamed.Count -gt 0) {
        return & $notElasticsearch 'GET /_cat/indices' 'index list'
    }
    $aliases = @{}
    foreach ($index in $aliasResponse.PSObject.Properties) {
        $aliases[$index.Name] = [string[]]@($index.Value.aliases.PSObject.Properties | ForEach-Object { $_.Name })
    }
    $indexNames = [string[]]@($indexEntries | ForEach-Object { $_.index })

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

    if ($DbName -cnotmatch $script:DatabaseNamePattern) {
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
