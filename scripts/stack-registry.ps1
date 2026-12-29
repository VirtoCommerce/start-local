# The stack registry (S10) and the isolation rules of a platform stack (S9, P15).
#
# Each platform stack writes <services folder>/stacks/<project>.json at start: its folder and the values that must be
# unique among the platform stacks. The file holds no secret. The S9 check, a platform stack's full remove and the
# lifecycle guards (S12) read the registry. An entry is Live, Stale (its folder is gone: reported, then ignored) or
# Unreadable (its file can't be trusted: not proven gone, so no check ignores it; Read-StackRegistration). The checks
# read the entries through Get-LiveRegistrations and Get-UnreadableRegistrations.

$script:StackRegistrySchema = 1

# The HResults of an exclusive lock that another process holds: EWOULDBLOCK on Linux (11) and macOS (35), as .NET reports
# the errno there; ERROR_SHARING_VIOLATION and ERROR_LOCK_VIOLATION on Windows (not checked on Windows yet).
$script:RegistryLockBusyHResults = @(11, 35, [int]0x80070020, [int]0x80070021)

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

# $script:IsolationKeys by .env key, the key matched with regard to case. Built in its own scope, so the loop variable
# stays out of the scope that loads this file.
$script:IsolationKeyByName = & {
    $map = [hashtable]::new([System.StringComparer]::Ordinal)
    foreach ($isolation in $script:IsolationKeys) {
        $map[$isolation.Key] = $isolation
    }
    $map
}

# The whole-number values of a registration: the .env key each comes from, and its range. The one rule for both sides:
# the writer (New-StackRegistration) refuses a value outside it, and the reader (Get-RegistrationValueProblem) reads such
# a file as Unreadable, so a start never writes a file the other stacks can't read. frontendPort 0 is apart: a stack with
# no storefront, which the writer records without reading FRONTEND_PORT.
$script:RegistrationNumberRanges = [ordered]@{
    redisDatabase = @{ Key = 'REDIS_DATABASE'; Minimum = 0; Maximum = 15 }
    platformPort  = @{ Key = 'PLATFORM_PORT'; Minimum = 1; Maximum = 65535 }
    frontendPort  = @{ Key = 'FRONTEND_PORT'; Minimum = 1; Maximum = 65535 }
}

function Get-StackRegistryFolder {
    # <services folder>/stacks: the registration files and the registry lock.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder
    )

    Join-Path $ServicesFolder 'stacks'
}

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
    Join-Path (Get-StackRegistryFolder -ServicesFolder $ServicesFolder) "$ProjectName.json"
}

function Test-RegistrationNumberText {
    # True when an .env value is a whole number in the range of the registration's -Property
    # ($script:RegistrationNumberRanges): digits only, no sign. The one check behind ConvertTo-RegistrationNumber and the
    # preflight's (Test-StackRoleValues).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Property,
        [Parameter(Position = 1)][AllowEmptyString()][AllowNull()][string]$Value
    )

    $range = $script:RegistrationNumberRanges[$Property]
    if (-not $range) {
        throw [System.ArgumentException]::new("'$Property' is not a whole-number property of a registration.", 'Property')
    }
    $number = 0
    [int]::TryParse($Value, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
    $number -ge $range.Minimum -and $number -le $range.Maximum
}

function ConvertTo-RegistrationNumber {
    # The .env value of a registration's whole-number -Property ($script:RegistrationNumberRanges) as an integer. A value
    # that isn't one, or lies outside the range (Test-RegistrationNumberText), is the user's mistake in .env:
    # InvalidOperationException naming its key.
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Property,
        [Parameter(Position = 1)][AllowEmptyString()][AllowNull()][string]$Value
    )

    if (-not (Test-RegistrationNumberText $Property $Value)) {
        $range = $script:RegistrationNumberRanges[$Property]
        throw [System.InvalidOperationException]::new("$($range.Key) in .env is '$Value'; expected a whole number from $($range.Minimum) to $($range.Maximum).")
    }
    [int]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Test-IsolationValueEqual {
    # True when two values of an S9 key clash, compared as $script:IsolationKeys says (with or without regard to case).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Key,
        [Parameter(Position = 1)][AllowEmptyString()][AllowNull()][string]$Left,
        [Parameter(Position = 2)][AllowEmptyString()][AllowNull()][string]$Right
    )

    $isolation = $script:IsolationKeyByName[$Key]
    if (-not $isolation) {
        throw [System.ArgumentException]::new("'$Key' is not an isolation key.", 'Key')
    }
    $comparison = if ($isolation.IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    [string]::Equals($Left, $Right, $comparison)
}

function New-StackRegistration {
    # The registration of the stack in $SolutionFolder, from an .env table (the merged one at start, the stack's own in
    # the preflight) and its compose file list. An empty isolation key takes its P11 default (Update-EnvForRole writes it
    # before Compose runs). An empty REDIS_DATABASE is recorded as 0: start fills it before registering (P15), and Compose
    # refuses it empty in a platform stack. A stack with no storefront publishes no FRONTEND_PORT: it is recorded as 0,
    # which clashes with nothing. VOLUME_PREFIX empty is the project name (Get-VolumePrefixValue).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$EnvValues,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 2)][string]$SolutionFolder,
        [Parameter(Mandatory, Position = 3)][string]$ProjectName
    )

    $redisDatabase = ([string]$EnvValues['REDIS_DATABASE']).Trim()
    $features = Get-ComposeFeatures -ComposeFiles $ComposeFiles

    [pscustomobject][ordered]@{
        schema            = $script:StackRegistrySchema
        project           = $ProjectName
        folder            = [System.IO.Path]::TrimEndingDirectorySeparator($PSCmdlet.GetUnresolvedProviderPathFromPSPath($SolutionFolder))
        dbName            = Get-IsolationValue -EnvValues $EnvValues -ProjectName $ProjectName -Key 'DB_NAME'
        searchScope       = Get-IsolationValue -EnvValues $EnvValues -ProjectName $ProjectName -Key 'SEARCH_SCOPE'
        redisChannel      = Get-IsolationValue -EnvValues $EnvValues -ProjectName $ProjectName -Key 'REDIS_CHANNEL'
        redisDatabase     = if ($redisDatabase) { ConvertTo-RegistrationNumber 'redisDatabase' $redisDatabase } else { 0 }
        platformHostname  = Get-IsolationValue -EnvValues $EnvValues -ProjectName $ProjectName -Key 'PLATFORM_HOSTNAME'
        platformPort      = ConvertTo-RegistrationNumber 'platformPort' ([string]$EnvValues['PLATFORM_PORT']).Trim()
        frontendPort      = if ($features.Frontend) { ConvertTo-RegistrationNumber 'frontendPort' ([string]$EnvValues['FRONTEND_PORT']).Trim() } else { 0 }
        volumePrefix      = Get-VolumePrefixValue -EnvValues $EnvValues -ProjectName $ProjectName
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

function Test-RegistrationWholeNumber {
    # True when a value read from a registration file is a whole number from -Minimum to -Maximum. ConvertFrom-Json reads
    # one as Int64; text, a fraction, a boolean or null is none.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Position = 0)][AllowNull()][object]$Value,
        [Parameter(Mandatory, Position = 1)][long]$Minimum,
        [Parameter(Mandatory, Position = 2)][long]$Maximum
    )

    ($Value -is [int] -or $Value -is [long]) -and $Value -ge $Minimum -and $Value -le $Maximum
}

function Get-RegistrationValueProblem {
    # Why a registration object that has every property can't be trusted, as one sentence; $null when every value has
    # its type and range. -FileProject is the project its file is named after.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Registration,
        [Parameter(Mandatory, Position = 1)][string]$FileProject
    )

    if ($Registration.project -isnot [string] -or $Registration.project -cne $FileProject) {
        return "project is '$($Registration.project)', not the file's name '$FileProject'."
    }
    foreach ($property in 'folder', 'dbName', 'searchScope', 'redisChannel', 'platformHostname', 'volumePrefix') {
        if ($Registration.$property -isnot [string] -or [string]::IsNullOrWhiteSpace($Registration.$property)) {
            return "$property is '$($Registration.$property)', not a text that is set."
        }
    }
    # Fully qualified: on Windows a rooted 'C:foo' or '\foo' would resolve against the current drive or folder.
    if (-not [System.IO.Path]::IsPathFullyQualified($Registration.folder)) {
        return "folder is '$($Registration.folder)', not a full path."
    }
    foreach ($property in $script:RegistrationNumberRanges.Keys) {
        $range = $script:RegistrationNumberRanges[$property]
        $value = $Registration.$property
        # frontendPort 0: a stack with no storefront (New-StackRegistration).
        $noStorefront = $property -ceq 'frontendPort' -and (Test-RegistrationWholeNumber $value 0 0)
        if (-not $noStorefront -and -not (Test-RegistrationWholeNumber $value $range.Minimum $range.Maximum)) {
            $minimum = if ($property -ceq 'frontendPort') { 0 } else { $range.Minimum }
            return "$property is '$value', not a whole number from $minimum to $($range.Maximum)."
        }
    }
    foreach ($property in 'usesElasticsearch', 'usesRedis') {
        if ($Registration.$property -isnot [bool]) {
            return "$property is '$($Registration.$property)', not true or false."
        }
    }
    $null
}

function Read-StackRegistration {
    # One registration file as an object with State (S10):
    #   Live:       readable, every value of its type, and its folder exists.
    #   Stale:      readable, and its folder is gone: reported, then ignored.
    #   Unreadable: a file that can't be trusted (not JSON, not an object, another schema, a property missing, of the
    #               wrong type or out of range, a project that is not the file's name). Its stack may still run and hold
    #               data on the servers, so no check may ignore it. It has Error ("<file>: <reason>"), the project of its
    #               file name, an empty folder, and no other value.
    # Only a Live entry's values count (Get-LiveRegistrations).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][System.IO.FileInfo]$File
    )

    $unreadable = {
        param([string]$Reason)

        [pscustomobject]@{ project = $File.BaseName; folder = ''; State = 'Unreadable'; Error = "$($File.FullName): $Reason" }
    }
    try {
        $registration = [System.IO.File]::ReadAllText($File.FullName) | ConvertFrom-Json -ErrorAction Stop
    }
    # InvalidOperationException: an empty key, or two keys that differ only in case.
    catch [System.ArgumentException], [System.InvalidOperationException], [System.IO.IOException], [System.UnauthorizedAccessException] {
        return & $unreadable $_.Exception.Message
    }
    if ($registration -isnot [System.Management.Automation.PSCustomObject]) {
        return & $unreadable 'the file is not a JSON object.'
    }
    if (-not (Test-RegistrationWholeNumber $registration.schema $script:StackRegistrySchema $script:StackRegistrySchema)) {
        return & $unreadable "unsupported schema '$($registration.schema)'; expected $($script:StackRegistrySchema)."
    }
    $names = @($registration.PSObject.Properties.Name)
    $missing = @($script:StackRegistrationProperties | Where-Object { $names -cnotcontains $_ })
    if ($missing) {
        return & $unreadable "missing $($missing -join ', ')."
    }
    $problem = Get-RegistrationValueProblem -Registration $registration -FileProject $File.BaseName
    if ($problem) {
        return & $unreadable $problem
    }

    $state = if (Test-Path -LiteralPath $registration.folder -PathType Container) { 'Live' } else { 'Stale' }
    Add-Member -InputObject $registration -NotePropertyName 'State' -NotePropertyValue $state
    $registration
}

function Get-UnreadableRegistrations {
    # The registrations whose file can't be read (State Unreadable, Read-StackRegistration), in the order given; with
    # -ExceptProject, not that project's own (named after its file), which its start writes again.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [string]$ExceptProject
    )

    , [pscustomobject[]]@($Registrations | Where-Object { $_.State -ceq 'Unreadable' -and (-not $ExceptProject -or $_.project -cne $ExceptProject) })
}

function Get-LiveRegistrations {
    # The registrations whose values count (State Live, Read-StackRegistration), in the order given; with -ExceptProject,
    # not that project's own. A stale one is ignored, and an unreadable one holds no values: each caller refuses it apart
    # (Get-PlatformRegistrationErrors in start's preflight; Get-UnreadableRegistrationsError in stop and remove, which
    # -ignoreStacks overrides for a services stack), and Get-RemovalPlan keeps a services folder's nested platform folders
    # by their own .env as well (Get-NestedPlatformFolders).
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [string]$ExceptProject
    )

    , [pscustomobject[]]@($Registrations | Where-Object { $_.State -ceq 'Live' -and (-not $ExceptProject -or $_.project -cne $ExceptProject) })
}

function Get-StackRegistrations {
    # Every registration in <services folder>/stacks, each with State: Live, Stale (its folder is gone) or Unreadable
    # (Read-StackRegistration). No stacks folder: none.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder
    )

    $stacksFolder = Get-StackRegistryFolder -ServicesFolder $ServicesFolder
    if (-not (Test-Path -LiteralPath $stacksFolder -PathType Container)) {
        return , [pscustomobject[]]@()
    }
    $files = Get-ChildItem -LiteralPath $stacksFolder -Filter '*.json' -File | Sort-Object -Property Name
    , [pscustomobject[]]@($files | ForEach-Object { Read-StackRegistration -File $_ })
}

function Get-FreeRedisDatabase {
    # P15: the lowest index 0-15 that no Live registration of another project that uses Redis holds; $null when all 16
    # are taken. A stack without Redis holds no index, as Get-IsolationConflicts compares them.
    [CmdletBinding()]
    [OutputType([System.Nullable[int]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName
    )

    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $others = Get-LiveRegistrations -Registrations $Registrations -ExceptProject $ProjectName
    $used = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($registration in $others) {
        if ($registration.usesRedis) {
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
    # killed start included. A held lock is retried -Attempts times, -DelayMilliseconds apart: by default about 30
    # seconds, which covers a holder's preflight and certificate export; the first retry says once that it waits.
    # Returns the open FileStream: the caller disposes it once the registration is written. Throws
    # InvalidOperationException when another start still holds it, and at once when the file can't be opened for any
    # other reason (a read-only or full disk, no permission), each with the cause as the inner exception. It creates
    # stacks/, so the caller checks first that the folder is a services stack.
    [CmdletBinding()]
    [OutputType([System.IO.FileStream])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$ServicesFolder,
        [ValidateRange(1, 1000)][int]$Attempts = 120,
        [ValidateRange(0, 60000)][int]$DelayMilliseconds = 250
    )

    $stacksFolder = Get-StackRegistryFolder -ServicesFolder $ServicesFolder
    $null = New-Item -ItemType Directory -Path $stacksFolder -Force
    $path = Join-Path $stacksFolder '.lock'
    $cannotOpen = {
        param([System.Exception]$Cause)

        [System.InvalidOperationException]::new("The registry lock '$path' cannot be opened: $($Cause.Message) Check that $stacksFolder is writable, then run again.", $Cause)
    }
    $lastBusy = $null
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        try {
            return [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            if ($_.Exception.GetType() -ne [System.IO.IOException] -or $script:RegistryLockBusyHResults -notcontains $_.Exception.HResult) {
                throw (& $cannotOpen $_.Exception)
            }
            $lastBusy = $_.Exception
            if ($attempt -lt $Attempts) {
                if ($attempt -eq 1) {
                    Write-OutputStep "Waiting for another start to finish registering a stack in $ServicesFolder..."
                }
                Start-Sleep -Milliseconds $DelayMilliseconds
            }
        }
        catch [System.UnauthorizedAccessException] {
            throw (& $cannotOpen $_.Exception)
        }
    }
    throw [System.InvalidOperationException]::new("another start is registering a stack in $ServicesFolder; try again", $lastBusy)
}

function Get-IsolationConflicts {
    # The S9 clashes of $Registration with the other registered stacks and with the services stack's volume prefix, one
    # message per clash. Only Live entries count: a stale one is ignored, and an unreadable one holds no values (the
    # preflight refuses it apart: Get-PlatformRegistrationErrors). The registration of the same project is skipped, so
    # start run again doesn't clash with itself. REDIS_DATABASE clashes only between two stacks that use Redis, and
    # FRONTEND_PORT only between two that have a storefront (0 otherwise, New-StackRegistration).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][pscustomobject]$Registration,
        [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][pscustomobject[]]$Others,
        [Parameter(Mandatory, Position = 2)][string]$ServicesVolumePrefix
    )

    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $liveOthers = Get-LiveRegistrations -Registrations $Others -ExceptProject $Registration.project
    $messages = [System.Collections.Generic.List[string]]::new()
    foreach ($other in $liveOthers) {
        foreach ($isolation in $script:IsolationKeys) {
            if ($isolation.Key -ceq 'REDIS_DATABASE' -and -not ($Registration.usesRedis -and $other.usesRedis)) {
                continue
            }
            if ($isolation.Key -ceq 'FRONTEND_PORT' -and -not ($Registration.frontendPort -and $other.frontendPort)) {
                continue
            }
            $own = [string]$Registration.($isolation.Property)
            $theirs = [string]$other.($isolation.Property)
            if (Test-IsolationValueEqual $isolation.Key $own $theirs) {
                $messages.Add("$($isolation.Key) '$own' is already used by the stack '$($other.project)' ($($other.folder)). Set another $($isolation.Key) in .env.")
            }
        }
    }
    if ([string]$Registration.volumePrefix -ceq $ServicesVolumePrefix) {
        $messages.Add("VOLUME_PREFIX '$($Registration.volumePrefix)' is the services stack's own prefix. Set another VOLUME_PREFIX in .env.")
    }
    , $messages.ToArray()
}

function Get-RemovalOwnershipErrors {
    # S9, S12: why a platform stack's full remove must not drop the database, the index scope and the volumes its .env
    # names, one sentence each; none when they are its own. A Live registration of another project that holds the
    # DB_NAME, the SEARCH_SCOPE or the VOLUME_PREFIX (each compared as Test-IsolationValueEqual does) owns that data,
    # unless it registers this very folder (-SolutionFolder, compared as Get-PathComparison says): an earlier project name
    # of this stack, whose data is its own. An unreadable registration holds no values: the caller refuses it first
    # (Get-UnreadableRegistrationsError). The stack's own registration is about to go with it. -IndexScope empty: the
    # stack drops no index.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName,
        [Parameter(Mandatory, Position = 2)][string]$DbName,
        [Parameter(Position = 3)][AllowEmptyString()][AllowNull()][string]$IndexScope,
        [Parameter(Mandatory)][string]$SolutionFolder,
        [Parameter(Mandatory)][string]$VolumePrefix
    )

    $ownFolder = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($SolutionFolder))
    $comparison = Get-PathComparison
    # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
    $others = Get-LiveRegistrations -Registrations $Registrations -ExceptProject $ProjectName
    $messages = [System.Collections.Generic.List[string]]::new()
    foreach ($registration in $others) {
        $registeredFolder = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($registration.folder))
        if ([string]::Equals($registeredFolder, $ownFolder, $comparison)) {
            continue
        }
        $owner = Format-StackRegistration -Project $registration.project -Folder $registration.folder
        if (Test-IsolationValueEqual 'DB_NAME' $DbName $registration.dbName) {
            $messages.Add("DB_NAME '$DbName' in .env belongs to the registered stack $owner.")
        }
        if ($IndexScope -and (Test-IsolationValueEqual 'SEARCH_SCOPE' $IndexScope $registration.searchScope)) {
            $messages.Add("SEARCH_SCOPE '$IndexScope' in .env belongs to the registered stack $owner.")
        }
        if (Test-IsolationValueEqual 'VOLUME_PREFIX' $VolumePrefix $registration.volumePrefix) {
            $messages.Add("VOLUME_PREFIX '$VolumePrefix' in .env belongs to the registered stack $owner.")
        }
    }
    , $messages.ToArray()
}

function Get-RemovalMismatchErrors {
    # Why a platform stack's full remove would miss its own data: the DB_NAME or the SEARCH_SCOPE that its .env means (an
    # empty one means the project's default) is not the one of its own Live registration, which start wrote when it used
    # them. One sentence each, with the line that puts it right; none without such a registration. -IndexScope empty: the
    # stack drops no index.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][pscustomobject[]]$Registrations,
        [Parameter(Mandatory, Position = 1)][string]$ProjectName,
        [Parameter(Mandatory, Position = 2)][string]$DbName,
        [Parameter(Position = 3)][AllowEmptyString()][AllowNull()][string]$IndexScope
    )

    $own = $Registrations | Where-Object { $_.State -ceq 'Live' -and $_.project -ceq $ProjectName } | Select-Object -First 1
    $messages = @(
        if ($own -and -not (Test-IsolationValueEqual 'DB_NAME' $DbName $own.dbName)) {
            "DB_NAME in .env means the database '$DbName', but this stack is registered with '$($own.dbName)', which holds its data. Set DB_NAME=$($own.dbName) in .env."
        }
        if ($own -and $own.usesElasticsearch -and $IndexScope -and -not (Test-IsolationValueEqual 'SEARCH_SCOPE' $IndexScope $own.searchScope)) {
            "SEARCH_SCOPE in .env means the search scope '$IndexScope', but this stack is registered with '$($own.searchScope)', which holds its indexes. Set SEARCH_SCOPE=$($own.searchScope) in .env."
        }
    )
    , [string[]]$messages
}
