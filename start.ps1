#Requires -Version 7.4
# Starts the solution folder's Docker stack. Configuration lives in .env; the first-class parameters below are saved
# into it (SPEC §8). -solutionFolder and the per-run switches (-installSampleData, -nonInteractive) are not.
# The stack's STACK_ROLE shapes the run: a standalone stack runs its own servers, a services stack runs the servers only,
# and a platform stack runs a platform and a storefront on the servers of its services stack (shared services design).
param (
    [string]$solutionFolder = $PSScriptRoot,
    [ValidateSet('postgres', 'mysql', 'sqlserver')]
    [string]$dbProvider,
    [switch]$allowInsecureHttp,
    # Who decides about the platform's modules: admin (the admin UI) or package (the package manifest).
    [ValidateSet('admin', 'package')]
    [string]$modulesManagedBy,
    # --- Skip parts ---
    [switch]$skipPlatform,
    [switch]$skipFrontend,
    [switch]$skipElasticsearch,
    [switch]$skipKibana,
    [switch]$skipRedis,
    [switch]$skipMailpit,
    # --- Per run ---
    # Sample data is opt-in: the platform imports it into any database that never had it, an existing one included.
    [switch]$installSampleData,
    [switch]$nonInteractive
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/scripts/_init.ps1"

$solutionPath = (Resolve-Path -LiteralPath $solutionFolder -ErrorAction Stop).Path
# A relative path typed at a prompt is relative to where the user ran start, not to the solution folder.
$callerDirectory = (Get-Location).ProviderPath
Push-Location -LiteralPath $solutionPath
# Held from a platform stack's Redis database pick to its registration (shared-services P15); released there, or on any
# exit.
$registryLock = $null
# The run's output (script-output.ps1): Yarn-style groups, closed by one line in finally. $runCompleted is set at the end of
# the try block only, so every exit before it closes the run as failed; $failures turns a completed run into "Done with
# warnings".
Start-OutputReport
$runStartedAt = [datetimeoffset]::UtcNow
$runCompleted = $false
# What went wrong after up. The services keep running either way; a non-interactive run exits 1 on any of them, so an
# unattended caller (CI, a cloud routine, a wrapper) does not go on with a stand that is not what it asked for.
$failures = [System.Collections.Generic.List[string]]::new()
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
    # COMPOSE_FILE. Then the parameters, which apply to the list the role gave. Nothing reaches .env before the preflight
    # passes.
    $null = Update-EnvForRole -Document $document -SolutionFolder $solutionPath -Template (Read-EnvFile -Path (Get-EnvTemplatePath $solutionPath))
    $role = Get-StackRole -EnvValues (Get-EnvTable -Document $document)
    foreach ($warning in (Update-EnvFromOptions -Document $document -Bound $PSBoundParameters)) {
        Write-Warning $warning
    }
    $missingKeys = Request-RequiredEnvKeys -Document $document -NonInteractive $isNonInteractive -BaseDirectory $callerDirectory -ForStart
    # D13. A list without a mode is a checkout's, as in build.ps1: without a build, its user wrote .env beforehand.
    Update-ModulesMode -Document $document -Bound $PSBoundParameters -IsPrepared:(-not (Test-Path -LiteralPath (Get-PackageManifestPath -SolutionFolder $solutionPath) -PathType Leaf))
    if (-not $isNonInteractive -and $missingKeys.Count -gt 0) {
        # A non-interactive run reports its missing keys in the preflight, first and alone: they are the cause.
        Write-ScriptError "set $($missingKeys -join ', ') in $envPath."
        exit 1
    }

    $separator = Get-ComposeSeparator $document
    $projectName = Get-SolutionProjectName -Document $document -SolutionFolder $solutionPath

    # A platform stack's services stack. Everything up to the preflight survives a services folder that is missing or
    # unreadable ($servicesInfo stays $null): the preflight names the cause.
    $servicesInfo = $null
    if ($role -ceq 'platform' -and -not [string]::IsNullOrWhiteSpace((Get-EnvValue -Document $document -Key 'SERVICES_FOLDER'))) {
        $servicesInfo = (Get-ServicesStackOrProblem -EnvValues (Get-EnvTable -Document $document) -SolutionFolder $solutionPath).Info
    }
    $registrations = [pscustomobject[]]@()
    if ($servicesInfo) {
        # A services stack started just before this one is not a mistake: wait until Docker has checked its servers. Before the
        # lock, which would keep other stacks out meanwhile.
        Wait-StartingServers -ServicesFolder $servicesInfo.Folder -Needs @(Get-PlatformServerNeeds (Get-ComposeFeatures -ComposeFiles (Get-EnvComposeFiles $document)))
        # Shared-services P15: the stacks that start at once pick their Redis database from the registry and register
        # it, so one lock holds from the pick to the registration, the preflight and the certificate export and check in
        # between included.
        $registryLock = Open-StackRegistryLock -ServicesFolder $servicesInfo.Folder
        # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
        $registrations = Get-StackRegistrations -ServicesFolder $servicesInfo.Folder
        # S10: a registration whose folder is gone is reported, then ignored. One that can't be read is the preflight's
        # to refuse (Get-PlatformRegistrationErrors). The stack's own, stale when its folder moved, is written again below.
        Write-StaleRegistrationWarnings -Registrations $registrations -ExceptProject $projectName
    }

    # The preflight reads COMPOSE_FILE as .env lists it, before normalization: normalizing an empty one would hide that it
    # is missing.
    $envValues = Get-EnvTable -Document $document
    $listedFiles = Get-EnvComposeFiles $document
    # A platform stack's list follows its services stack (S5): the anchor, the provider marker, the HTTPS mode.
    if ($servicesInfo) {
        $listedFiles = Sync-PlatformComposeFiles -ComposeFiles $listedFiles -ServicesInfo $servicesInfo -SolutionFolder $solutionPath
    }
    # The mount plan, the link plan and the modules check all read this one classification of the source modules.
    $moduleClassification = Get-ModuleSourceKind -Paths (Split-ModuleSourcePaths ([string]$envValues['MODULE_SOURCE_PATHS']))
    # Env-first P16: the source modules' bind mounts live in a generated compose file, written or removed on every run.
    # Only a Docker platform mounts them; a mixed or invalid MODULE_SOURCE_PATHS gives no mounts here and is reported by
    # the preflight.
    # The plan is computed here, but the file changes only together with COMPOSE_FILE below: Compose fails at project load
    # when .env lists a missing file, so a deletion before the preflight could strand a running stack. The same holds for the
    # peers file (S8) and the extra CA file (S13): their plans are computed here, and the files are written after the preflight.
    $dockerPlatformListed = $listedFiles -ccontains (Get-ComposeFileName 'platform.yml')
    $mountPlan = @()
    $peerHostnames = [string[]]@()
    $extraCaPlan = @()
    if ($dockerPlatformListed) {
        $mountPlan = Get-ModuleMountPlan -Classification $moduleClassification
        $extraCaPlan = Get-ExtraCaMountPlan -Value ([string]$envValues['EXTRA_CA_CERTS']) -BaseDirectory $solutionPath
        if ($role -ceq 'platform') {
            $peerHostnames = Get-PeerHostnames -Value ([string]$envValues['PEER_PLATFORMS_FROM_SOURCE'])
        }
    }
    # The extra CA file's SSL_CERT_DIR replaces the Elasticsearch overlay's, so it names that CA again (S13).
    $listedFeatures = Get-ComposeFeatures -ComposeFiles $listedFiles
    $generatedFiles = @(
        if ($extraCaPlan.Count -gt 0) { $script:ComposeExtraCaFile }
        if ($peerHostnames.Count -gt 0) { $script:ComposePeersFile }
    )
    # Shared-services P19: only a platform stack lists a file that needs a Compose version; '' (Compose does not answer)
    # is the preflight's to report.
    $composeVersion = if ($role -ceq 'platform') { Get-ComposeVersionOrEmpty } else { '' }
    $composeFiles = Update-ComposeFileList -ComposeFiles $listedFiles -HasSourceModules ($mountPlan.Count -gt 0) -Role $role `
        -ServicesAnchor $(if ($role -ceq 'platform') { Get-ListedServicesAnchor $listedFiles } else { '' }) -GeneratedFiles $generatedFiles -ComposeVersion $composeVersion

    # Shared-services P15: an empty REDIS_DATABASE takes the lowest free index, decided on the list Compose gets, as the
    # preflight decides whether the stack uses Redis. No free index: the key stays empty, and the preflight says why.
    $redisDatabaseEmpty = [string]::IsNullOrWhiteSpace((Get-EnvValue -Document $document -Key 'REDIS_DATABASE'))
    $pickedRedisDatabase = $null
    if ($servicesInfo -and $redisDatabaseEmpty -and (Get-ComposeFeatures -ComposeFiles $composeFiles).Redis) {
        $pickedRedisDatabase = Get-FreeRedisDatabase -Registrations $registrations -ProjectName $projectName
        if ($null -ne $pickedRedisDatabase) {
            Set-EnvValue -Document $document -Key 'REDIS_DATABASE' -Value ([string]$pickedRedisDatabase)
            $envValues = Get-EnvTable -Document $document
        }
    }

    # The preflight refuses a registration of another stack that can't be read (Get-PlatformRegistrationErrors): it may
    # hold the index picked above, which is used only once the preflight passed, as nothing is written before that.
    Open-OutputGroup 'Checking the environment'
    $preflightErrors = Invoke-Preflight -EnvValues $envValues -ComposeFiles $composeFiles -NonInteractive $isNonInteractive -ProjectName $projectName -KeysWithVariables (Get-EnvVariableKeys -Document $document) -SolutionFolder $solutionPath
    if ($preflightErrors.Count -gt 0) {
        foreach ($preflightError in $preflightErrors) {
            Write-ScriptError $preflightError
        }
        exit 1
    }
    $stackWarnings = Get-StackPreflightWarnings -EnvValues $envValues
    foreach ($stackWarning in @($stackWarnings.Messages) + @(Get-DockerEngineWarning) | Where-Object { $_ }) {
        Write-Warning $stackWarning
    }
    Close-OutputGroup

    Write-ModulesComposeFile -SolutionFolder $solutionPath -MountPlan $mountPlan
    Write-PeersComposeFile -SolutionFolder $solutionPath -Hostnames $peerHostnames
    Write-ExtraCaComposeFile -SolutionFolder $solutionPath -MountPlan $extraCaPlan -WithElasticsearchCa ($listedFeatures.Https -and $listedFeatures.Elasticsearch)
    Set-EnvValue -Document $document -Key 'COMPOSE_FILE' -Value (ConvertTo-ComposeFileValue $composeFiles $separator)
    # Shared-services P17: the services stack's two names are written only now, after the preflight passed.
    if ($role -ceq 'services') {
        $null = Set-ServicesStackKeys -Document $document -SolutionFolder $solutionPath
    }
    # Shared-services P15: the index picked above reaches .env only together with its registration, below. A start that
    # stops before it (the certificate check, a failed export) leaves the key empty, as it was: no other stack can
    # register an index this .env names.
    if ($null -ne $pickedRedisDatabase) {
        Set-EnvValue -Document $document -Key 'REDIS_DATABASE' -Value ''
    }
    Write-EnvFile -Document $document -Path $envPath
    if ($null -ne $pickedRedisDatabase) {
        Set-EnvValue -Document $document -Key 'REDIS_DATABASE' -Value ([string]$pickedRedisDatabase)
    }
    $features = Get-ComposeFeatures -ComposeFiles $composeFiles
    # What Compose sees: a platform stack's values over its services stack's.
    $stackValues = Get-StackEnvTable -Document $document -SolutionFolder $solutionPath
    $platformHostname = ([string]$stackValues['PLATFORM_HOSTNAME']).Trim()

    # A services stack has no consumer of the development certificate: its Elasticsearch has a CA of its own.
    $usesDevCertificate = $features.Https -and $role -cne 'services'
    $certificateChanged = $false
    if ($usesDevCertificate) {
        # Before up: the platform and the storefront read the certificate from the certificates volume. A platform stack
        # puts it into the services stack's volume (shared-services P6). The volume is named first: when the services
        # stack has written no SERVICES_CERTS_VOLUME, start stops here (Get-CertsVolumeName), before the registration.
        $certificatesVolume = Get-CertsVolumeName -Document $document -SolutionFolder $solutionPath -EnvValues $stackValues
        # One group from the export to the copy into the volume; the stack's registration, in between, prints nothing.
        Open-OutputGroup 'Development certificate'
        $certificateChanged = Sync-DevCertificate -SolutionFolder $solutionPath
        if ($certificateChanged) {
            Write-OutputStep 'Renewed: the services that serve it restart with the new one.'
        }
        if ($role -ceq 'platform') {
            # S11: checked on the file just exported into this folder, before any copy; the export stages beside it, so the
            # private key stays out of any shared temp folder.
            $certificateError = Get-DevCertificateCoverageError -SolutionFolder $solutionPath -Hostname $platformHostname
            if ($certificateError) {
                Write-ScriptError $certificateError
                exit 1
            }
        }
    }
    if ($servicesInfo) {
        # S10: the registration holds the index the preflight checked. It is the last step under the lock, after the
        # certificate check (S11), so a stack refused there holds no index and no S9 value.
        $registration = New-StackRegistration -EnvValues $stackValues -ComposeFiles $composeFiles -SolutionFolder $solutionPath -ProjectName $projectName
        Write-StackRegistration -ServicesFolder $servicesInfo.Folder -Registration $registration
        if ($null -ne $pickedRedisDatabase) {
            Write-EnvFile -Document $document -Path $envPath
        }
        $registryLock.Dispose()
        $registryLock = $null
    }
    if ($usesDevCertificate) {
        # After the registration, out of the lock: the Docker calls of the copy would hold up the other stacks' starts. The
        # labels of a platform stack's volume name the services project.
        $certificatesProject = if ($servicesInfo) { $servicesInfo.ProjectName } else { $projectName }
        Copy-DevCertificateToVolume -VolumeName $certificatesVolume -SourceDir (Get-DevCertificateFolder -SolutionFolder $solutionPath) -ProjectName $certificatesProject
        Write-OutputStep "Copied into the certificates volume $certificatesVolume"
        Close-OutputGroup
    }

    # H3-H6: a platform run from source is prepared here and launched after the Docker services are up.
    # The mode: 'docker', 'source' (launched here), or 'skipped' (the user runs it; a source path still gets its
    # settings file and module links prepared, B6).
    $platformMode = Get-PlatformMode -EnvValues $envValues
    # A services stack runs no platform (shared-services P13): a PLATFORM_SOURCE_PATH in its .env is not used.
    $hasSourcePath = $platformMode -ne 'none' -and -not [string]::IsNullOrWhiteSpace([string]$envValues['PLATFORM_SOURCE_PATH'])
    $sourceLogDir = Get-SourcePlatformLogDir -SolutionFolder $solutionPath
    # On Windows stderr has its own file; a startup crash may be only there.
    $sourceLogFiles = @(Join-Path $sourceLogDir $script:SourcePlatformLogFileName) + @(if ($IsWindows) { Join-Path $sourceLogDir $script:SourcePlatformErrorLogFileName })
    if ($hasSourcePath) {
        Open-OutputGroup 'Preparing the platform from source'
        $platformPath = Resolve-PlatformSourcePath -Value ([string]$envValues['PLATFORM_SOURCE_PATH'])
        $platformKind = Get-PlatformSourceKind -Path $platformPath
        $platformContentRoot = Get-PlatformContentRoot -Path $platformPath -Kind $platformKind
        $settingsFileName = 'VirtoCommerce.Platform.Web.settings.json'

        if ($platformKind -eq 'checkout') {
            $null = Add-GitInfoExclude -CheckoutPath $platformPath -Entry $settingsFileName
        }
        $linkPlan = Get-ModuleLinkPlan -Classification $moduleClassification -ContentRoot $platformContentRoot
        $linkError = Set-ModuleLinks -LinkPlan $linkPlan
        if ($linkError) {
            Write-ScriptError $linkError
            exit 1
        }

        # E11: the setup container of the Elasticsearch HTTPS overlay writes the CA fingerprint the platform trusts. In a
        # platform stack that container belongs to the services stack: Compose runs in its folder, as its project (S14).
        $caFingerprint = $null
        if ($features.Https -and $features.Elasticsearch) {
            $caFolder = if ($role -ceq 'platform') { $servicesInfo.Folder } else { $solutionPath }
            Push-Location -LiteralPath $caFolder
            try {
                $caFingerprint = Get-ElasticsearchCaFingerprint
            }
            finally {
                Pop-Location
            }
        }
        # The storefront in Docker reaches this platform through host.docker.internal, which native Docker Engine
        # resolves to the bridge address, not loopback: listen there too (narrower than 0.0.0.0, but not loopback: see
        # the firewall note in docs/guides/run-from-source.md). So do the platforms in Docker of a platform stack, which
        # reach it through host-gateway (S8).
        $bindAddress = Get-EnvSettingValue -EnvValues $envValues -Key 'BIND_ADDRESS' -Default '127.0.0.1'
        $needsBridge = ($role -ceq 'platform' -or $composeFiles -ccontains (Get-ComposeFileName 'frontend-hostplatform.yml')) -and -not (Test-WildcardBindAddress $bindAddress)
        $bridgeAddress = if ($needsBridge) { Get-DockerBridgeBindAddress }
        $platformSettings = Get-PlatformSettings -EnvValues $stackValues -ComposeFiles $composeFiles -Topology Host -CaFingerprint $caFingerprint -BridgeAddress $bridgeAddress
        $settingsPath = Get-SettingsFilePath -PlatformPath $platformPath -Kind $platformKind
        Write-PlatformSettingsFile -Path $settingsPath -Flat $platformSettings
        Write-OutputStep "Settings written to $settingsPath"

        # H5: the machine's user secrets override the settings file.
        $secretsPath = Get-PlatformUserSecretsPath
        if (Test-Path -LiteralPath $secretsPath -PathType Leaf) {
            try {
                $shadowedKeys = Get-ShadowedKeys -SecretsJson (Get-Content -LiteralPath $secretsPath -Raw) -SettingKeys ([string[]]@($platformSettings.Keys))
            }
            catch [System.FormatException] {
                Write-Warning "The platform may fail to start on the user secrets in ${secretsPath}: $($_.Exception.Message)"
                $shadowedKeys = @()
            }
            if ($shadowedKeys.Count -gt 0) {
                Write-Warning "The user secrets in $secretsPath override these settings of the platform: $($shadowedKeys -join ', '). Remove them from the secrets (dotnet user-secrets remove), or the platform ignores the values from .env."
            }
        }
        Close-OutputGroup
    }

    # The image's modules are the ones of the package manifest vc-build installed them from. A broken one is not worth
    # stopping for: it only means that nothing can be compared with it.
    $manifestPath = Get-PackageManifestPath -SolutionFolder $solutionPath
    $packageManifest = $null
    try {
        $packageManifest = Read-PackageManifest $manifestPath
    }
    catch [System.FormatException] {
        Write-Warning "$($_.Exception.Message) The modules are not compared with it."
        $manifestPath = ''
    }
    # D13: who decides about the modules of the Docker platform. '' when the question does not come up: there is none, or a
    # modules folder of MODULE_SOURCE_PATHS takes the place of the image's modules and of the volume.
    $modulesMode = if ($platformMode -eq 'docker' -and $moduleClassification.Kind -ne 'modulesfolder') { Get-ModulesMode $composeFiles } else { '' }
    if ($modulesMode -ceq 'package') {
        # Its versions win over what the admin UI had installed on the modules volume.
        $modulesVolume = @{
            VolumeName = Get-ModulesVolumeName -Prefix (Get-VolumePrefix -Document $document -SolutionFolder $solutionPath)
            Image      = (Get-SolutionImageNames $projectName)[0]
        }
        $switchReport = Get-PackageSwitchReport @modulesVolume -EnvValues $envValues -Package $packageManifest -SourceModuleIds @($moduleClassification.Entries | ForEach-Object { $_.ModuleId })
        foreach ($switchWarning in $switchReport.Warnings) {
            Write-Warning $switchWarning
        }
        if ($switchReport.IsCompared) {
            Set-PackageSwitchReported @modulesVolume
        }
    }

    # Shared-services P12: a platform stack whose platform runs from source and which lists no storefront has no Compose
    # service, and `up` fails with "no service selected".
    $hasComposeServices = $role -cne 'platform' -or $features.Platform -or $features.Frontend
    # Compose starts a storefront only once the platform is healthy, so `up` would wait for the platform itself, without the
    # checks below. The storefront of a Docker platform is started after them instead.
    $hasLaterStorefront = $platformMode -eq 'docker' -and $features.Frontend
    # Compose's own output passes on the progress line in a terminal and is shown in full only when a command fails.
    $invokeCompose = {
        param([string[]]$Arguments)

        $composeOutput = Invoke-NativeQuietly { Invoke-DockerCompose @Arguments }
        $composeExitCode = $LASTEXITCODE
        if ($composeExitCode -ne 0) {
            Write-NativeOutput $composeOutput
            Write-ScriptError "docker compose $($Arguments[0]) failed with exit code $composeExitCode."
            # The platform waits for modules-sync, and Compose only says that it failed.
            $syncResult = if ($modulesMode -ceq 'admin' -and $Arguments[0] -ceq 'up') { Get-ModulesSyncResult }
            if ($syncResult -and $syncResult.Failed) {
                Write-NativeOutput $syncResult.Lines
                Write-ScriptError 'modules-sync, which brings the modules volume up to the image, failed with the messages above. To see them again: docker compose logs modules-sync'
            }
            exit 1
        }
    }
    if ($hasComposeServices) {
        Open-OutputGroup 'Starting the Docker services'
        $firstServices = @(if ($hasLaterStorefront) { Get-ComposeServiceNames | Where-Object { $_ -cne 'vc-frontend' } })
        & $invokeCompose (@('up', '-d', '--remove-orphans') + $firstServices)
        if ($modulesMode -ceq 'admin') {
            # Before the wait: a platform that needs a module left out here may not start.
            foreach ($syncLine in (Get-ModulesSyncResult).Lines | Where-Object { $_ -cmatch '^(Kept|Removed|Left out|Skipped) ' }) {
                Write-OutputStep $syncLine
            }
        }
    }
    # up -d leaves a running container alone when only a file in its volume changed: restart the ones that serve the
    # development certificate, so they load the new one.
    $certificateServices = @(
        if ($certificateChanged -and $features.Platform) { $script:PlatformServiceName }
        if ($certificateChanged -and $features.Frontend -and -not $hasLaterStorefront) { 'vc-frontend' }
    )
    if ($certificateServices.Count -gt 0) {
        Write-OutputStep "Restarting $($certificateServices -join ' and '), which serve the renewed development certificate"
        & $invokeCompose (@('restart') + $certificateServices)
    }
    if ($hasComposeServices) {
        Close-OutputGroup
    }
    else {
        Write-OutputStep 'No Docker service is listed in this stack: nothing to start in Docker.'
    }

    $sourceCommand = $null
    if ($hasSourcePath) {
        $sourceCommand = Get-SourcePlatformCommand -Path $platformPath -Kind $platformKind
    }
    if ($platformMode -eq 'source') {
        Open-OutputGroup 'Starting the platform from source'
        # A platform of an earlier run holds the port and runs with the old settings: restart it.
        if (Stop-SourcePlatform -LogDir $sourceLogDir) {
            Write-OutputStep 'Stopped the platform of the earlier run.'
        }
        $platformProcessId = Start-SourcePlatform -Command $sourceCommand -LogDir $sourceLogDir
        Write-OutputStep "Started: pid $platformProcessId, log $($sourceLogFiles -join ', ')"
        Close-OutputGroup
    }

    $serviceUrls = Get-ServiceUrls -EnvValues $stackValues -ComposeFiles $composeFiles
    # $platformUrl is for messages, and $platformPublicUrl is the one printed at the end. The calls use $probeUrl, below.
    $platformUrl = ($serviceUrls | Where-Object { $_.Name -eq 'Platform' }).Url
    $platformPublicUrl = Get-PlatformPublicUrl -EnvValues $stackValues -ComposeFiles $composeFiles
    $platformReady = $false
    $adminToken = $null
    # A services stack has no platform ('none'), and a skipped one is the user's.
    if ($platformMode -in 'docker', 'source') {
        # The script blocks below also run while a script that start calls waits for the platform. Such a script has a script
        # scope of its own, where the libraries' $script: values are unset: use none of them here.
        if ($platformMode -eq 'source') {
            $platformLog = $sourceLogFiles -join ', '
            $platformLogTail = { foreach ($logFile in $sourceLogFiles) { Get-Content -LiteralPath $logFile -Tail 50 -ErrorAction Ignore } }
            # No container to count restarts of, and nobody restarts the process.
            $restartCounter = $null
            $platformProcess = Get-RunningSourcePlatform -LogDir $sourceLogDir
            $getEndReason = { if (-not $platformProcess -or $platformProcess.HasExited -or (Test-ProcessZombie $platformProcess.Id)) { 'its process ended' } }
        }
        else {
            $platformService = $script:PlatformServiceName
            $platformLog = "docker compose logs $platformService"
            $platformLogTail = { Get-ServiceLogTail $platformService }
            # Docker restarts a container that ends, and a crash or two can heal: the wait counts them.
            $restartCounter = { Get-ServiceState $platformService }
            $getEndReason = $null
        }
        # Every call to the platform uses this address, which is on this machine whatever the role (S19).
        $probeUrl = Get-ProbeUrl -Url $platformUrl -EnvValues $stackValues
        Open-OutputGroup 'Waiting for the platform'
        $platformReady = Watch-Url-Up -ApiUrl $probeUrl -DisplayUrl $platformUrl -TimeoutMinutes 15 -RetrySeconds 15 -WaitSeconds 15 -OnFailureLog $platformLogTail -GetRestartCount $restartCounter -GetEndReason $getEndReason
        Close-OutputGroup -Failed:(-not $platformReady)
        if (-not $platformReady) {
            Write-Warning "The platform at $platformUrl did not become ready, so $(if ($hasLaterStorefront) { 'the storefront is not started, and ' })the modules check, the sample data and the admin password are skipped. The services keep running; see the platform log: $platformLog"
            $failures.Add('the platform did not become ready')
        }
    }
    if ($platformReady) {
        # Whether this run has started the platform: the jobs of an earlier one, a sample data import among them, are over then.
        # A platform from source is always started again.
        $isPlatformNew = $true
        if ($platformMode -eq 'docker') {
            # From here on a restart is no longer part of the start: a call that waits for its answer would wait in vain.
            $platformContainer = Get-ServiceState $platformService
            $isPlatformNew = -not $platformContainer.Problem -and [datetimeoffset]::Parse($platformContainer.StartedAt) -ge $runStartedAt
            if (-not $platformContainer.Problem) {
                $getEndReason = { Get-ContainerEndReason $platformContainer }
            }
        }
        $monitor = New-PlatformMonitor -ApiUrl $probeUrl -GetEndReason $getEndReason -ShowLog $platformLogTail

        if ($hasLaterStorefront) {
            Open-OutputGroup 'Starting the storefront'
            # --no-deps: the platform has just answered. Waiting for its health check could take minutes when a module failed
            # to load, which the modules check below reports at once.
            & $invokeCompose @('up', '-d', '--no-deps', 'vc-frontend')
            # nginx resolves the platform once, when it starts, and reads the certificate then: a storefront that has run since
            # before the platform's last start must start again. When Docker does not say, it is restarted to be sure.
            $storefrontContainer = Get-ServiceState vc-frontend
            if ($platformContainer.Problem -or $storefrontContainer.Problem -or [datetimeoffset]::Parse($storefrontContainer.StartedAt) -lt [datetimeoffset]::Parse($platformContainer.StartedAt)) {
                & $invokeCompose @('restart', 'vc-frontend')
            }
            Close-OutputGroup
        }

        $adminPassword = [string](Get-EnvValue -Document $document -Key 'ADMIN_PASSWORD')

        # One sign-in per run, and its token serves every step below: Identity locks admin for 15 minutes after 5 failed
        # sign-ins, and each refused candidate counts. Nothing below works without it: a refused sign-in stops a
        # non-interactive run, and an interactive one skips the steps below.
        try {
            $adminToken = Get-AdminToken -ApiUrl $probeUrl -AdminPassword $adminPassword -Monitor $monitor
        }
        catch [System.InvalidOperationException] {
            Write-ScriptError "Could not sign in to the platform at $platformUrl, so the modules check, the sample data and the admin password are skipped. $($_.Exception.Message) The services keep running; see the platform log: $platformLog"
            exit 1
        }
        # Only for a token that has expired, after a long import.
        $getToken = { Get-AdminToken -ApiUrl $probeUrl -AdminPassword $adminPassword -Monitor $monitor }
        # C1: the platform asks for a new password at the first sign-in, so an interactive start after it gets here until the
        # user copies the password into .env.
        if ([string]::IsNullOrWhiteSpace($adminToken) -and -not $isNonInteractive) {
            $skippedSteps = if ($installSampleData) { 'the modules check and the sample data are skipped' } else { 'the modules check is skipped' }
            $nextStart = "./start.ps1$(if ($installSampleData) { ' -installSampleData' })"
            Write-Warning "The stack runs, but the platform refused the sign-in of start, so $skippedSteps. If you changed the admin password, put the new one in ADMIN_PASSWORD in $envPath and run $nextStart again. After 5 failed sign-ins in a row, of start too, the platform keeps admin locked for 15 minutes, which looks the same here."
            $failures.Add('the platform refused the sign-in')
        }
        elseif ([string]::IsNullOrWhiteSpace($adminToken)) {
            Write-ScriptError "The platform at $platformUrl refused the sign-in with ADMIN_PASSWORD from .env and with the seeded password, so the modules check, the sample data and the admin password are skipped. The services keep running. After 5 failed sign-ins in a row the platform keeps admin locked for 15 minutes, the right password included: wait, then run start again. If ADMIN_PASSWORD was changed in .env after the first start, change it in the platform first."
            exit 1
        }
    }
    if ($adminToken) {
        Open-OutputGroup 'Checking installed modules'
        $modulesCheckArguments = @{ ApiUrl = $probeUrl; Token = $adminToken; Monitor = $monitor }
        $expectedModuleIds = Get-ExpectedModuleIds -PackageManifestPath $manifestPath -PlatformMode $platformMode -Classification $moduleClassification -ContentRoot $platformContentRoot
        if ($null -ne $expectedModuleIds) {
            $modulesCheckArguments['ExpectedModuleIds'] = $expectedModuleIds
            $modulesCheckArguments['PackageSource'] = Get-PackageSourceName -EnvValues $envValues
            if ($modulesMode -ceq 'admin') {
                $uninstalledModuleIds = Get-UninstalledModuleIds
                if ($null -eq $uninstalledModuleIds) {
                    $modulesCheckArguments['MissingAdvice'] = 'They may have been uninstalled in the admin UI: Docker did not tell (see the warning above). Run ./start.ps1 again.'
                }
                else {
                    $modulesCheckArguments['UninstalledModuleIds'] = $uninstalledModuleIds
                }
            }
            elseif ($modulesMode -ceq 'package') {
                # start alone keeps a running container, and with it what the admin UI removed in it.
                $modulesCheckArguments['MissingAdvice'] = 'Run ./stop.ps1, then ./start.ps1 to get the modules of the image back.'
            }
        }
        elseif ($manifestPath) {
            Write-OutputStep "No package manifest of the platform image's build ($manifestPath), so the modules are not compared with the installed ones. To have them compared, run ./build.ps1." -Style Warning
        }
        $global:LASTEXITCODE = 0
        & (Join-Path $PSScriptRoot 'scripts/check-installed-modules.ps1') @modulesCheckArguments
        if ($LASTEXITCODE -ne 0) {
            # The sample data runs through the modules' importers: with a failed module it would import partway, and the
            # platform marks it imported anyway, so no later run would retry it.
            # diagnostics/errors gives the reason (both platforms run as Development); the Docker platform's log has the full trace.
            $reason = if ($platformMode -eq 'docker') { " For why a module failed to load, see the platform log: $platformLog." }
            Write-ScriptError "The installed modules check failed, so the sample data and the admin password are skipped. The services keep running; see the errors above.$reason"
            exit 1
        }
        Close-OutputGroup

        # An import of an earlier run counts too when this run sets the admin password: the import would overwrite it.
        $sampleDataExitCode = 0
        $followsImport = $installSampleData
        if ($isNonInteractive -and -not $installSampleData) {
            try {
                $followsImport = (Get-SampleDataState -ApiUrl $probeUrl -Monitor $monitor) -eq 'Processing'
            }
            catch [System.InvalidOperationException] {
                Write-Warning $_.Exception.Message
                $sampleDataExitCode = 2
            }
        }
        if ($followsImport) {
            Open-OutputGroup 'Installing sample data'
            $global:LASTEXITCODE = 0
            & (Join-Path $PSScriptRoot 'scripts/setup-sampledata.ps1') -ApiUrl $probeUrl -Token $adminToken -GetToken $getToken -Monitor $monitor -IsPlatformNew:$isPlatformNew
            $sampleDataExitCode = $LASTEXITCODE
            Close-OutputGroup -Failed:($sampleDataExitCode -ne 0)
            if ($sampleDataExitCode -eq 1) {
                Write-Warning 'Sample data setup failed; the solution is running anyway.'
                # What became of an earlier run's import is no failure of this one.
                if ($installSampleData) {
                    $failures.Add('the sample data setup failed')
                }
            }
        }

        # The state of an import that was cut off stays Processing for good, so a run that did not ask for sample data must not
        # fail on it again and again. The password is tried alone: the token above may come from the seeded one.
        $isPasswordInForce = $sampleDataExitCode -eq 3 -and -not $installSampleData -and $adminPassword -and
            (Get-AuthToken -AppAuthUrl "$probeUrl/connect/token" -Username 'admin' -Password $adminPassword -Monitor $monitor)
        if ($isPasswordInForce) {
            Write-Warning 'The platform accepts ADMIN_PASSWORD already, so it is not applied again. If a sample data import does run, it sets the password back: run start again once it has ended.'
        }
        elseif ($sampleDataExitCode -in 2, 3) {
            # The script does not follow the import to its end (setup-sampledata.ps1).
            $passwordText = if ($isNonInteractive) { ' ADMIN_PASSWORD is not applied, because the import would overwrite it.' }
            Write-Warning "The sample data import may still be running.$passwordText Once it has ended, run start again."
            $failures.Add('the sample data import may still be running')
        }
        elseif ($isNonInteractive) {
            # C1: a non-interactive run owns the admin password. After the sample data: its Users section updates admin
            # with the seeded password hash, and the token of the sign-in above still applies the password.
            Open-OutputGroup 'Applying the admin password'
            $generated = [string]::IsNullOrEmpty($adminPassword)
            if ($generated) {
                $adminPassword = New-RandomPassword
                Set-EnvValue -Document $document -Key 'ADMIN_PASSWORD' -Value $adminPassword
                Write-EnvFile -Document $document -Path $envPath
                Write-OutputStep 'Generated ADMIN_PASSWORD and saved it in .env.'
            }
            $applied = [bool](Set-AdminPassword -ApiUrl $probeUrl -Token $adminToken -NewPassword $adminPassword -GetToken $getToken -Monitor $monitor)
            if ($applied) {
                Write-OutputStep 'Applied ADMIN_PASSWORD from .env.'
            }
            else {
                $failures.Add('ADMIN_PASSWORD was not applied')
            }
            Close-OutputGroup -Failed:(-not $applied)
            if ($generated -and -not $applied) {
                Write-Warning 'The ADMIN_PASSWORD just saved in .env may not be the platform''s admin password yet; the next start applies it.'
            }
        }
    }

    # es-setup's give-up leaves it healthy, so up succeeds; only its own record tells. The record may still be pending
    # here when no platform was waited for, so the check gives it a minute first.
    $kibanaWarning = Get-KibanaPasswordWarning -ComposeFiles $composeFiles
    if ($kibanaWarning) {
        Write-Warning $kibanaWarning
        if ($kibanaWarning -ceq $script:KibanaPasswordFailedWarning) {
            $failures.Add('Kibana cannot sign in to Elasticsearch')
        }
    }

    Write-OutputStep 'Services:'
    foreach ($service in $serviceUrls) {
        if ($platformMode -eq 'skipped' -and $service.Name -eq 'Platform') {
            # B6: a skipped platform gets its own note below instead of a URL that nothing answers yet.
            continue
        }
        $url = if ($service.Name -eq 'Platform') { $platformPublicUrl } else { $service.Url }
        Write-OutputStep ('  {0,-14} {1}' -f $service.Name, $url)
    }
    if ($stackWarnings.UnresolvedHostname) {
        # S19: the name is this platform's alias and URL; the hosts file is the user's, so the line is only printed.
        Write-OutputStep "Add this line to your hosts file (once), so that $platformPublicUrl works from the browser and from the platforms run from source:" -Style Warning
        Write-OutputStep "  $(Get-HostsLine -Hostnames @($stackWarnings.UnresolvedHostname))"
    }
    if ($platformMode -eq 'skipped') {
        if ($sourceCommand) {
            $commandText = ConvertTo-CommandLine (@($sourceCommand.FilePath) + $sourceCommand.Arguments)
            Write-OutputStep "The platform is skipped (SKIP_PLATFORM=true). It will listen on $platformUrl. Launch it yourself, or from your IDE:"
            Write-OutputStep "  working directory: $($sourceCommand.WorkingDirectory)"
            Write-OutputStep '  environment:       ASPNETCORE_ENVIRONMENT=Development'
            Write-OutputStep "  command:           $commandText"
        }
        else {
            Write-OutputStep "The platform is skipped (SKIP_PLATFORM=true). Run it yourself, or from your IDE, so that it listens on $platformUrl."
        }
    }
    # Only for a certificate no trusted root vouches for; the Elasticsearch CA hint goes with it.
    if ($usesDevCertificate -and -not (Test-DevCertificateTrusted -SolutionFolder $solutionPath)) {
        Write-OutputStep (Get-TrustInstructions) -Style Warning
        if ($features.Elasticsearch) {
            # In a platform stack es-setup belongs to the services stack: its folder is where Compose finds it.
            $inServicesFolder = if ($role -ceq 'platform') { " (in the services folder, $($servicesInfo.Folder))" } else { '' }
            Write-OutputStep "Elasticsearch uses its own setup CA. To trust it the same way, copy it out of the setup container first${inServicesFolder}:" -Style Warning
            Write-OutputStep '     docker compose cp es-setup:/usr/share/elasticsearch/config/certs/ca/ca.crt ./ca.crt' -Style Warning
        }
    }
    if ($isNonInteractive -and $failures.Count -gt 0) {
        Write-ScriptError "The non-interactive run failed: $($failures -join '; '). The services keep running; see the warnings above."
        exit 1
    }
    $runCompleted = $true
    $global:LASTEXITCODE = 0
}
catch {
    Write-ScriptError -ErrorRecord $_
    exit 1
}
finally {
    if ($registryLock) {
        $registryLock.Dispose()
    }
    $result = if (-not $runCompleted) { 'Failed' } elseif ($failures.Count -gt 0) { 'Warnings' } else { 'Done' }
    Stop-OutputReport $result
    Pop-Location
}
