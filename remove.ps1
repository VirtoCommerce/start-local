#Requires -Version 7.4
# Removes the solution folder's Docker stack. Full: containers, volumes, images and the folder.
# -keepData: containers, network, images and every file except .env and the user's own compose files in COMPOSE_FILE;
# the volumes stay, and re-running the installer
# over the folder brings the stack back with its data (SPEC §8.1).
# In a services or platform stack (STACK_ROLE, S12): a platform stack's full remove also drops its database and its
# search indexes from the services stack's servers, which must be running (P9), and unregisters it. A services stack's
# full remove refuses while platform stacks are registered; its -keepData remove keeps the registry with .env and refuses
# only while a registered stack runs, as stop does. A refusal calls nothing.
param (
    [string]$solutionFolder = $PSScriptRoot,
    [switch]$keepData,
    [switch]$nonInteractive,
    # S12 (P10): remove a services stack although registered platform stacks use it.
    [switch]$ignoreStacks
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/scripts/_init.ps1"

$solutionPath = (Resolve-Path -LiteralPath $solutionFolder -ErrorAction Stop).Path
# Before anything else, even the migration: the repository root is a valid solution folder and must never be removed (P13).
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
    # The guards come first, before any Compose call, as in stop.ps1 (Review Focus 5, 6). Layout 1 holds no STACK_ROLE, so
    # the migration below changes none of what they read.
    $envValues = Get-EnvTable -Document (Read-EnvFile -Path $envPath)
    $guardError = Get-StackComposeVersionError -EnvValues $envValues
    if (-not $guardError) {
        $guardError = Get-StackProjectNameError -EnvValues $envValues
    }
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
        # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
        $registrations = Get-StackRegistrations -ServicesFolder $solutionPath
        # S10: a stale registration is reported, then ignored; it goes with stacks/.
        Write-StaleRegistrationWarnings -Registrations $registrations
        if (-not $ignoreStacks) {
            if ($keepData) {
                # The registry stays with .env (S12), so registered stacks are no reason to refuse; the containers go, and
                # that is what stop guards: a registered stack that runs on these servers keeps running without them.
                $runningProjects = Get-RunningStackProjects -Registrations $registrations
                if ($runningProjects.Count -gt 0) {
                    $runningStacks = Format-RunningStacks -Registrations $registrations -Projects $runningProjects
                    Write-ScriptError "Platform stacks run on this services stack's servers: $($runningStacks -join ', '). Removing the containers takes the servers away from them, and those stacks keep running without their database, search index and cache until this stack starts again (the data stays). Stop each stack first (./stop.ps1 in its folder), or run ./remove.ps1 -keepData -ignoreStacks to remove the servers' containers anyway."
                    exit 1
                }
            }
            else {
                $registeredStacks = @($registrations | Where-Object { -not $_.Stale } | ForEach-Object { "$($_.project) ($($_.folder))" })
                if ($registeredStacks.Count -gt 0) {
                    Write-ScriptError "Platform stacks are registered on this services stack: $($registeredStacks -join ', '). Removing it takes the servers away from them (a full remove deletes their databases' server and its data with it). Remove each stack first (./remove.ps1 in its folder), or run ./remove.ps1 -ignoreStacks to remove the services stack anyway."
                    exit 1
                }
            }
        }
    }

    # P9: a platform stack's full remove drops its data from the servers, so they must run; without the services stack
    # there is nothing to drop, and the remove goes on with a warning. $servicesInfo is set when the servers are there.
    $servicesInfo = $null
    if ($plan.Role -ceq 'platform' -and -not $keepData -and $plan.ServicesFolder) {
        $services = Get-ServicesStackOrProblem -EnvValues $envValues -SolutionFolder $solutionPath
        if ($services.Problem) {
            Write-ScriptError "Nothing was removed. $($services.Problem)"
            exit 1
        }
        if ($services.Info) {
            # Without a provider there is no way to drop the database, and `down` would already have run by then.
            if (-not $services.Info.Features.Provider) {
                Write-ScriptError "Nothing was removed. The services stack in '$($services.Folder)' lists no database in its COMPOSE_FILE, so this stack's database '$($plan.DropDatabase)' cannot be dropped. Add the database file back to COMPOSE_FILE in its .env, or run ./remove.ps1 -keepData."
                exit 1
            }
            $servers = @('vc-db') + @(if ($plan.DropIndexScope) { 'es' })
            # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
            $problems = Get-ServicesHealthProblems -ServicesFolder $services.Folder -Needs $servers
            if (@($problems).Count -gt 0) {
                Write-ScriptError "Nothing was removed. This stack's database and search indexes live on the services stack in '$($services.Folder)', and its servers must be running to drop them. $($problems -join ' ') ./remove.ps1 -keepData needs no servers."
                exit 1
            }
            $servicesInfo = $services.Info
        }
        else {
            $reason = if (Test-Path -LiteralPath $services.Folder -PathType Container) { 'is no longer a services stack' } else { 'no longer exists' }
            Write-Warning "The services folder '$($services.Folder)' $reason, so this stack's database '$($plan.DropDatabase)' and its search indexes went with it, and they are not dropped here."
        }
    }

    $isNonInteractive = Test-NonInteractive -Switch $nonInteractive.IsPresent -InputRedirected ([Console]::IsInputRedirected) -CiValue ([string]$env:CI)
    if (-not $isNonInteractive) {
        $scope = if ($keepData) {
            if ($plan.Role -ceq 'services') { "every file except .env and stacks/, and the containers (the volumes stay)" }
            else { "every file except .env and your own compose files in COMPOSE_FILE, and the containers and images (the volumes stay)" }
        }
        else {
            $dropped = if ($servicesInfo) { ", this stack's database '$($plan.DropDatabase)'$(if ($plan.DropIndexScope) { " and its search indexes '$($plan.DropIndexScope)-*'" }) on the services stack, its registration" } else { '' }
            $images = if ($plan.Role -ceq 'services') { '' } else { ', the images' }
            "the containers, the volumes with all their data$images$dropped and the folder"
        }
        $answer = Read-Host "Remove $scope of $solutionPath? [y/N]"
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
        Invoke-DockerCompose @downArguments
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
            $reason = Remove-StackSearchIndexes -EnvValues $servicesInfo.EnvTable -Scope $plan.DropIndexScope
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

    # Last before the files: the registration says the stack is still there until all its data is gone.
    if ($plan.Unregister -and $servicesInfo) {
        $null = Remove-StackRegistration -ServicesFolder $servicesInfo.Folder -ProjectName ([string]$envValues['COMPOSE_PROJECT_NAME']).Trim()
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
