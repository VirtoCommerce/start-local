# The Compose plugin only (D4): 'docker compose', version 2.24.6 or later (5.x included), never the old docker-compose.
# 2.24.6 is the first release that reads the services stack's .env beside the platform one (shared-services P18).

$script:ComposeMinimumVersion = '2.24.6'

# The answers remembered for the session (Test-DockerComposeAvailable, Get-ComposeVersion). Functions dot-sourced into an
# entry script share its script scope, so the names are ones no entry script uses.
$script:CachedDockerComposeAvailable = $null
$script:CachedComposeVersion = $null

function Get-ComposeMissingMessage {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    "'docker compose' (the Compose plugin, $script:ComposeMinimumVersion or later) is not available. Install Docker with Compose $script:ComposeMinimumVersion or later."
}

function Get-ComposeTooOldMessage {
    # The message for a Compose older than the minimum, naming the version it reports. -Role (services, platform) names the
    # stack and why an older Compose would harm it (shared-services P18); without it, the message is the preflight's.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][AllowNull()][string]$Version,
        [string]$Role
    )

    $stack = if ($Role) { " for a $Role stack" } else { '' }
    $harm = if ($Role) { " An older Compose reads a platform stack's folder as the services stack's project, so a command here could act on the wrong stack." } else { '' }
    "Docker Compose $Version is too old${stack}: $script:ComposeMinimumVersion or later is required.$harm Update Docker Desktop, or install the Compose plugin v$script:ComposeMinimumVersion+ (https://docs.docker.com/compose/install/)."
}

function Test-DockerCommand {
    # True when the docker CLI is installed: an executable on PATH (an alias or a function of that name does not count).
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [bool](Get-Command docker -CommandType Application -ErrorAction Ignore)
}

function Invoke-DockerCompose {
    # Runs `docker compose <args>`. Throws when the plugin is missing.
    if (-not (Test-DockerComposeAvailable)) {
        throw [System.InvalidOperationException]::new((Get-ComposeMissingMessage))
    }
    & docker compose @args
}

function Get-ServiceState {
    # The state of the service's container, as [pscustomobject]@{ Id; RestartCount; Status; StartedAt; Problem }.
    # RestartCount is how often Docker restarted it because it ended (its restart policy), counted from its last start by
    # hand; Status is Docker's word (running, restarting, exited, ...); StartedAt is the text Docker gives. When Docker cannot
    # tell, Problem is the reason and the others are $null. Run it in the solution folder.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Service
    )

    $listed = Invoke-NativeWithin docker 'compose', 'ps', '--all', '--quiet', $Service
    $problem = Get-NativeProblem 'docker compose ps' $listed
    if (-not $problem -and $listed.Output.Count -eq 0) {
        $problem = "$Service has no container"
    }
    if ($problem) {
        return [pscustomobject]@{ Id = $null; RestartCount = $null; Status = $null; StartedAt = $null; Problem = $problem }
    }
    Get-ContainerState $listed.Output[0]
}

function Get-ContainerState {
    # Get-ServiceState for a container that is known already.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Id
    )

    $inspected = Invoke-NativeWithin docker 'inspect', '--format', '{{.RestartCount}} {{.State.Status}} {{.State.StartedAt}}', $Id
    $problem = Get-NativeProblem 'docker inspect' $inspected
    $match = [regex]::Match("$($inspected.Output)", '^(?<count>\d+) (?<status>\S+) (?<started>\S+)$')
    if (-not $problem -and -not $match.Success) {
        $problem = "'docker inspect' gave no restart count"
    }
    if ($problem) {
        return [pscustomobject]@{ Id = $null; RestartCount = $null; Status = $null; StartedAt = $null; Problem = $problem }
    }
    [pscustomobject]@{ Id = $Id; RestartCount = [int]$match.Groups['count'].Value; Status = $match.Groups['status'].Value; StartedAt = $match.Groups['started'].Value; Problem = $null }
}

function Get-ContainerEndReason {
    # Why a container is no longer the one that -Container (Get-ServiceState, taken earlier) describes: it restarted, stopped
    # or was removed. $null while it runs on, and when Docker does not say: Docker can stop answering while a container
    # restarts (VCST-7414).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Container
    )

    $state = Get-ContainerState $Container.Id
    if ($state.Problem) {
        return $(if ($state.Problem -like '*no such object*') { 'its container was removed' })
    }
    if ($state.Status -cne 'running') {
        return "its container is $($state.Status)"
    }
    if ($state.StartedAt -cne $Container.StartedAt) {
        return 'its container restarted'
    }
    $null
}

function Get-ComposeServiceNames {
    # The services of the solution folder's Compose project. Throws InvalidOperationException with Compose's message.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $output = Invoke-DockerCompose config --services 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'docker compose config --services' failed: $(ConvertTo-NativeMessage $output "exit code $LASTEXITCODE")")
    }
    , [string[]]@($output | Select-NativeStdout | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
}

function Get-DockerEngineWarning {
    # A warning for a Docker Engine before 28 on Linux: other machines on the same network can reach the ports it publishes
    # to 127.0.0.1 (https://docs.docker.com/engine/network/port-publishing). Docker Desktop's engine runs in a virtual machine
    # and is not affected. $null otherwise, and when Docker does not answer (the preflight reports that).
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not $IsLinux) {
        return $null
    }
    $info = Invoke-NativeWithin docker 'info', '--format', '{{.ServerVersion}}|{{.OperatingSystem}}'
    if (Get-NativeProblem 'docker info' $info) {
        return $null
    }
    $version, $system = "$($info.Output)" -split '\|', 2
    if ($system -like 'Docker Desktop*' -or $version -notmatch '^(\d+)\.' -or [int]$Matches[1] -ge 28) {
        return $null
    }
    "Docker Engine $version lets other machines on your local network reach ports published to 127.0.0.1, the test mailbox included. Update to Docker Engine 28 or later, or start the stack only on a network you trust."
}

function Get-ServiceLogTail {
    # The last lines of the service's log, or one line that says why Docker gave no answer. Run it in the solution folder.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Service
    )

    $log = Invoke-NativeWithin docker 'compose', 'logs', '--tail', '50', $Service
    $lines = @($log.Output) + @($log.ErrorOutput)
    if ($lines.Count -eq 0) {
        return Get-NativeProblem "docker compose logs $Service" $log
    }
    $lines
}

function Test-DockerComposeAvailable {
    # True when the Compose plugin answers. A positive answer is remembered for the session: Invoke-DockerCompose
    # asks before every call, and the plugin does not go away mid-run.
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    if ($script:CachedDockerComposeAvailable) {
        return $true
    }
    if (-not (Test-DockerCommand)) {
        return $false
    }
    $null = & docker compose version 2>&1
    $script:CachedDockerComposeAvailable = $LASTEXITCODE -eq 0
    $script:CachedDockerComposeAvailable
}

function Get-ComposeVersion {
    # The version `docker compose version --short` reports. A successful answer is remembered for the session, like
    # Test-DockerComposeAvailable's: start and its preflight both ask, and the plugin does not change mid-run. A failure
    # is not remembered.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($script:CachedComposeVersion) {
        return $script:CachedComposeVersion
    }
    $output = & docker compose version --short 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'docker compose version --short' failed: $(ConvertTo-NativeMessage $output "exit code $LASTEXITCODE")")
    }
    $script:CachedDockerComposeAvailable = $true
    # The Docker CLI writes warnings (a broken config.json, ...) to stderr; only stdout is the version.
    $script:CachedComposeVersion = (@($output | Select-NativeStdout) -join '').Trim()
    $script:CachedComposeVersion
}

function Get-ComposeVersionResult {
    # Get-ComposeVersion as [pscustomobject]@{ Version; Error }. When Compose doesn't answer (no docker command, a docker
    # that cannot run, or the plugin fails), Version is '' and Error the reason; otherwise Error is $null. Other exceptions
    # are programming errors and propagate.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    try {
        [pscustomobject]@{ Version = (Get-ComposeVersion); Error = $null }
    }
    catch [System.InvalidOperationException], [System.Management.Automation.CommandNotFoundException], [System.Management.Automation.ApplicationFailedException] {
        [pscustomobject]@{ Version = ''; Error = $_.Exception.Message }
    }
}

function Get-ComposeVersionOrEmpty {
    # Get-ComposeVersion, or '' when Compose doesn't answer (Get-ComposeVersionResult): preflight is the one that reports
    # a missing Compose.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Get-ComposeVersionResult).Version
}

function Test-ComposeVersion {
    # True when the version is at least the minimum. 'v2.40.3' and '2.24.6-desktop.1' count as 2.40.3 and 2.24.6;
    # text that has no major.minor.patch counts as too old.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Version,
        [Parameter(Position = 1)][string]$Minimum = $script:ComposeMinimumVersion
    )

    $pattern = '^v?(?<core>\d+\.\d+\.\d+)'
    $actual = [regex]::Match($Version.Trim(), $pattern)
    $required = [regex]::Match($Minimum.Trim(), $pattern)
    if (-not $required.Success) {
        throw [System.ArgumentException]::new("'$Minimum' is not a version.", 'Minimum')
    }
    if (-not $actual.Success) {
        return $false
    }
    [version]$actual.Groups['core'].Value -ge [version]$required.Groups['core'].Value
}
