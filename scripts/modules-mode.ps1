# Who decides about the modules of the Docker platform (D13), saved in COMPOSE_FILE:
#   admin    platform-modules-sync.yml is listed: the modules are on a volume, and what the admin UI did wins.
#   package  modules-package.yml is listed: the platform uses the modules of its image, which come from the package manifest.
# A folder from before the modes lists neither. A list without the Docker platform can hold only the package marker.
# Needs compose-files.ps1, env-file.ps1 and release-channel.ps1.

$script:ComposeModulesPackageFile = Get-ComposeFileName 'modules-package.yml'
$script:ComposeModulesSyncFile = Get-ComposeFileName 'platform-modules-sync.yml'

function Get-ModulesMode {
    # 'admin', 'package', or '' when the list has saved none.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][string[]]$ComposeFiles)

    if ($ComposeFiles -ccontains $script:ComposeModulesPackageFile) { return 'package' }
    if ($ComposeFiles -ccontains $script:ComposeModulesSyncFile) { return 'admin' }
    ''
}

function Get-DefaultModulesMode {
    # The user wrote the module list of the custom channel, so it decides there.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][psobject]$Channel)

    if ($Channel.Kind -eq 'custom') { 'package' } else { 'admin' }
}

function Update-ModulesMode {
    # Saves the mode in COMPOSE_FILE, once the release channel is known: -modulesManagedBy of $Bound, else -SavedMode, else
    # the default of the channel when it is the folder's first one, else admin (a 2.0 folder from before the modes).
    # -SavedMode is Get-ModulesMode of the .env as the run found it: every normalization since lists the sync file for a
    # Docker platform, which is no choice of the user's. While the channel is unknown the file is taken out again, so that the
    # next run still finds no choice.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Document,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Bound,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SavedMode,
        [Parameter(Mandatory)][bool]$IsFirstChannel
    )

    $envValues = Get-EnvTable -Document $Document
    $role = Get-StackRole -EnvValues $envValues
    $files = Get-EnvComposeFiles $Document
    if ($role -ceq 'services' -or $files.Count -eq 0) {
        return
    }
    $channel = ConvertTo-ReleaseChannel -Value ([string]$envValues['RELEASE_CHANNEL'])
    $mode = if ($Bound.Keys -contains 'modulesManagedBy') { ([string]$Bound['modulesManagedBy']).ToLowerInvariant() }
    elseif ($SavedMode) { $SavedMode }
    elseif (-not $channel) { '' }
    elseif ($IsFirstChannel) { Get-DefaultModulesMode $channel }
    else { 'admin' }

    if ($mode -ceq (Get-ModulesMode $files)) {
        return
    }
    $files = if ($mode) {
        Set-ComposeFeature -ComposeFiles $files -Feature packageModules -Enabled ($mode -ceq 'package') -Role $role
    }
    else {
        [string[]]@($files | Where-Object { $_ -cne $script:ComposeModulesSyncFile })
    }
    Set-EnvValue -Document $Document -Key 'COMPOSE_FILE' -Value (ConvertTo-ComposeFileValue $files (Get-ComposeSeparator $Document))
}

function Get-PackageSourceName {
    # The file in which the user lists the platform's modules. On the custom channel it is their own manifest: build.ps1
    # overwrites vc-package.json with it.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$EnvValues)

    $channel = ConvertTo-ReleaseChannel -Value ([string]$EnvValues['RELEASE_CHANNEL'])
    if ($channel -and $channel.Kind -eq 'custom') {
        return "$($EnvValues['CUSTOM_PACKAGES_JSON']) (CUSTOM_PACKAGES_JSON)"
    }
    'vc-package.json'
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

# The modules in the record of modules-sync whose folder is gone or empty: the test of the sync itself. Run in the platform
# container; a modules folder of MODULE_SOURCE_PATHS covers the volume and its record.
$script:UninstalledModulesShell = @'
cd /opt/virtocommerce/platform/modules && [ -f .start-local-image ] || exit 0
tail -n +2 .start-local-image | while read -r name version; do [ -n "$(ls -A "$name" 2>/dev/null)" ] || echo "$name"; done
'@

function Get-UninstalledModuleIds {
    # The modules of the image that the admin UI uninstalled, as the running Docker platform sees them (admin mode). A
    # module's folder is named by its id. None, with a warning, when Docker gives no answer. Run it in the solution folder.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $listed = Invoke-NativeWithin docker 'compose', 'exec', '-T', $script:PlatformServiceName, 'bash', '-c', $script:UninstalledModulesShell
    $problem = Get-NativeProblem 'docker compose exec' $listed
    if ($problem) {
        Write-Warning "Could not read which modules were uninstalled in the admin UI: $problem"
        return
    }
    $listed.Output
}

# "<id> <version>" of every module on the volume, once: modules-sync removes the file it leaves behind when it runs again.
$script:VolumeVersionsShell = @'
cd /platform-modules && [ ! -f .start-local-package ] || exit 0
shopt -s nullglob
for manifest in */module.manifest; do
  number=$(sed -n '/<version>/{s:.*<version>\([^<]*\)<.*:\1:p;q}' "$manifest")
  tag=$(sed -n '/<version-tag>/{s:.*<version-tag>\([^<]*\)<.*:\1:p;q}' "$manifest")
  echo "${manifest%%/*} $number${tag:+-$tag}"
done
touch .start-local-package
'@

function Get-PackageSwitchWarnings {
    # What the first start in package mode changes for a stack that the admin UI managed: the modules that go back to an older
    # version, and the ones that are not used any more. The versions of the package win (D13), so these are warnings. Nothing
    # when there is no modules volume. -SourceModuleIds: the *.Web folders mounted over the image's modules.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$VolumeName,
        [Parameter(Mandatory)][string]$Image,
        [Parameter(Mandatory)][string]$PackageManifestPath,
        [Parameter(Mandatory)][string]$PackageSource,
        [string[]]$SourceModuleIds = @()
    )

    $package = Read-PackageManifest $PackageManifestPath
    # Asked first: `docker run -v` would create a volume that does not exist.
    if (-not $package -or (Get-NativeProblem 'docker volume inspect' (Invoke-NativeWithin docker 'volume', 'inspect', $VolumeName))) {
        return
    }
    $listed = Invoke-NativeWithin docker 'run', '--rm', '--network', 'none', '-v', "${VolumeName}:/platform-modules", '--entrypoint', 'bash', $Image, '-c', $script:VolumeVersionsShell -TimeoutSeconds 60
    $problem = Get-NativeProblem 'docker run' $listed
    if ($problem) {
        return "start could not compare the modules that the admin UI managed with the package, so it does not say which ones go back to an older version: $problem"
    }
    $installed = [ordered]@{}
    foreach ($line in $listed.Output) {
        $id, $version = $line -split ' ', 2
        if ($SourceModuleIds -notcontains $id) {
            $installed[$id] = $version
        }
    }
    $downgrades = @(Get-PackageManifestDowngrades -Before ([pscustomobject]@{ PlatformVersion = $package.PlatformVersion; Modules = $installed }) -After $package)
    if ($downgrades.Count -gt 0) {
        "These modules go back to the older versions of the package: $($downgrades -join ', '). The database was migrated to the newer versions, and the older ones may not run on it. To keep the newer ones, set them in $PackageSource and run ./build.ps1."
    }
    $unused = @($installed.Keys | Where-Object { -not $package.Modules.Contains($_) })
    if ($unused.Count -gt 0) {
        "The package does not list these modules, so the platform does not use them any more: $($unused -join ', '). To use them, add them to $PackageSource and run ./build.ps1, or go back with ./start.ps1 -modulesManagedBy admin."
    }
}
