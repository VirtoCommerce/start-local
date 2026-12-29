#Requires -Version 7.4
# Builds the platform and storefront Docker images for the solution folder's release channel. A services stack
# (STACK_ROLE=services) builds nothing: it has no platform, so it goes straight to "Start now?".
# Configuration lives in .env; the first-class parameters below are saved into it (SPEC §8). -solutionFolder and the
# per-run switches (-installSampleData, -nonInteractive, -start) are not.
param (
    [string]$solutionFolder = $PSScriptRoot,
    [string]$releaseChannel,
    [string]$customPackagesJson,
    [string]$customFrontendUrl,
    # Who decides about the platform's modules: admin (the admin UI) or package (the package manifest).
    [ValidateSet('admin', 'package')]
    [string]$modulesManagedBy,
    [Obsolete("Use -releaseChannel")]
    [string]$vcSolutionVersion,
    [switch]$installSampleData,
    [switch]$nonInteractive,
    # Start after the build without asking.
    [switch]$start
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/scripts/_init.ps1"

function Install-CustomPackageManifest {
    # Copies or downloads the custom package manifest to $DestinationPath and checks it is usable.
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$DestinationPath
    )

    if ($Source -match '^https?://') {
        # Neither the message nor an error shows the URL: it may hold a token.
        Write-Host 'Downloading the package manifest from the URL in CUSTOM_PACKAGES_JSON...' -ForegroundColor Yellow
        try {
            Invoke-WebRequest -Uri $Source -OutFile $DestinationPath -ErrorAction Stop
        }
        catch {
            throw [System.InvalidOperationException]::new("failed to download the package manifest from the URL in CUSTOM_PACKAGES_JSON: $($_.Exception.Message.Replace($Source, '<URL>'))")
        }
    }
    else {
        try {
            $resolvedSource = (Resolve-Path -LiteralPath $Source -ErrorAction Stop).Path
        }
        catch {
            throw [System.IO.FileNotFoundException]::new("custom package manifest not found at '$Source'.", $Source)
        }
        Copy-Item -LiteralPath $resolvedSource -Destination $DestinationPath -Force
    }

    # Verify the manifest is well-formed JSON and has the required fields
    try {
        $manifest = Get-Content -Raw -LiteralPath $DestinationPath | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw [System.FormatException]::new("custom package manifest at '$DestinationPath' is not valid JSON: $($_.Exception.Message)", $_.Exception)
    }
    if (-not $manifest.PlatformVersion) {
        throw [System.FormatException]::new("custom package manifest is missing required field 'PlatformVersion'.")
    }
    Write-Host "Custom manifest verified: PlatformVersion = $($manifest.PlatformVersion)" -ForegroundColor Green
    try {
        [void][System.Version]::Parse(($manifest.PlatformVersion -split '-', 2)[0])
    }
    catch {
        Write-Host "Warning: PlatformVersion '$($manifest.PlatformVersion)' may not be parseable by vc-build (System.Version expects numeric major.minor[.build[.revision]] before any prerelease suffix)." -ForegroundColor Yellow
    }
}

function Remove-FolderIfPresent {
    param([Parameter(Mandatory)][string]$Path)

    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

# The manifest path the user typed is relative to where they ran the script, not to the solution folder:
# resolve it before Push-Location so .env stores an absolute path. A relative value already in .env
# keeps resolving against the solution folder (Install-CustomPackageManifest runs after Push-Location).
$callerDirectory = (Get-Location).Path
if ($PSBoundParameters.ContainsKey('customPackagesJson')) {
    $PSBoundParameters['customPackagesJson'] = Resolve-ManifestSource ([string]$customPackagesJson) $callerDirectory
}

$solutionPath = (Resolve-Path -LiteralPath $solutionFolder -ErrorAction Stop).Path
Push-Location -LiteralPath $solutionPath
try {
    Invoke-StartLocalMigration $solutionPath | Out-Null

    $envPath = Join-Path $solutionPath '.env'
    if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
        Write-ScriptError "$envPath not found. Run install.ps1 first."
        exit 1
    }
    $document = Read-EnvFile -Path $envPath

    $isNonInteractive = Test-NonInteractive -Switch $nonInteractive.IsPresent -InputRedirected ([Console]::IsInputRedirected) -CiValue ([string]$env:CI)

    # The role's keys first (shared-services P16): the project name, the isolation keys and a platform stack's first
    # COMPOSE_FILE. Then the parameters, which apply to the list the role gave.
    $null = Update-EnvForRole -Document $document -SolutionFolder $solutionPath -Template (Read-EnvFile -Path (Get-EnvTemplatePath $solutionPath))
    $role = Get-StackRole -EnvValues (Get-EnvTable -Document $document)
    foreach ($warning in (Update-EnvFromOptions -Document $document -Bound $PSBoundParameters)) {
        Write-Warning $warning
    }
    # A platform stack that still has no list has no usable services stack: nothing below can build for it.
    if ($role -ceq 'platform' -and [string]::IsNullOrWhiteSpace((Get-EnvValue -Document $document -Key 'COMPOSE_FILE'))) {
        Write-EnvFile -Document $document -Path $envPath
        # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
        $roleErrors = Test-StackRoleValues -EnvValues (Get-EnvTable -Document $document) -SolutionFolder $solutionPath
        if ($roleErrors.Count -eq 0) {
            # Test-StackRoleValues leaves a services folder that is missing or no services stack to the stack check of start.
            $servicesFolder = Resolve-ServicesFolder -Value (Get-EnvValue -Document $document -Key 'SERVICES_FOLDER') -SolutionFolder $solutionPath
            $roleErrors = [string[]]@("SERVICES_FOLDER in .env is '$servicesFolder', which is not a services stack (its .env needs STACK_ROLE=services), so COMPOSE_FILE has no list to take. Set SERVICES_FOLDER to the folder of a services stack.")
        }
        foreach ($roleError in $roleErrors) {
            Write-ScriptError $roleError
        }
        exit 1
    }
    $missingKeys = Request-RequiredEnvKeys -Document $document -NonInteractive $isNonInteractive -BaseDirectory $callerDirectory
    # D13. The installer saves a mode in every folder, so a list without one is a checkout's: its user wrote .env before the first
    # build, or it was built before the modes.
    Update-ModulesMode -Document $document -Bound $PSBoundParameters -IsPrepared:(-not (Test-Path -LiteralPath (Get-PackageManifestPath -SolutionFolder $solutionPath) -PathType Leaf))
    Write-EnvFile -Document $document -Path $envPath
    if ($missingKeys.Count -gt 0) {
        Write-ScriptError "set $($missingKeys -join ', ') in $envPath, or pass the matching parameter."
        exit 1
    }

    # Shared-services P13: a services stack has no platform, no storefront and no image, so it needs no release channel, no
    # vc-build and no certificate export (start syncs none for it either): it goes straight to "Start now?".
    if ($role -cne 'services') {
        $channel = ConvertTo-ReleaseChannel -Value (Get-EnvValue -Document $document -Key 'RELEASE_CHANNEL')
        if (-not $channel) {
            Write-ScriptError "RELEASE_CHANNEL '$(Get-EnvValue -Document $document -Key 'RELEASE_CHANNEL')' is not a release channel. Use stable, stable:<N>, edge or custom."
            exit 1
        }
        $bundle = Get-BundleSpec -Channel $channel
        $features = Get-ComposeFeatures (Get-EnvComposeFiles $document)

        $stableJson = $null
        if ($channel.Kind -eq 'stable-n' -or ($features.Frontend -and $bundle.FrontendSource -eq 'bundle')) {
            $stableJson = Get-StableJson
        }
        if ($channel.Kind -eq 'stable-n' -and -not (Test-StableBundleKey $channel.Number $stableJson)) {
            Write-ScriptError "Stable $($channel.Number) is not listed in bundles/stable.json. Check RELEASE_CHANNEL."
            exit 1
        }

        $projectName = Get-SolutionProjectName -Document $document -SolutionFolder $solutionPath

        if ($features.Platform) {
            $backendDir = Join-Path $solutionPath 'backend'
            $publishDir = Join-Path $backendDir 'publish'
            $manifestPath = Get-PackageManifestPath -SolutionFolder $solutionPath
            $moduleSources = Get-ModuleSourceKind -Paths (Split-ModuleSourcePaths (Get-EnvValue -Document $document -Key 'MODULE_SOURCE_PATHS'))
            if ($moduleSources.Kind -ne 'modulesfolder') {
                # A whole modules folder takes the place of the image's modules and of the volume, so the mode changes nothing there.
                $modulesNote = Get-ModulesModeNote -Document $document -IsChosen:$PSBoundParameters.ContainsKey('modulesManagedBy')
                if ($modulesNote) {
                    Write-Host $modulesNote -ForegroundColor Yellow
                }
            }
            if (-not (Get-Command vc-build -CommandType Application, ExternalScript -ErrorAction Ignore)) {
                throw [System.InvalidOperationException]::new("'vc-build' is not on PATH. Install it with: dotnet tool install -g VirtoCommerce.GlobalTool")
            }
            # The manifest describes the image start compares the installed modules with: a build that fails puts the previous
            # one back. A later build, on any channel, must not go back to older versions: stable and edge update the
            # manifest to the channel, and custom replaces it with a copy of CUSTOM_PACKAGES_JSON.
            $previousManifest = if (Test-Path -LiteralPath $manifestPath -PathType Leaf) { [System.IO.File]::ReadAllBytes($manifestPath) }
            $update = $channel.Kind -ne 'custom' -and $null -ne $previousManifest
            $built = $false

            try {
                if ($channel.Kind -eq 'custom') {
                    Install-CustomPackageManifest -Source (Get-EnvValue -Document $document -Key 'CUSTOM_PACKAGES_JSON') -DestinationPath $manifestPath
                }
                Write-Host "Building backend ($($channel.Normalized))..." -ForegroundColor Yellow
                # A modules folder in MODULE_SOURCE_PATHS is bind-mounted over the image's modules, so vc-build installs into it (SPEC §7.3).
                $discoveryPath = Join-Path $publishDir 'modules'
                if ($moduleSources.Kind -eq 'modulesfolder') {
                    $discoveryPath = $moduleSources.Entries[0].Path
                    Write-Host "Installing the modules into $discoveryPath (MODULE_SOURCE_PATHS)." -ForegroundColor Yellow
                }
                $vcBuildArguments = @($channel, $manifestPath, $discoveryPath, (Join-Path $publishDir 'app_data/modules'), $publishDir)
                if ($update) {
                    # Not @(): it keeps the unary comma's wrapper, and vc-build then gets all the arguments as one string.
                    & vc-build (Get-VcBuildInstallArgs @vcBuildArguments -Update)
                    Assert-NativeSuccess 'vc-build update'
                }
                # The last build can be ahead of this one (an edge or custom build ahead of the stable bundle), and the
                # database is then migrated forward.
                if ($null -ne $previousManifest) {
                    $downgrades = @(Get-PackageManifestDowngrades -Before (ConvertFrom-PackageManifestJson ([System.Text.Encoding]::UTF8.GetString($previousManifest))) -After (Read-PackageManifest $manifestPath))
                    if ($downgrades.Count -gt 0) {
                        throw [System.InvalidOperationException]::new("$($channel.Normalized) would go back to older versions: $($downgrades -join ', '). Nothing was installed: the image, the modules and $manifestPath stay as they were. The database may not run on older versions; to build them anyway, delete $manifestPath and run ./build.ps1 again.")
                    }
                }
                & vc-build (Get-VcBuildInstallArgs @vcBuildArguments)
                Assert-NativeSuccess 'vc-build install'
                Write-Host '... Backend built successfully' -ForegroundColor Green

                Write-Host 'Building backend Docker image...' -ForegroundColor Yellow
                Save-PlatformDockerfile -Destination $backendDir
                docker build --no-cache -t "vc-platform:$projectName-latest" $backendDir
                Assert-NativeSuccess 'docker build of the platform image'
                Write-Host '... Backend Docker image built successfully' -ForegroundColor Green
                $built = $true
            }
            finally {
                Remove-FolderIfPresent $publishDir
                if (-not $built) {
                    Restore-PackageManifest -Path $manifestPath -Content $previousManifest
                }
            }
        }

        if ($features.Frontend) {
            $frontendDir = Join-Path $solutionPath 'frontend'
            $frontendZipPath = Join-Path $frontendDir 'frontend.zip'
            $frontendArtifactDir = Join-Path $frontendDir 'artifact'

            $frontendZipUrl = switch ($bundle.FrontendSource) {
                'bundle' { Get-BundleFrontendUrl $bundle.BundleKey $stableJson }
                'latest-release' { Get-LatestFrontendReleaseUrl }
                'custom' {
                    $customUrl = Get-EnvValue -Document $document -Key 'CUSTOM_FRONTEND_URL'
                    # Prompts only on an interactive run without -customFrontendUrl when .env has no URL yet (an interactive
                    # install reaches it too).
                    if ([string]::IsNullOrWhiteSpace($customUrl) -and -not $isNonInteractive -and -not $PSBoundParameters.ContainsKey('customFrontendUrl')) {
                        $customUrl = Read-Host 'Enter custom frontend ZIP URL (leave empty to use the latest vc-frontend GitHub release)'
                    }
                    if ([string]::IsNullOrWhiteSpace($customUrl)) { Get-LatestFrontendReleaseUrl } else { $customUrl.Trim() }
                }
            }

            try {
                Write-Host 'Downloading and extracting frontend files...' -ForegroundColor Yellow
                Remove-FolderIfPresent $frontendArtifactDir
                Invoke-FileDownload $frontendZipUrl $frontendZipPath 'the frontend'
                Expand-Archive -LiteralPath $frontendZipPath -DestinationPath $frontendArtifactDir
                Write-Host '... Frontend files downloaded and extracted' -ForegroundColor Green

                Write-Host 'Building frontend Docker image...' -ForegroundColor Yellow
                docker build -t "vc-frontend:$projectName-latest" $frontendDir
                Assert-NativeSuccess 'docker build of the storefront image'
                Write-Host '... Frontend Docker image built successfully' -ForegroundColor Green
            }
            finally {
                Remove-FolderIfPresent $frontendZipPath
                Remove-FolderIfPresent $frontendArtifactDir
            }
        }

        if ($features.Https) {
            Write-Host 'Exporting the development certificate...' -ForegroundColor Yellow
            $certsDirectory = Get-DevCertificateFolder -SolutionFolder $solutionPath
            if (-not (Export-DevCertificate -Destination $certsDirectory)) {
                throw [System.InvalidOperationException]::new("The development certificate could not be exported into '$certsDirectory'. Install the .NET SDK (dotnet dev-certs), or switch to HTTP mode with ./start.ps1 -allowInsecureHttp.")
            }
            Write-Host '... Development certificate exported' -ForegroundColor Green
        }
    }

    if ($start -or (Read-YesNo -Prompt 'Start now?' -Default $true -NonInteractive $isNonInteractive)) {
        $startScriptPath = Join-Path $solutionPath 'start.ps1'
        if (-not (Test-Path -LiteralPath $startScriptPath -PathType Leaf)) {
            Write-ScriptError "$startScriptPath not found, so the solution was not started."
            exit 1
        }
        Write-Host 'Starting run process...' -ForegroundColor Yellow
        $startArguments = @{}
        if ($installSampleData) {
            $startArguments['installSampleData'] = $true
        }
        if ($isNonInteractive) {
            $startArguments['nonInteractive'] = $true
        }
        & $startScriptPath @startArguments
        if ($LASTEXITCODE -ne 0) {
            exit $LASTEXITCODE
        }
    }
    else {
        Write-Host "Run process skipped. You can run it later with: ./start.ps1$(if ($installSampleData) { ' -installSampleData' })" -ForegroundColor Yellow
    }
}
catch {
    Write-ScriptError -ErrorRecord $_
    exit 1
}
finally {
    Pop-Location
}
