# Who decides about the modules of the Docker platform (D13), saved in COMPOSE_FILE as one of three markers:
#   modules-admin.yml      admin: the modules are on a volume (platform-modules-sync.yml), and what the admin UI did wins.
#   modules-package.yml    package: the platform uses the modules of its image, which come from the package manifest.
#   modules-undecided.yml  the release channel, which sets the default, is not known yet. Every new list starts with it.
# A 2.0 folder from before the modes has none of them, and stays in admin mode.
# The functions use the other libraries that _init.ps1 loads.

function Get-ModulesMode {
    # 'admin', 'package', 'undecided', or '' when the list has saved none.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles)

    if ($ComposeFiles -ccontains $script:ComposeModulesPackageFile) { return 'package' }
    if ($ComposeFiles -ccontains $script:ComposeModulesAdminFile -or $ComposeFiles -ccontains $script:ComposeModulesSyncFile) { return 'admin' }
    if ($ComposeFiles -ccontains $script:ComposeModulesUndecidedFile) { return 'undecided' }
    ''
}

function Set-ComposeModulesMode {
    # The list with one mode in place of the one it has.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles,
        [Parameter(Mandatory, Position = 1)][ValidateSet('admin', 'package', 'undecided')][string]$Mode,
        [ValidateSet('', 'platform', IgnoreCase = $false)][AllowEmptyString()][string]$Role = ''
    )

    $modeFiles = $script:ComposeModulesAdminFile, $script:ComposeModulesPackageFile, $script:ComposeModulesUndecidedFile, $script:ComposeModulesSyncFile
    $files = @($ComposeFiles | Where-Object { $modeFiles -cnotcontains $_ }) + (Get-ComposeFileName "modules-$($Mode.ToLowerInvariant()).yml")
    Update-ComposeFileListKeepingState -ComposeFiles $files -Previous $ComposeFiles -Role $Role
}

function Get-DefaultModulesMode {
    # The user wrote the module list of the custom channel, so it decides there.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][psobject]$Channel)

    if ($Channel.Kind -eq 'custom') { 'package' } else { 'admin' }
}

function Update-ModulesMode {
    # Saves the mode in COMPOSE_FILE: -modulesManagedBy of $Bound, else the saved one, else the default of the release
    # channel once it is known. A list without a mode is a 2.0 folder's from before the modes, which stays admin, or one the
    # user wrote before the first install or build (-IsPrepared), which gets the default. Later changes of the channel change
    # nothing: that would drop the modules of the admin UI.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Document,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Bound,
        [switch]$IsPrepared
    )

    $envValues = Get-EnvTable -Document $Document
    $role = Get-StackRole -EnvValues $envValues
    if ($role -ceq 'services') {
        return
    }
    $files = Get-EnvComposeFiles $Document
    $isChosen = $Bound.Keys -contains 'modulesManagedBy'
    if ($files.Count -eq 0) {
        if ($isChosen) {
            Write-Warning '-modulesManagedBy was not saved, because COMPOSE_FILE is still empty: pass it again with the next run.'
        }
        return
    }

    $saved = Get-ModulesMode $files
    $isOpen = $saved -ceq 'undecided' -or (-not $saved -and $IsPrepared)
    $channel = ConvertTo-ReleaseChannel -Value ([string]$envValues['RELEASE_CHANNEL'])
    $mode = if ($isChosen) { ([string]$Bound['modulesManagedBy']).ToLowerInvariant() }
    elseif ($isOpen -and $channel) { Get-DefaultModulesMode $channel }
    elseif ($isOpen) { 'undecided' }
    elseif ($saved) { $saved }
    else { 'admin' }

    if ($mode -cne $saved) {
        $files = Set-ComposeModulesMode -ComposeFiles $files -Mode $mode -Role $role
        Set-EnvValue -Document $Document -Key 'COMPOSE_FILE' -Value (ConvertTo-ComposeFileValue $files (Get-ComposeSeparator $Document))
    }
}

function Test-CustomChannel {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues)

    $channel = ConvertTo-ReleaseChannel -Value ([string]$EnvValues['RELEASE_CHANNEL'])
    [bool]($channel -and $channel.Kind -eq 'custom')
}

function Get-PackageSourceName {
    # The file in which the user lists the platform's modules. On the custom channel it is their own manifest: build.ps1
    # overwrites vc-package.json with it. A URL is not shown: it may hold a token.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues)

    if (-not (Test-CustomChannel -EnvValues $EnvValues)) {
        return 'vc-package.json'
    }
    $source = ([string]$EnvValues['CUSTOM_PACKAGES_JSON']).Trim()
    if ($source -match '^https?://') { 'your package manifest (CUSTOM_PACKAGES_JSON)' } else { "$source (CUSTOM_PACKAGES_JSON)" }
}

function Get-ModulesModeNote {
    # One line for a build: what the package mode means, and the other mode when the one in use is not the channel's default
    # (a changed channel never switches it). $null for the admin mode where it is the default, and with -IsChosen (this run
    # got -modulesManagedBy) for the part about the other mode.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][psobject]$Document,
        [switch]$IsChosen
    )

    $envValues = Get-EnvTable -Document $Document
    $mode = Get-ModulesMode (Get-EnvComposeFiles $Document)
    $source = Get-PackageSourceName -EnvValues $envValues
    $isDefault = $mode -ceq (Get-DefaultModulesMode (ConvertTo-ReleaseChannel -Value ([string]$envValues['RELEASE_CHANNEL'])))
    if ($mode -ceq 'package') {
        $note = "The modules follow ${source}: change them there and run ./build.ps1. What the admin UI installs, updates or uninstalls is lost with the container."
        if (-not $isDefault -and -not $IsChosen) {
            $note += ' To let the admin UI decide instead, run ./start.ps1 -modulesManagedBy admin.'
        }
        return $note
    }
    if ($mode -ceq 'admin' -and -not $isDefault -and -not $IsChosen) {
        return "The admin UI still decides about the modules it changed. To let $source decide about all of them instead, run ./start.ps1 -modulesManagedBy package."
    }
    $null
}

# The two scripts below run in Linux containers. A Windows checkout can have CRLF line ends, which bash does not take.

# The modules in the record of modules-sync whose folder is gone or empty: the test of the sync itself.
$script:UninstalledModulesShell = (@'
set -eo pipefail
cd MODULES
[ -f .start-local-image ] || exit 0
tail -n +2 .start-local-image | while read -r name version; do
  files=
  if [ -d "$name" ]; then files=$(ls -A "$name"); fi
  [ -n "$files" ] || echo "$name"
done
'@).Replace('MODULES', $script:PlatformModulesTarget).Replace("`r", '')

# "<id> <version>" of every module on the volume, until Set-PackageSwitchReported.
$script:VolumeVersionsShell = (@'
set -eo pipefail
cd /platform-modules
[ ! -f .start-local-package ] || exit 0
shopt -s nullglob
for manifest in */module.manifest; do
  number=$(sed -n '/<version>/{s:.*<version>\([^<]*\)<.*:\1:p;q}' "$manifest")
  tag=$(sed -n '/<version-tag>/{s:.*<version-tag>\([^<]*\)<.*:\1:p;q}' "$manifest")
  echo "${manifest%%/*} $number${tag:+-$tag}"
done
'@).Replace("`r", '')

function Get-UninstalledModuleIds {
    # The modules of the image that the admin UI uninstalled, as the running Docker platform sees them (admin mode). A
    # module's folder is named by its id. $null, with a warning, when Docker gives no answer: unknown is not none. Run it in
    # the solution folder.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $listed = Invoke-NativeWithin docker 'compose', 'exec', '-T', $script:PlatformServiceName, 'bash', '-c', $script:UninstalledModulesShell
    $problem = Get-NativeProblem 'docker compose exec' $listed
    if ($problem) {
        Write-Warning "Could not read which modules were uninstalled in the admin UI: $problem"
        return $null
    }
    , [string[]]@($listed.Output)
}

function Get-ModulesSyncResult {
    # What the last run of modules-sync printed, and whether it failed: [pscustomobject]@{ Lines; Failed }. Docker keeps the
    # output of earlier runs of the container too. No lines when Docker does not say. Run it in the solution folder.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $state = Get-ServiceState 'modules-sync'
    if ($state.Problem) {
        return [pscustomobject]@{ Lines = [string[]]@(); Failed = $false }
    }
    $exit = Invoke-NativeWithin docker 'inspect', '--format', '{{.State.ExitCode}}', $state.Id
    $log = Invoke-NativeWithin docker 'compose', 'logs', '--no-log-prefix', '--since', $state.StartedAt, 'modules-sync'
    [pscustomobject]@{
        Lines  = [string[]]@(@($log.Output) + @($log.ErrorOutput) | Where-Object { $_ })
        Failed = $state.Status -ceq 'exited' -and -not $exit.Problem -and "$($exit.Output)".Trim() -cne '0'
    }
}

function Get-PackageSwitchReport {
    # What the first start in package mode changes for a stack that the admin UI managed, as [pscustomobject]@{ Warnings;
    # IsCompared }: the modules that go back to an older version, the ones whose versions cannot be compared, and the ones that
    # are not used any more. The versions of the package win (D13), so these are warnings. IsCompared: the versions were read
    # and compared, so Set-PackageSwitchReported may follow once the warnings are printed. No warning when there is no modules
    # volume, or when an earlier start has reported. -Package is Read-PackageManifest's, $null when there is none.
    # -SourceModuleIds: the *.Web folders mounted over the image's modules.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][string]$Image,
        [Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues,
        [AllowNull()][psobject]$Package,
        [string[]]$SourceModuleIds = @()
    )

    $report = { param([string[]]$Warnings = @(), [bool]$IsCompared = $false) [pscustomobject]@{ Warnings = [string[]]@($Warnings); IsCompared = $IsCompared } }
    $notCompared = { param([string]$Why) & $report "start could not compare the modules that the admin UI managed with the package, so it does not say which ones go back to an older version: $Why" }

    # Asked first: `docker run -v` would create a volume that does not exist.
    $problem = Get-NativeProblem 'docker volume inspect' (Invoke-NativeWithin docker 'volume', 'inspect', $VolumeName)
    if ($problem -like '*no such volume*') {
        return & $report
    }
    if ($problem) {
        return & $notCompared $problem
    }
    $listed = Invoke-NativeWithin docker 'run', '--rm', '--network', 'none', '-v', "${VolumeName}:/platform-modules:ro", '--entrypoint', 'bash', $Image, '-c', $script:VolumeVersionsShell -TimeoutSeconds 60
    $problem = Get-NativeProblem 'docker run' $listed
    if ($problem) {
        return & $notCompared $problem
    }
    if (@($listed.Output).Count -eq 0) {
        return & $report
    }
    if (-not $Package) {
        return & $notCompared 'there is no usable vc-package.json in the folder. To have one, delete the broken file, if there is one, and run ./build.ps1.'
    }

    $installed = [ordered]@{}
    $unused = [System.Collections.Generic.List[string]]::new()
    $unknown = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $listed.Output) {
        $id, $version = $line -split ' ', 2
        if ($SourceModuleIds -contains $id) {
            continue
        }
        if (-not $Package.Modules.Contains($id)) {
            $unused.Add($id)
            continue
        }
        $installed[$id] = $version
        $packaged = $Package.Modules[$id]
        $parsed = $null
        if ($version -cne $packaged -and @($version, $packaged | Where-Object { -not [System.Management.Automation.SemanticVersion]::TryParse($_, [ref]$parsed) }).Count -gt 0) {
            $unknown.Add("$id $version -> $packaged")
        }
    }

    $source = Get-PackageSourceName -EnvValues $EnvValues
    # `vc-build update` sets the versions in vc-package.json to the channel's, so only a manifest of the user's own keeps one.
    $keep = if (Test-CustomChannel -EnvValues $EnvValues) { "set them in $source and run ./build.ps1" } else { 'let the admin UI decide again (./start.ps1 -modulesManagedBy admin), or build from a package manifest of your own (the custom channel)' }
    # The platform's version is not the volume's business: the same one on both sides compares equal.
    $before = [pscustomobject]@{ PlatformVersion = $Package.PlatformVersion; Modules = $installed }
    $downgrades = @(Get-PackageManifestDowngrades -Before $before -After $Package)
    $warnings = @(
        if ($downgrades.Count -gt 0) {
            "These modules go back to the older versions of the package: $($downgrades -join ', '). The database was migrated to the newer versions, and the older ones may not run on it. To keep the newer ones, $keep."
        }
        if ($unknown.Count -gt 0) {
            "start cannot tell whether these modules go back to an older version: $($unknown -join ', ')."
        }
        if ($unused.Count -gt 0) {
            "The package does not list these modules, so the platform does not use them any more: $($unused -join ', '). To use them, add them to $source and run ./build.ps1, or go back with ./start.ps1 -modulesManagedBy admin."
        }
    )
    & $report $warnings $true
}

function Set-PackageSwitchReported {
    # Notes on the volume that the switch was reported, so that later starts do not repeat it. modules-sync removes the note
    # when the admin UI decides again. When it cannot be written, the next start reports once more.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][string]$Image
    )

    $null = Invoke-NativeWithin docker 'run', '--rm', '--network', 'none', '-v', "${VolumeName}:/platform-modules", '--entrypoint', 'touch', $Image, '/platform-modules/.start-local-package' -TimeoutSeconds 60
}
