#Requires -Version 7.4
# Stops the solution folder's Docker stack and removes its containers, and stops a platform run from source. Volumes and images stay.
# In a services or platform stack (STACK_ROLE) the guards below run first, and a refusal calls nothing: a platform stack's
# `down` must target its own project (shared-services P18; a platform .env without COMPOSE_PROJECT_NAME would name the services
# project), and a services stack's `down` takes the servers from the registered platform stacks that run on them (S12).
param (
    [string]$solutionFolder = $PSScriptRoot,
    # S12 (shared-services P10): stop a services stack although registered platform stacks run on it.
    [switch]$ignoreStacks
)

$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/scripts/_init.ps1"

$solutionPath = (Resolve-Path -LiteralPath $solutionFolder -ErrorAction Stop).Path
Push-Location -LiteralPath $solutionPath
try {
    Invoke-StartLocalMigration $solutionPath | Out-Null

    # The guards come first, before the platform from source and before any Compose call. A folder without .env stops as
    # a standalone stack, as before: Update-EnvForRole is never called here, since it would fill the project name the
    # guard looks for.
    $envPath = Join-Path $solutionPath '.env'
    $envValues = if (Test-Path -LiteralPath $envPath -PathType Leaf) { Get-EnvTable -Document (Read-EnvFile -Path $envPath) } else { @{} }
    $guardError = Get-StackGuardError -EnvValues $envValues
    if ($guardError) {
        Write-ScriptError $guardError
        exit 1
    }
    if ((Get-StackRole -EnvValues $envValues) -ceq 'services' -and -not $ignoreStacks) {
        # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
        $registrations = Get-StackRegistrations -ServicesFolder $solutionPath
        # S10: a stale registration (its folder is gone) is reported, then ignored. One whose file can't be read is not
        # proven gone, and its stack may run on these servers: refused, as is a registered stack that runs.
        $stacksError = Get-RegisteredStacksGuardError -Registrations $registrations -Check Running -Override './stop.ps1 -ignoreStacks' -NothingDone 'Nothing was stopped.' `
            -Consequence "Stopping removes the servers' containers, and those stacks keep running without their database, search index, cache and test mailbox until this stack starts again (the data stays, and the shared network stays while a stack is attached; start puts the servers back on it). Stop each stack first (./stop.ps1 in its folder), or run ./stop.ps1 -ignoreStacks to stop the servers anyway."
        if ($stacksError) {
            Write-ScriptError $stacksError
            exit 1
        }
    }

    # First, and apart from Docker: the platform run from source has no restart policy and may outlive a failed `down`.
    # A platform that cannot be stopped (InvalidOperationException) does not block `down`: its error is printed after
    # it, whatever becomes of `down`, and stop exits 1.
    $sourceError = $null
    try {
        if (Stop-SourcePlatform -LogDir (Get-SourcePlatformLogDir -SolutionFolder $solutionPath)) {
            Write-Host 'Platform from source stopped' -ForegroundColor Green
        }
    }
    catch [System.InvalidOperationException] {
        $sourceError = $_
    }

    Write-Host 'Stopping VC solution...' -ForegroundColor Yellow
    $downError = $null
    try {
        # A platform stack's .env may hold keys empty that its compose files require (shared-services P11, P15).
        Invoke-WithEnvironment (Get-StackComposeEnvironment -EnvValues $envValues -SolutionFolder $solutionPath) { Invoke-DockerCompose down --remove-orphans }
        if ($LASTEXITCODE -ne 0) {
            $downError = "docker compose down failed with exit code $LASTEXITCODE."
        }
    }
    catch [System.InvalidOperationException] {
        # The Compose plugin or the docker command is missing.
        $downError = $_.Exception.Message
    }
    if ($sourceError) {
        Write-ScriptError -ErrorRecord $sourceError
    }
    if ($downError) {
        Write-ScriptError $downError
    }
    if ($sourceError -or $downError) {
        exit 1
    }
    Write-Host '... VC solution stopped' -ForegroundColor Green
}
catch {
    Write-ScriptError -ErrorRecord $_
    exit 1
}
finally {
    Pop-Location
}
