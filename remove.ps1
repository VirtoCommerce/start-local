#Requires -Version 7.4
# Removes the solution folder's Docker stack. Full: containers, volumes, images and the folder.
# -keepData: containers, network, images and every file except .env and the user's own compose files in COMPOSE_FILE;
# the volumes stay, and re-running the installer
# over the folder brings the stack back with its data (SPEC §8.1).
# In a services or platform stack (STACK_ROLE, S12): a platform stack's full remove also drops its database and its
# search indexes from the services stack's servers, which must be running (shared-services P9), and unregisters it; it
# refuses when another registered stack holds that database, scope or volume prefix, or when another stack's
# registration file can't be read (-ignoreStacks does not override either). Its -keepData remove drops nothing and
# refuses nothing of the kind. A services stack's full remove refuses while platform stacks are registered; its -keepData
# remove keeps the registry with .env and refuses while a registered stack runs, as stop does. A services stack's remove,
# full or -keepData, also refuses while a registration file can't be read; -ignoreStacks overrides both, and the platform
# folders inside the services folder stay. A refusal removes nothing (it may first ask Docker what runs).
param (
    [string]$solutionFolder = $PSScriptRoot,
    [switch]$keepData,
    [switch]$nonInteractive,
    # S12 (shared-services P10): remove a services stack although registered platform stacks use it.
    [switch]$ignoreStacks
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/scripts/_init.ps1"

$solutionPath = (Resolve-Path -LiteralPath $solutionFolder -ErrorAction Stop).Path
# Before anything else, even the migration: the repository root is a valid solution folder and must never be removed
# (env-first P13).
if (-not (Test-RemovableFolder -Folder $solutionPath)) {
    Write-ScriptError "$solutionPath contains .git, so it is a repository checkout. Run remove.ps1 from an installed solution folder."
    exit 1
}
$envPath = Join-Path $solutionPath '.env'
if (-not (Test-Path -LiteralPath $envPath -PathType Leaf)) {
    Write-ScriptError "$envPath not found, so $solutionPath is not a start-local solution folder. Nothing was removed."
    exit 1
}
Push-Location -LiteralPath $solutionPath
try {
    # The guards come first, before any Compose call, as in stop.ps1: an older Compose (shared-services P18) or a
    # platform .env without COMPOSE_PROJECT_NAME would act on the services stack's project. Layout 1 holds no
    # STACK_ROLE, so the migration below changes none of what they read.
    $envValues = Get-EnvTable -Document (Read-EnvFile -Path $envPath)
    $guardError = Get-StackGuardError -EnvValues $envValues
    if ($guardError) {
        Write-ScriptError $guardError
        exit 1
    }
    if (-not (Test-DockerComposeAvailable)) {
        Write-ScriptError (Get-ComposeMissingMessage)
        exit 1
    }

    # A layout 1 folder gets VOLUME_PREFIX=virto here, so the plan names its virto_* volumes.
    Invoke-StartLocalMigration $solutionPath | Out-Null
    $plan = Get-RemovalPlan -Folder $solutionPath -KeepData $keepData.IsPresent

    if ($plan.Role -ceq 'services') {
        # S10: a stale registration is reported, then ignored; a full remove deletes it with stacks/. One that can't be read
        # refuses. -keepData keeps the registry with .env (S12), so registered stacks are no reason to refuse; the containers
        # go, and that is what stop guards: a registered stack that runs on these servers keeps running without them.
        $guardArguments = if ($keepData) {
            @{
                Check       = 'Running'
                Override    = './remove.ps1 -keepData -ignoreStacks'
                Consequence = "Removing the containers takes the servers away from them, and those stacks keep running without their database, search index, cache and test mailbox until this stack starts again (the data stays). Stop each stack first (./stop.ps1 in its folder), or run ./remove.ps1 -keepData -ignoreStacks to remove the servers' containers anyway."
            }
        }
        else {
            @{
                Check       = 'Registered'
                Override    = './remove.ps1 -ignoreStacks'
                Consequence = "Removing it takes the servers away from them (a full remove deletes their databases' server and its data with it). Remove each stack first (./remove.ps1 in its folder), or run ./remove.ps1 -ignoreStacks to remove the services stack anyway."
            }
        }
        $stacksError = Get-RegisteredStacksGuardError -Registrations $plan.Registrations -NothingDone 'Nothing was removed.' -IgnoreStacks:$ignoreStacks @guardArguments
        if ($stacksError) {
            Write-ScriptError $stacksError
            exit 1
        }
    }

    # Shared-services P9: a platform stack's full remove drops its data from the services stack's servers, so they must
    # run. Whatever keeps it from dropping exactly its own data refuses before anything is removed
    # (Get-PlatformRemovalBlockers). Only a services folder that no longer exists lets the remove go on, with a warning.
    # $servicesInfo is set when the drop will run.
    $servicesInfo = $null
    if ($plan.Role -ceq 'platform' -and -not $keepData) {
        $blockers = Get-PlatformRemovalBlockers -Plan $plan -EnvValues $envValues -SolutionFolder $solutionPath
        if ($blockers.Error) {
            Write-ScriptError "Nothing was removed. $($blockers.Error)"
            exit 1
        }
        if ($blockers.Warning) {
            Write-Warning $blockers.Warning
        }
        $servicesInfo = $blockers.ServicesInfo
    }

    $isNonInteractive = Test-NonInteractive -Switch $nonInteractive.IsPresent -InputRedirected ([Console]::IsInputRedirected) -CiValue ([string]$env:CI)
    if (-not $isNonInteractive) {
        $scope = if ($keepData) {
            if ($plan.Role -ceq 'services') { "every file except .env and stacks/, and the containers (the volumes stay)" }
            else { "every file except .env and your own compose files in COMPOSE_FILE, and the containers and images (the volumes stay)" }
        }
        else {
            # Shared-services P8: only the scope's own indexes go, by exact name, never another scope that starts with
            # this one.
            $dropped = if ($servicesInfo) { ", $(Format-PlatformDroppedData -Plan $plan) on the services stack, its registration" } else { '' }
            $images = if ($plan.Images.Count -gt 0) { ', the images' } else { '' }
            "the containers, the volumes with all their data$images$dropped and the folder"
        }
        $kept = if ($plan.KeptPaths.Count -gt 0) { " (the stack folders inside it stay: $($plan.KeptPaths -join ', '))" } else { '' }
        $answer = Read-Host "Remove $scope of $solutionPath${kept}? [y/N]"
        if ($answer -notmatch '^\s*y(es)?\s*$') {
            Write-Host 'Nothing was removed.' -ForegroundColor Yellow
            exit 0
        }
    }

    # First, as stop.ps1 does: the pid file goes with the folder, and a platform run from source would be orphaned.
    if (Stop-SourcePlatform -LogDir (Get-SourcePlatformLogDir -SolutionFolder $solutionPath)) {
        Write-Host 'Platform from source stopped' -ForegroundColor Green
    }

    $composeDownRan = Test-Path -LiteralPath (Join-Path $solutionPath 'docker-compose.yml') -PathType Leaf
    if ($composeDownRan) {
        Write-Host 'Removing the Docker containers...' -ForegroundColor Yellow
        $downArguments = $plan.DownArgs
        # A platform stack's .env may hold keys empty that its compose files require (shared-services P11, P15).
        Invoke-WithEnvironment (Get-StackComposeEnvironment -EnvValues $envValues -SolutionFolder $solutionPath) { Invoke-DockerCompose @downArguments }
        if ($LASTEXITCODE -ne 0) {
            # Deleting files or volumes under running containers would orphan them.
            Write-ScriptError "docker compose $($plan.DownArgs -join ' ') failed with exit code $LASTEXITCODE. Nothing else was removed."
            exit 1
        }
        Write-Host '... containers removed' -ForegroundColor Green
    }
    else {
        Write-Host 'No docker-compose.yml in the folder, so there are no containers to remove.' -ForegroundColor DarkYellow
    }

    # Without a daemon nothing below can be removed, and "absent" could not be told from "unreachable". A successful
    # `docker compose down` above has proven it answers.
    $dockerError = if (-not $composeDownRan) { Get-DockerDaemonError }
    if ($dockerError) {
        Write-ScriptError "Docker is not reachable, so nothing else was removed. Start Docker and run remove.ps1 again. Docker says: $dockerError"
        exit 1
    }

    # S12: this stack's data on the services stack's servers, after `down` has cut its connections: the indexes, then the
    # database. A failure is a leftover like a volume: .env and the registration stay, so the next run finds them.
    $leftovers = [System.Collections.Generic.List[string]]::new()
    if ($servicesInfo) {
        if ($plan.DropIndexScope) {
            Write-Host "Deleting the search indexes of '$($plan.DropIndexScope)'..." -ForegroundColor Yellow
            $reason = Remove-StackSearchIndexes -EnvValues $servicesInfo.EnvTable -Scope $plan.DropIndexScope -Https $servicesInfo.Features.Https
            if ($reason) { $leftovers.Add("search indexes of '$($plan.DropIndexScope)': $reason") }
        }
        if ($plan.DropDatabase) {
            Write-Host "Dropping the database '$($plan.DropDatabase)'..." -ForegroundColor Yellow
            $reason = Remove-StackDatabase -ServicesFolder $servicesInfo.Folder -Provider $servicesInfo.Features.Provider -DbName $plan.DropDatabase
            if ($reason) { $leftovers.Add("database $($plan.DropDatabase): $reason") }
        }
    }

    # Safety net: compose's own `down -v` removes the volumes the active files declare; this removes the rest by name.
    foreach ($volume in $plan.Volumes) {
        $reason = Remove-DockerResource -Kind volume -Name $volume
        if ($reason) { $leftovers.Add("volume ${volume}: $reason") }
    }
    foreach ($image in $plan.Images) {
        $reason = Remove-DockerResource -Kind image -Name $image
        if ($reason) { $leftovers.Add("image ${image}: $reason") }
    }
    if ($leftovers.Count -gt 0) {
        # .env and the folder stay, so the next run of remove.ps1 finds the same names.
        Write-ScriptError "These could not be removed, so the files and .env are kept:"
        foreach ($leftover in $leftovers) { Write-Host "  $leftover" -ForegroundColor Red }
        exit 1
    }

    # Last before the files: the registration says the stack is still there until all its data is gone. $servicesInfo is
    # set only when a platform stack's full remove found its services stack with running servers (above); without it
    # there is no registry to edit.
    if ($servicesInfo) {
        $null = Remove-StackRegistration -ServicesFolder $servicesInfo.Folder -ProjectName $plan.ProjectName
    }
}
catch {
    Write-ScriptError -ErrorRecord $_
    exit 1
}
finally {
    # Leave the folder first: it may be about to be deleted.
    Pop-Location
}

try {
    Write-Host 'Removing files...' -ForegroundColor Yellow
    # Run from inside the folder, the current location is inside the folder being deleted, which PowerShell refuses to remove.
    $currentPath = (Get-Location).ProviderPath
    if (-not $keepData -and ($currentPath -eq $solutionPath -or $currentPath.StartsWith($solutionPath.TrimEnd('/', '\') + [System.IO.Path]::DirectorySeparatorChar))) {
        Set-Location -LiteralPath (Split-Path -Parent $solutionPath)
    }
    foreach ($path in $plan.DeletePaths) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
    }
}
catch {
    Write-ScriptError "Failed to remove files from '$solutionPath': $($_.Exception.Message)"
    exit 1
}

if ($keepData) {
    Write-Host "... Done. The volumes and $envPath are kept; run install.ps1 over the folder to restore the stack." -ForegroundColor Green
}
else {
    Write-Host '... Done' -ForegroundColor Green
}
