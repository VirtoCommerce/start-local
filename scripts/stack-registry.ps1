# The stack registry (S10) and the isolation rules of a platform stack (S9, P15).
#
# Each platform stack writes <services folder>/stacks/<project>.json at start: its folder and the values that must be
# unique among the platform stacks. The file holds no secret. The S9 check, the lifecycle guards (S12) and the hosts-line
# hint read the registry. An entry whose folder is gone is reported as stale and never trusted.

$script:StackRegistrySchema = 1

# The properties a registration file must hold to be trusted.
$script:StackRegistrationProperties = @(
    'schema', 'project', 'folder', 'dbName', 'searchScope', 'redisChannel', 'redisDatabase', 'platformHostname',
    'platformPort', 'frontendPort', 'volumePrefix', 'usesElasticsearch', 'usesRedis'
)

# The S9 keys: .env key, registration property, and whether the values are compared without regard to case. Database
# names, index prefixes (Elasticsearch lowercases them) and host names clash across cases; the others are exact.
$script:IsolationKeys = @(
    @{ Key = 'DB_NAME'; Property = 'dbName'; IgnoreCase = $true }
    @{ Key = 'SEARCH_SCOPE'; Property = 'searchScope'; IgnoreCase = $true }
    @{ Key = 'REDIS_CHANNEL'; Property = 'redisChannel'; IgnoreCase = $false }
    @{ Key = 'REDIS_DATABASE'; Property = 'redisDatabase'; IgnoreCase = $false }
    @{ Key = 'PLATFORM_HOSTNAME'; Property = 'platformHostname'; IgnoreCase = $true }
    @{ Key = 'PLATFORM_PORT'; Property = 'platformPort'; IgnoreCase = $false }
    @{ Key = 'FRONTEND_PORT'; Property = 'frontendPort'; IgnoreCase = $false }
    @{ Key = 'VOLUME_PREFIX'; Property = 'volumePrefix'; IgnoreCase = $false }
)

function Get-StackRegistryPath {
    # <services folder>/stacks/<project>.json. The project name becomes a file name, so it must be a plain Compose project
    # name (lower case letters, digits, '-' and '_', starting with a letter or digit).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    if ($ProjectName -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
        throw [System.ArgumentException]::new("'$ProjectName' is not a Compose project name (lower case letters, digits, '-' and '_').", 'ProjectName')
    }
    Join-Path (Join-Path $ServicesFolder 'stacks') "$ProjectName.json"
}

function ConvertTo-RegistrationNumber {
    # An .env value as an integer; a value that isn't one is the user's mistake in .env, reported by its key.
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Key,
        [Parameter(Position = 1)][AllowEmptyString()][AllowNull()][string]$Value
    )

    $number = 0
    if (-not [int]::TryParse($Value, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
        throw [System.InvalidOperationException]::new("$Key in .env is '$Value'; expected a number.")
    }
    $number
}

function New-StackRegistration {
    # The registration of the stack in $SolutionFolder, from the values Compose sees (Get-StackEnvTable) and its compose
    # file list. An empty isolation key takes its P11 default and an empty REDIS_DATABASE is 0, as Compose reads them;
    # VOLUME_PREFIX empty is the project name (Get-VolumePrefix).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 3)][string]$ProjectName
    )

    $defaults = Get-IsolationDefaults -ProjectName $ProjectName
    $valueOrDefault = {
        param([string]$Key)

        $value = ([string]$EnvValues[$Key]).Trim()
        if ($value) { $value } else { $defaults[$Key] }
    }
    $redisDatabase = ([string]$EnvValues['REDIS_DATABASE']).Trim()
    $volumePrefix = ([string]$EnvValues['VOLUME_PREFIX']).Trim()
    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles

    [pscustomobject][ordered]@{
        schema            = $script:StackRegistrySchema
        project           = $ProjectName
        folder            = [System.IO.Path]::TrimEndingDirectorySeparator($PSCmdlet.GetUnresolvedProviderPathFromPSPath($SolutionFolder))
        dbName            = & $valueOrDefault 'DB_NAME'
        searchScope       = & $valueOrDefault 'SEARCH_SCOPE'
        redisChannel      = & $valueOrDefault 'REDIS_CHANNEL'
        redisDatabase     = if ($redisDatabase) { ConvertTo-RegistrationNumber 'REDIS_DATABASE' $redisDatabase } else { 0 }
        platformHostname  = & $valueOrDefault 'PLATFORM_HOSTNAME'
        platformPort      = ConvertTo-RegistrationNumber 'PLATFORM_PORT' ([string]$EnvValues['PLATFORM_PORT']).Trim()
        frontendPort      = ConvertTo-RegistrationNumber 'FRONTEND_PORT' ([string]$EnvValues['FRONTEND_PORT']).Trim()
        volumePrefix      = if ($volumePrefix) { $volumePrefix } else { $ProjectName }
        usesElasticsearch = [bool]$features.Elasticsearch
        usesRedis         = [bool]$features.Redis
    }
}

function Write-StackRegistration {
    # Writes the registration into the services folder: UTF-8 without BOM, to <file>.tmp and then renamed over the file,
    # so a reader never sees a half-written one.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][pscustomobject]$Registration
    )

    $path = Get-StackRegistryPath -ServicesFolder $ServicesFolder -ProjectName $Registration.project
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
    $content = [ordered]@{}
    foreach ($property in $script:StackRegistrationProperties) {
        $content[$property] = $Registration.$property
    }
    $text = (ConvertTo-Json -InputObject $content) + "`n"
    $temporaryPath = "$path.tmp"
    [System.IO.File]::WriteAllText($temporaryPath, $text, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::Move($temporaryPath, $path, $true)
}

function Remove-StackRegistration {
    # Deletes the project's registration; $true when there was one.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $path = Get-StackRegistryPath -ServicesFolder $ServicesFolder -ProjectName $ProjectName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $false
    }
    Remove-Item -LiteralPath $path -Force
    $true
}

function Read-StackRegistration {
    # One registration file as an object with Stale. A file that can't be trusted (not JSON, not an object, another
    # schema, a property missing) is Stale with Error, named after its file, so the stack's other files still read.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.IO.FileInfo]$File
    )

    $unreadable = {
        param([string]$Reason)

        [pscustomobject]@{ project = $File.BaseName; folder = ''; Stale = $true; Error = "$($File.FullName): $Reason" }
    }
    try {
        $registration = [System.IO.File]::ReadAllText($File.FullName) | ConvertFrom-Json -ErrorAction Stop
    }
    catch [System.ArgumentException], [System.IO.IOException], [System.UnauthorizedAccessException] {
        return & $unreadable $_.Exception.Message
    }
    if ($registration -isnot [pscustomobject]) {
        return & $unreadable 'the file is not a JSON object.'
    }
    $names = @($registration.PSObject.Properties.Name)
    $missing = @($script:StackRegistrationProperties | Where-Object { $names -cnotcontains $_ })
    if ($registration.schema -ne $script:StackRegistrySchema) {
        return & $unreadable "unsupported schema '$($registration.schema)'; expected $($script:StackRegistrySchema)."
    }
    if ($missing) {
        return & $unreadable "missing $($missing -join ', ')."
    }
    if ([string]::IsNullOrWhiteSpace([string]$registration.folder)) {
        return & $unreadable 'folder is empty.'
    }

    $isStale = -not (Test-Path -LiteralPath $registration.folder -PathType Container)
    Add-Member -InputObject $registration -NotePropertyName 'Stale' -NotePropertyValue $isStale
    $registration
}

function Get-StackRegistrations {
    # Every registration in <services folder>/stacks, each with Stale (its folder is gone). No stacks folder: none.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder
    )

    $stacksFolder = Join-Path $ServicesFolder 'stacks'
    if (-not (Test-Path -LiteralPath $stacksFolder -PathType Container)) {
        return , [pscustomobject[]]@()
    }
    $files = Get-ChildItem -LiteralPath $stacksFolder -Filter '*.json' -File | Sort-Object -Property Name
    , [pscustomobject[]]@($files | ForEach-Object { Read-StackRegistration -File $_ })
}

function Get-FreeRedisDatabase {
    # P15: the lowest index 0-15 that no non-stale registration of another project uses; $null when all 16 are taken.
    [CmdletBinding()]
    [OutputType([System.Nullable[int]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    $used = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($registration in $Registrations) {
        if (-not $registration.Stale -and $registration.project -cne $ProjectName) {
            $null = $used.Add([int]$registration.redisDatabase)
        }
    }
    foreach ($index in 0..15) {
        if (-not $used.Contains($index)) {
            return $index
        }
    }
    $null
}

function Open-StackRegistryLock {
    # The exclusive lock that serializes the platform stacks' starts against one services folder (P15): each reads the
    # registry, picks the lowest free Redis database and registers it, and two at once would pick the same one. It is
    # <services folder>/stacks/.lock opened with no sharing, which the operating system frees when the holder dies, a
    # killed start included. A held lock is retried -Attempts times, -DelayMilliseconds apart. Returns the open
    # FileStream: the caller disposes it once the registration is written. Throws InvalidOperationException when
    # another start still holds it. It creates stacks/, so the caller checks first that the folder is a services stack.
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [ValidateRange(1, 1000)][int]$Attempts = 20,
        [ValidateRange(0, 60000)][int]$DelayMilliseconds = 250
    )

    $stacksFolder = Join-Path $ServicesFolder 'stacks'
    $null = New-Item -ItemType Directory -Path $stacksFolder -Force
    $path = Join-Path $stacksFolder '.lock'
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            return [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            if ($attempt -lt $Attempts) {
                Start-Sleep -Milliseconds $DelayMilliseconds
            }
        }
    }
    throw [System.InvalidOperationException]::new("another start is registering a stack in $ServicesFolder; try again")
}

function Get-IsolationConflicts {
    # The S9 clashes of $Registration with the other registered stacks and with the services stack's volume prefix, one
    # message per clash. A stale entry and the registration of the same project are skipped, so start run again doesn't
    # clash with itself.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Registration,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][pscustomobject[]]$Others,
        [Parameter(Mandatory, Position = 2)][string]$ServicesVolumePrefix
    )

    $messages = [System.Collections.Generic.List[string]]::new()
    foreach ($other in $Others) {
        if ($other.Stale -or $other.project -ceq $Registration.project) {
            continue
        }
        foreach ($isolation in $script:IsolationKeys) {
            $own = [string]$Registration.($isolation.Property)
            $theirs = [string]$other.($isolation.Property)
            $comparison = if ($isolation.IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
            if ([string]::Equals($own, $theirs, $comparison)) {
                $messages.Add("$($isolation.Key) '$own' is already used by the stack '$($other.project)' ($($other.folder)). Set another $($isolation.Key) in .env.")
            }
        }
    }
    if ([string]$Registration.volumePrefix -ceq $ServicesVolumePrefix) {
        $messages.Add("VOLUME_PREFIX '$($Registration.volumePrefix)' is the services stack's own prefix. Set another VOLUME_PREFIX in .env.")
    }
    , $messages.ToArray()
}
