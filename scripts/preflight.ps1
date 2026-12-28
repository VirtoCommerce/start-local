# Preflight checks and the service listing of a stack (SPEC §8.1, §11), and how the scripts call the platform
# (Get-ProbeUrl, Get-PlatformCallOptions).
#
# Each check returns a message that names its fix; Invoke-Preflight collects them and the caller prints them.

function Get-PortBindError {
    # Why a port cannot be bound: AddressAlreadyInUse when a TCP listener on this machine uses it. On Windows the port is also
    # bound for a moment, for what the listener list does not show (VCST-7414): AddressAlreadyInUse for a port Docker Desktop
    # holds, AccessDenied for one in a range that Hyper-V or WinNAT reserves. $null when it can be bound, and for any other
    # error.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][int]$Port
    )

    $usedPorts = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners().Port
    if ($usedPorts -contains $Port) {
        return 'AddressAlreadyInUse'
    }
    if (-not $IsWindows) {
        return $null
    }
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    try {
        $listener.Start()
    }
    catch [System.Net.Sockets.SocketException] {
        $bindError = [string]$_.Exception.GetBaseException().SocketErrorCode
        if ($bindError -in 'AddressAlreadyInUse', 'AccessDenied') {
            return $bindError
        }
    }
    finally {
        $listener.Stop()
    }
    $null
}

function Get-DockerDaemonError {
    # Why the Docker daemon does not answer, in Docker's own words (not running, socket permission denied, ...).
    # $null when it answers.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-DockerCommand)) {
        return "the 'docker' command is not installed"
    }
    try {
        $output = & docker info --format '{{.ServerVersion}}' 2>&1
    }
    catch [System.Management.Automation.ApplicationFailedException] {
        # A docker file the OS cannot start: the reason is the answer, not a raw exception.
        return $_.Exception.Message
    }
    if ($LASTEXITCODE -eq 0) {
        return $null
    }
    ConvertTo-NativeMessage $output "'docker info' failed with exit code $LASTEXITCODE"
}

function ConvertFrom-ComposePsJson {
    # The containers in `docker compose ps --format json` output: one JSON object per line (Compose 2.21 and later) or
    # one JSON array (older). No output is no container.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Json
    )

    $text = ($Json | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"
    if ([string]::IsNullOrWhiteSpace($text)) {
        return , [pscustomobject[]]@()
    }
    $containers = if ($text.TrimStart().StartsWith('[')) {
        $text | ConvertFrom-Json
    }
    else {
        $text -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_ | ConvertFrom-Json }
    }
    , [pscustomobject[]]@($containers)
}

function ConvertTo-PublishedPorts {
    # The published host ports in `docker compose ps --format json` output.
    [CmdletBinding()]
    [OutputType([int[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Json
    )

    $containers = ConvertFrom-ComposePsJson -Json $Json
    $ports = foreach ($container in $containers) {
        foreach ($publisher in $container.Publishers) {
            if ([int]$publisher.PublishedPort -gt 0) {
                [int]$publisher.PublishedPort
            }
        }
    }
    , [int[]]@($ports | Sort-Object -Unique)
}

function Get-ProjectPublishedPorts {
    # The host ports the running containers of this folder's Compose project publish (run it in the solution folder).
    # Compose loads the given files, not the COMPOSE_FILE of .env: start checks and runs the list it repaired, and a
    # hand-edited .env list may not load at all. No file gives no port. Throws InvalidOperationException with Compose's
    # message when Compose cannot read the project, a listed file that is missing included. Compose reports that only
    # when .env sets no COMPOSE_PROJECT_NAME (the default): with a name, `ps` finds the containers by it without reading
    # the files, and a broken list surfaces at `up`.
    # -ProjectArguments say which project and .env files the call reads: the current folder's by default, a platform
    # stack's from Get-ComposeProjectArguments (shared-services P3).
    [CmdletBinding()]
    [OutputType([int[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [string[]]$ProjectArguments = @('--project-directory', '.')
    )

    # A generated file (platform-modules.yml, platform-peers.yml, platform-extra-ca.yml) may be missing: start writes it
    # after the preflight, and it adds bind mounts, hosts and certificate folders, not ports. Any other missing file stays
    # in, so that Compose can name it here and not only at `up`.
    # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
    $generatedNames = Get-ListedGeneratedFiles $ComposeFiles
    $fileArguments = foreach ($file in $ComposeFiles) {
        if ($generatedNames -cnotcontains $file -or (Test-Path -LiteralPath $file -PathType Leaf)) { '-f'; $file }
    }
    if (-not $fileArguments) {
        # Without -f, Compose would load the COMPOSE_FILE of .env after all.
        return , [int[]]@()
    }
    # --project-directory: with -f alone, the folder of the first file decides which .env is read and the project name.
    $output = & docker compose @ProjectArguments @fileArguments ps --format json 2>&1
    $lines = @($output | Select-NativeStdout | ForEach-Object { [string]$_ })
    if ($LASTEXITCODE -ne 0) {
        $message = ConvertTo-NativeMessage @($output | Select-NativeStderr) ''
        throw [System.InvalidOperationException]::new("'docker compose ps' failed (exit code $LASTEXITCODE): $message")
    }
    ConvertTo-PublishedPorts -Json ([string[]]$lines)
}

function Get-RequiredPorts {
    # The host ports the stack needs free: one per listed service (and a source platform; not a skipped one), minus
    # ExcludePorts. Returns [pscustomobject]@{ Key; Port } entries. Throws FormatException when a needed port key is
    # empty, or is not a number from 1 to 65535.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Position = 2)][int[]]$ExcludePorts = @()
    )

    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles
    # A skipped platform is the user's own: its port is theirs to hold.
    $platformMode = Get-PlatformMode -EnvValues $EnvValues
    $needsPlatformPort = ($features.Platform -and $platformMode -eq 'docker') -or $platformMode -eq 'source'

    $required = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $script:PortCatalog) {
        # A platform stack's database is the services stack's: it publishes the port, and the platform needs none.
        $needed = if ($entry.Provider) { $features.Provider -eq $entry.Provider -and -not $features.Shared }
        elseif ($entry.Key -eq 'PLATFORM_PORT') { $needsPlatformPort }
        else { $ComposeFiles -ccontains $entry.File }
        if (-not $needed) {
            continue
        }

        $text = [string]$EnvValues[$entry.Key]
        if ([string]::IsNullOrWhiteSpace($text)) {
            # Compose publishes an empty port as a random one, while the scripts would print the standard one.
            throw [System.FormatException]::new("$($entry.Key) is empty in .env, so Docker would pick a random port. Set it to a port number (the standard one is $(Get-PortDefault $entry.Key -Https $features.Https)).")
        }
        $port = 0
        if (-not [int]::TryParse($text.Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            throw [System.FormatException]::new("$($entry.Key) is '$text' in .env; it must be a port number from 1 to 65535.")
        }
        if ($ExcludePorts -notcontains $port) {
            $required.Add([pscustomobject]@{ Key = $entry.Key; Port = $port })
        }
    }
    , [pscustomobject[]]$required.ToArray()
}

function Test-EnvValues {
    # Checks the .env values that would fail later, deep in startup, or silently differ between the scripts and Compose.
    # Returns one message per problem, naming the key and the rule; empty when all is well. -NonInteractive: the run
    # sets ADMIN_PASSWORD on the platform (C1), so its password rule applies; an interactive run only tries it.
    # $EnvValues is the stack's own .env table, not the merged one a platform stack's Compose sees. The role's rules
    # come first and alone (Test-StackRoleValues): the checks below read values the role shapes, so with a broken role
    # their messages would mislead. -SolutionFolder (the current folder by default) resolves a relative SERVICES_FOLDER.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Position = 2)][bool]$NonInteractive = $false,
        # The keys whose value as written references a variable (Get-EnvVariableKeys); when not given, the keys whose
        # value holds a '$'.
        [string[]]$KeysWithVariables,
        [string]$SolutionFolder = (Get-Location).ProviderPath
    )

    $roleErrors = Test-StackRoleValues -EnvValues $EnvValues -SolutionFolder $SolutionFolder
    if ($roleErrors.Count -gt 0) {
        return , [string[]]$roleErrors
    }
    if ($null -eq $KeysWithVariables) {
        $KeysWithVariables = @($EnvValues.Keys | Where-Object { ([string]$EnvValues[$_]).Contains('$') })
    }
    $errors = [System.Collections.Generic.List[string]]::new()

    # The generated peers file (platform-peers.yml, S8) writes each entry as extra_hosts <name>:host-gateway: a space or a
    # ':' in a name breaks it.
    foreach ($peer in (Get-PeerHostnames -Value ([string]$EnvValues['PEER_PLATFORMS_FROM_SOURCE']))) {
        if ($peer -match '[\s:]') {
            $errors.Add("PEER_PLATFORMS_FROM_SOURCE in .env lists '$peer', which is not a host name (no spaces, no port). List the PLATFORM_HOSTNAMEs of the platforms run from source, separated by ';'.")
        }
    }

    foreach ($key in $script:SecretKeys) {
        if ($KeysWithVariables -contains $key) {
            $errors.Add("$key in .env contains '`$'. Compose and the scripts expand `$name in it, so the password would be the text with the variable replaced, usually by nothing. Write '`$`$' for a literal '`$', or remove it.")
        }
        # The connection strings, the Redis options and es-setup's JSON each break on some of these, and Compose can
        # quote none of them. Generated passwords are letters and digits.
        $secret = [string]$EnvValues[$key]
        if ($secret -match '[;,''"\\\p{Cc}]' -or $secret -ne $secret.Trim() -or $secret.StartsWith('=')) {
            $errors.Add("$key in .env cannot contain ; , ' `" \ or a control character, nor start with = or start or end with a space: the platform's connection strings, the Redis options and es-setup's JSON break on them, and Compose cannot quote a value. Change it. If the stand already runs with it, change it in that service first (a database keeps the password it was created with), then in .env.")
        }
    }
    # No compose file reads ADMIN_PASSWORD, but Compose reads all of .env.
    if ($KeysWithVariables -contains 'ADMIN_PASSWORD') {
        $errors.Add("ADMIN_PASSWORD in .env contains '`$'. Compose reads all of .env and would warn on every run that the variable named by the text after the '`$' is not set. Remove the '`$'.")
    }

    # The platform's rule (ASP.NET Identity defaults with IdentityOptions:Password): 8+ characters, an uppercase and a
    # lowercase letter. An empty ADMIN_PASSWORD is generated.
    $adminPassword = [string]$EnvValues['ADMIN_PASSWORD']
    if ($NonInteractive -and $adminPassword -and ($adminPassword.Length -lt 8 -or $adminPassword -cnotmatch '[A-Z]' -or $adminPassword -cnotmatch '[a-z]')) {
        $errors.Add('ADMIN_PASSWORD in .env breaks the platform''s password rule: at least 8 characters, with an uppercase and a lowercase letter. Change it, or empty it to have one generated.')
    }

    # Get-PlatformMode reads only true as skipped: any other value would silently run the platform.
    $skipPlatform = ([string]$EnvValues['SKIP_PLATFORM']).Trim()
    if ($skipPlatform -and $skipPlatform -notin 'true', 'false') {
        $errors.Add("SKIP_PLATFORM in .env is '$skipPlatform'. Set it to true to skip the platform, or to false or empty to run it.")
    }

    $provider = $null
    try {
        $provider = Resolve-DbProvider -ComposeFiles $ComposeFiles
        if (-not $provider) {
            $errors.Add("COMPOSE_FILE lists no database. Add one of $(($script:DbProviders | ForEach-Object { Get-ComposeFileName "$_.yml" }) -join ', ').")
        }
    }
    catch [System.InvalidOperationException] {
        $errors.Add($_.Exception.Message)
    }

    # SQL Server's policy: 8+ characters from at least 3 of uppercase, lowercase, digits and symbols.
    $dbPassword = [string]$EnvValues['DB_PASSWORD']
    if ($provider -eq 'sqlserver' -and $dbPassword) {
        $classes = @('[A-Z]', '[a-z]', '[0-9]', '[^A-Za-z0-9]' | Where-Object { $dbPassword -cmatch $_ }).Count
        if ($dbPassword.Length -lt 8 -or $classes -lt 3) {
            $errors.Add('DB_PASSWORD in .env breaks SQL Server''s password policy: at least 8 characters from 3 of uppercase, lowercase, digits and symbols. Change it, or empty it to have one generated.')
        }
    }

    # Files of the old root layout, such as docker-compose.kibana.yml, now live in docker-compose/.
    $catalogNames = @($script:ComposeFileCatalog | ForEach-Object { $_.Name })
    foreach ($file in $ComposeFiles) {
        $match = [regex]::Match($file, '^docker-compose\.(?<feature>.+)\.yml$')
        if (-not $match.Success) {
            continue
        }
        $newName = Get-ComposeFileName "$($match.Groups['feature'].Value).yml"
        if ($catalogNames -ccontains $newName) {
            $errors.Add("COMPOSE_FILE lists $file, which is now $newName. Rename it in .env.")
        }
    }

    , $errors.ToArray()
}

function Get-ServiceUrls {
    # The URLs of the services a run makes available, as [pscustomobject]@{ Name; Url }. The platform is listed except
    # in a services stack (shared-services P13); Elasticsearch, Kibana and Mailpit are not when the list is a platform
    # stack's (the services stack publishes them). The host is localhost in every role, never PLATFORM_HOSTNAME, so nothing
    # here depends on the hosts line (S19). The scripts call the platform through Get-ProbeUrl.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles
    )

    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles
    $scheme = if ($features.Https) { 'https' } else { 'http' }

    # Every stack but a services stack has a platform: in Docker, from source, or run by the user (skipped), always on
    # PLATFORM_PORT. The others are listed when $ComposeFiles has the file that publishes them: a platform stack has the
    # storefront's, but only markers (shared-*.yml) for the servers.
    $hasPlatform = (Get-StackRole -EnvValues $EnvValues) -cne 'services'
    $urls = foreach ($entry in @($script:PortCatalog | Where-Object { $_.Name })) {
        $isListed = if ($entry.Name -eq 'Platform') { $hasPlatform } else { $ComposeFiles -ccontains $entry.File }
        if ($isListed) {
            $port = Get-EnvSettingValue -EnvValues $EnvValues -Key $entry.Key -Default (Get-PortDefault $entry.Key -Https $features.Https)
            $entryScheme = if ($entry.HttpOnly) { 'http' } else { $scheme }
            [pscustomobject]@{ Name = $entry.Name; Url = "${entryScheme}://localhost:$port" }
        }
    }
    , [pscustomobject[]]@($urls)
}

function Get-ProbeUrl {
    # The address the scripts call for a localhost URL: 127.0.0.1. For localhost, PowerShell tries ::1 first, and on Windows
    # it can wait there until the connection times out (VCST-7414). An IPv6 BIND_ADDRESS keeps localhost: 127.0.0.1 may
    # not reach it.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues
    )

    if (([string]$EnvValues['BIND_ADDRESS']).Contains(':')) {
        return $Url
    }
    $Url -replace '^(https?://)localhost(?=[:/]|$)', '${1}127.0.0.1'
}

function Get-PlatformCallOptions {
    # The options of every call the scripts make to the platform on this machine, to splat into Invoke-WebRequest or Invoke-RestMethod.
    # - Its certificate is the development one.
    # - No proxy: PowerShell uses the system's, which may exempt localhost but not 127.0.0.1 (Get-ProbeUrl).
    # - A time limit, for the answer to start and for each pause while it is read: without one, a call waits forever when
    #   the container stops while it is being served (VCST-7414).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [ValidateRange(1, [int]::MaxValue)][int]$TimeoutSeconds = 30
    )

    @{
        SkipCertificateCheck     = $true
        NoProxy                  = $true
        ConnectionTimeoutSeconds = $TimeoutSeconds
        OperationTimeoutSeconds  = $TimeoutSeconds
    }
}

function Get-MissingSolutionImages {
    # The images that ./build.ps1 builds for this folder (platform, storefront) which the listed services need and
    # Docker does not have. Compose would try to pull them, and fail with a registry error. Throws
    # InvalidOperationException with Docker's message when Docker cannot answer.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles
    # Assigned first: piped straight from the call, the array the function returns wrapped (unary comma) would reach
    # Where-Object as one object; from a variable it is enumerated.
    $imageNames = Get-SolutionImageNames $ProjectName
    $needed = @($imageNames | Where-Object {
            ($features.Platform -and $_ -like 'vc-platform:*') -or ($features.Frontend -and $_ -like 'vc-frontend:*')
        })
    $missing = foreach ($image in $needed) {
        # `image ls` prints the id of an image Docker has and nothing for one it lacks, and exits 0 for both, so any
        # other exit code is Docker failing. (`image inspect` exits 1 for a missing image and for a failure alike.)
        $output = & docker image ls --quiet $image 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw [System.InvalidOperationException]::new("'docker image ls $image' failed: $(ConvertTo-NativeMessage $output "exit code $LASTEXITCODE")")
        }
        if (-not (@($output | Select-NativeStdout) -join '').Trim()) {
            $image
        }
    }
    , [string[]]@($missing)
}

# The warning for an es-setup that gave up: the one Kibana state a non-interactive start counts as a failure (a pending
# record may still settle, and an unreadable one says nothing).
$script:KibanaPasswordFailedWarning = 'es-setup gave up setting the kibana_system password, so Kibana cannot sign in. See docker compose logs es-setup, fix the cause (often ELASTIC_PASSWORD), then run ./stop.ps1 and ./start.ps1 to have es-setup try again.'

function Get-KibanaPasswordWarning {
    # A warning when Kibana cannot sign in because es-setup has not set the kibana_system password (HTTPS mode only:
    # the HTTP stack has no security). $null when it is set, or when the stack has no secured Kibana. Run it in the
    # solution folder. -TimeoutSeconds: how long a record that is still pending gets to settle before the warning.
    # es-setup sets the password a few seconds after Elasticsearch turns healthy, which is when `up` returns, so a
    # start that does not wait for a platform would read the record too early.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [int]$TimeoutSeconds = 60
    )

    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles
    if (-not ($features.Https -and $features.Kibana)) {
        return $null
    }
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $output = Invoke-DockerCompose exec -T es-setup sh -c 'if [ -f /tmp/kibana-password-set ]; then echo set; elif [ -f /tmp/kibana-password-failed ]; then echo failed; else echo pending; fi' 2>&1
        # The else matters: an if without one leaves the variable empty (no value, not $null), and switch runs no
        # branch, not even default, for an empty value.
        $state = if ($LASTEXITCODE -eq 0) { (@($output | Select-NativeStdout) -join '').Trim() } else { '' }
        $settled = $state -ne 'pending' -or [datetime]::UtcNow -ge $deadline
        if (-not $settled) {
            Start-Sleep -Seconds 2
        }
    } until ($settled)
    switch ($state) {
        'set' { $null }
        # A running es-setup is not started again by `up`: only a new container, which stop and start give, retries.
        'failed' { $script:KibanaPasswordFailedWarning }
        'pending' { 'es-setup has not set the kibana_system password yet, so Kibana cannot sign in until it does. If that lasts, see docker compose logs es-setup.' }
        default { "Could not check whether es-setup set the kibana_system password, so Kibana may not sign in: $(ConvertTo-NativeMessage $output "exit code $LASTEXITCODE")" }
    }
}

function Invoke-Preflight {
    # Runs the checks and returns the errors, each naming its fix; an empty array means go.
    # Run it in the solution folder: the published-ports query uses its Compose project. -ProjectName: also check that
    # the images the folder builds exist. -SolutionFolder (the current folder by default) is the folder of $EnvValues,
    # the stack's own .env table: a platform stack finds its services folder from it (start checks the certificate, after
    # the export: Get-DevCertificateCoverageError).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][bool]$NonInteractive,
        [string]$ProjectName,
        # The keys whose value as written references a variable (Get-EnvVariableKeys).
        [string[]]$KeysWithVariables,
        [string]$SolutionFolder = (Get-Location).ProviderPath
    )

    # An invalid STACK_ROLE makes the role-aware code below throw: Test-EnvValues reports it, as the first and only message.
    $isRoleValid = $true
    try {
        $null = Get-StackRole -EnvValues $EnvValues
    }
    catch [System.InvalidOperationException] {
        $isRoleValid = $false
    }

    # A required key left empty (for start: COMPOSE_FILE) is the cause: every other check would read the default list
    # start fills in for it and report misleading errors, so it is reported first and alone.
    if ($NonInteractive -and $isRoleValid) {
        $missingKeys = Get-MissingRequiredKeys -EnvValues $EnvValues -ForStart
        if ($missingKeys.Count -gt 0) {
            return , [string[]]@($missingKeys | ForEach-Object { "$_ is empty in .env. Set it, or pass the matching parameter." })
        }
    }

    # The other checks read these values; with a broken .env their results would mislead.
    $valueErrors = Test-EnvValues -EnvValues $EnvValues -ComposeFiles $ComposeFiles -NonInteractive $NonInteractive -KeysWithVariables $KeysWithVariables -SolutionFolder $SolutionFolder
    if ($valueErrors.Count -gt 0) {
        return , [string[]]$valueErrors
    }

    $errors = [System.Collections.Generic.List[string]]::new()

    $dockerRunning = $false
    if (-not (Test-DockerCommand)) {
        # Nothing to ask without the command, neither the daemon nor Compose: installing Docker is the one fix.
        $errors.Add("The 'docker' command is not installed. Install Docker with Compose $($script:ComposeMinimumVersion) or later (https://docs.docker.com/compose/install/), then run again.")
    }
    else {
        try {
            $composeVersion = Get-ComposeVersion
            if (-not (Test-ComposeVersion $composeVersion $script:ComposeMinimumVersion)) {
                $errors.Add((Get-ComposeTooOldMessage -Version $composeVersion))
            }
        }
        catch [System.InvalidOperationException], [System.Management.Automation.ApplicationFailedException] {
            $errors.Add("'docker compose' (the Compose plugin) is not available: $($_.Exception.Message) Install Docker with Compose $($script:ComposeMinimumVersion) or later (https://docs.docker.com/compose/install/).")
        }
        $dockerError = Get-DockerDaemonError
        $dockerRunning = -not $dockerError
        if ($dockerError) {
            $errors.Add("Docker is not reachable. Start Docker Desktop (or the Docker daemon), or fix the cause Docker gives, and run again. Docker says: $dockerError")
        }
    }

    $ownPorts = [int[]]@()
    $projectReadable = $true
    # The Compose project of the stack: the caller's name, else COMPOSE_PROJECT_NAME of .env, else the folder's default.
    $stackProjectName = if ($ProjectName) { $ProjectName } else { Get-ProjectNameValue -EnvValues $EnvValues -SolutionFolder $SolutionFolder }
    if ($dockerRunning) {
        # A platform stack's Compose project reads the services folder's .env too (shared-services P3): ask it the same
        # way.
        $projectArguments = Get-ComposeProjectArguments -EnvValues $EnvValues -SolutionFolder $SolutionFolder -ProjectName $stackProjectName
        try {
            $ownPorts = Get-ProjectPublishedPorts -ComposeFiles $ComposeFiles -ProjectArguments $projectArguments
        }
        catch [System.InvalidOperationException] {
            # Without the project, its own ports look foreign: report Compose's reason instead of false port conflicts.
            $errors.Add("Docker Compose cannot read this folder's project. Fix the cause, then run again. $($_.Exception.Message)")
            $projectReadable = $false
        }
        if ($ProjectName) {
            try {
                # Built, never pulled: a build that failed (say, right after a migration) leaves none.
                foreach ($image in (Get-MissingSolutionImages -ComposeFiles $ComposeFiles -ProjectName $ProjectName)) {
                    $errors.Add("The image $image does not exist, so Docker Compose would try to pull it and fail. Build it with ./build.ps1, then run again.")
                }
            }
            catch [System.InvalidOperationException] {
                $errors.Add("Docker could not tell whether the images this folder builds exist. Fix the cause, then run again. $($_.Exception.Message)")
            }
        }
    }
    $platformMode = Get-PlatformMode -EnvValues $EnvValues
    # A skipped platform with a source path still gets its settings file and module links (B6).
    $hasSourcePath = -not [string]::IsNullOrWhiteSpace([string]$EnvValues['PLATFORM_SOURCE_PATH'])
    if ($platformMode -eq 'source' -and (Get-RunningSourcePlatform -LogDir (Get-SourcePlatformLogDir -SolutionFolder (Get-Location).ProviderPath))) {
        # A re-run: the platform this folder started earlier holds its port, and start restarts it.
        $platformPort = 0
        if ([int]::TryParse((Get-EnvSettingValue -EnvValues $EnvValues -Key 'PLATFORM_PORT' -Default (Get-PortDefault 'PLATFORM_PORT')).Trim(), [ref]$platformPort)) {
            $ownPorts = [int[]]@($ownPorts + $platformPort)
        }
    }
    try {
        $requiredPorts = Get-RequiredPorts -EnvValues $EnvValues -ComposeFiles $ComposeFiles -ExcludePorts $ownPorts
    }
    catch [System.FormatException] {
        $errors.Add($_.Exception.Message)
        $requiredPorts = @()
    }
    if ($projectReadable) {
        foreach ($required in $requiredPorts) {
            $bindError = Get-PortBindError -Port $required.Port
            if ($bindError -eq 'AccessDenied') {
                $errors.Add("Port $($required.Port) ($($required.Key)) is reserved by Windows. Set another $($required.Key) in .env, outside the ranges that 'netsh int ipv4 show excludedportrange protocol=tcp' lists.")
            }
            elseif ($bindError) {
                $errors.Add("Port $($required.Port) ($($required.Key)) is already in use. Stop the program that uses it, or set another $($required.Key) in .env.")
            }
        }
    }

    # The role's checks (services and platform stacks) and the CA files: after the ports, which they don't depend on.
    foreach ($stackError in (Get-StackPreflightErrors -EnvValues $EnvValues -ComposeFiles $ComposeFiles -SolutionFolder $SolutionFolder -ProjectName $stackProjectName -WithoutDocker:(-not $dockerRunning))) {
        $errors.Add($stackError)
    }

    $moduleSources = Get-ModuleSourceKind -Paths (Split-ModuleSourcePaths ([string]$EnvValues['MODULE_SOURCE_PATHS']))
    if ($moduleSources.Kind -in 'mixed', 'invalid') {
        $errors.Add($moduleSources.Message)
    }
    elseif ($dockerRunning -and (Get-ComposeFeatures -ComposeFiles $ComposeFiles).Platform) {
        # Only a Docker platform bind-mounts the sources (SPEC §7.3), and Docker Desktop refuses folders outside its File Sharing list.
        foreach ($mount in (Get-ModuleMountPlan -Classification $moduleSources)) {
            try {
                $shared = Test-FileSharing -Path $mount.Source
            }
            catch {
                $errors.Add("File sharing: could not check whether Docker can mount '$($mount.Source)' (MODULE_SOURCE_PATHS): $($_.Exception.Message)")
                continue
            }
            if (-not $shared) {
                $errors.Add("File sharing: Docker cannot mount '$($mount.Source)' (MODULE_SOURCE_PATHS). Add its folder to Docker Desktop > Settings > Resources > File sharing, then run again.")
            }
        }
    }

    if ($hasSourcePath) {
        $platformPath = Resolve-PlatformSourcePath -Value ([string]$EnvValues['PLATFORM_SOURCE_PATH'])
        $platformKind = Get-PlatformSourceKind -Path $platformPath
        if (-not $platformKind) {
            $errors.Add("PLATFORM_SOURCE_PATH '$platformPath' is neither a vc-platform checkout (it has no src/VirtoCommerce.Platform.Web/VirtoCommerce.Platform.Web.csproj) nor a prebuilt platform folder (it has no VirtoCommerce.Platform.Web.dll). Fix the path in .env.")
        }
        else {
            # H6: start only runs what is built. A skipped platform is built and run by the user (B6).
            $contentRoot = Get-PlatformContentRoot -Path $platformPath -Kind $platformKind
            if ($platformMode -eq 'source' -and -not (Test-PlatformBuildOutput -Path $platformPath -Kind $platformKind)) {
                $errors.Add("The platform is not built: '$contentRoot' has no build output (bin/**/VirtoCommerce.Platform.Web.dll). Build it with dotnet build or from your IDE, then run again.")
            }
            $linkPlan = Get-ModuleLinkPlan -Classification $moduleSources -ContentRoot $contentRoot
            if ($linkPlan.Count -gt 0 -and -not (Test-SymlinkRights)) {
                $errors.Add('MODULE_SOURCE_PATHS needs directory symlinks, which this shell cannot create. Enable Developer Mode or run an elevated shell, then run again.')
            }
        }
    }

    , $errors.ToArray()
}
