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
