BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    $script:RemoveScript = Join-Path (Get-TestRepositoryRoot) 'remove.ps1'

    # A solution folder with a layout 2 .env, a docker-compose.yml (so remove.ps1 brings the stack down) and some payload.
    function script:New-RemoveScriptFolder {
        $folder = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/rm-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
        $null = New-Item -ItemType Directory -Path (Join-Path $folder 'backend/certs') -Force
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value 'START_LOCAL_LAYOUT=2', 'VOLUME_PREFIX=acme'
        foreach ($child in 'docker-compose.yml', 'start.ps1', '.env.example', 'backend/certs/localhost.pem') {
            Set-Content -LiteralPath (Join-Path $folder $child) -Value 'x'
        }
        $folder
    }

    # A fake docker on PATH: it logs every call, one line of arguments each, and answers only what remove.ps1 asks.
    # `compose ... down` exits with $DownExitCode; anything it does not know fails, so an unexpected call shows.
    # -VolumeRmBody: the shell body that answers `volume rm` (default: removed). -InfoBody: the one that answers `info`
    # (default: the daemon answers).
    function script:New-FakeDocker {
        param([int]$DownExitCode = 0, [string]$VolumeRmBody = 'exit 0', [string]$InfoBody = "echo '28.0.0'; exit 0")
        $bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
        $log = New-FakeCommand $bin 'docker' @"
case "`$*" in
  'compose version'*) echo 'Docker Compose version v2.40.3'; exit 0 ;;
  'compose '*down*) exit $DownExitCode ;;
  'info '*) $InfoBody ;;
  'volume rm '*) $VolumeRmBody ;;
  'rmi '*) exit 0 ;;
esac
echo "fake docker: unexpected call: `$*" >&2
exit 99
"@
        [pscustomobject]@{ Bin = $bin; Log = $log }
    }


    function script:Invoke-RemoveWithFakeDocker {
        param([Parameter(Mandatory)][pscustomobject]$Docker, [string[]]$Arguments)
        $previousPath = $env:PATH
        $env:PATH = "$($Docker.Bin)$([System.IO.Path]::PathSeparator)$previousPath"
        try {
            $output = & pwsh -NoProfile -File $script:RemoveScript @Arguments *>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        }
        finally {
            $env:PATH = $previousPath
        }
    }
}

Describe 'remove.ps1 with a fake docker' -Tag 'Unit' {
    It '-keepData keeps .env and the folder, deletes every other child, and removes no volume' -Skip:$IsWindows {
        $folder = New-RemoveScriptFolder
        $docker = New-FakeDocker

        $result = Invoke-RemoveWithFakeDocker $docker @('-nonInteractive', '-keepData', '-solutionFolder', $folder)

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $folder | Should -Exist
        Join-Path $folder '.env' | Should -Exist
        @(Get-ChildItem -LiteralPath $folder -Force | ForEach-Object { $_.Name }) | Should -Be @('.env')
        $calls = @(Get-FakeCommandCalls $docker.Log)
        $calls | Should -Contain 'compose down --remove-orphans'
        @($calls | Where-Object { $_ -like 'compose*down*' -and $_ -match '(^| )-v( |$)' }) | Should -HaveCount 0
        @($calls | Where-Object { $_ -like 'volume rm*' }) | Should -HaveCount 0
        # The images go even when the data stays.
        @($calls | Where-Object { $_ -like 'rmi *' }) | Should -HaveCount 2
    }

    It 'a full remove passes -v and removes the volumes by name (the contrast to -keepData)' -Skip:$IsWindows {
        $folder = New-RemoveScriptFolder
        $docker = New-FakeDocker

        $result = Invoke-RemoveWithFakeDocker $docker @('-nonInteractive', '-solutionFolder', $folder)

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $folder | Should -Not -Exist
        $calls = @(Get-FakeCommandCalls $docker.Log)
        $calls | Should -Contain 'compose down -v --remove-orphans'
        $calls | Should -Contain 'volume rm acme_postgres_data'
    }

    It 'aborts with exit 1 and deletes nothing when docker compose down fails (<Mode>)' -Skip:$IsWindows -ForEach @(
        @{ Mode = 'full'; Arguments = @() }
        @{ Mode = 'keepData'; Arguments = @('-keepData') }
    ) {
        $folder = New-RemoveScriptFolder
        $before = @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
        $docker = New-FakeDocker -DownExitCode 3

        $result = Invoke-RemoveWithFakeDocker $docker (@('-nonInteractive', '-solutionFolder', $folder) + $Arguments)

        $result.ExitCode | Should -Be 1
        $result.Output | Should -BeLike '*failed with exit code 3*'
        @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object) | Should -Be $before
        $calls = @(Get-FakeCommandCalls $docker.Log)
        @($calls | Where-Object { $_ -like 'compose*down*' }) | Should -HaveCount 1
        @($calls | Where-Object { $_ -like 'info*' -or $_ -like 'volume rm*' -or $_ -like 'rmi *' }) | Should -HaveCount 0
    }

    It 'removes nothing and exits 1, with Docker''s reason last, when the daemon does not answer' -Skip:$IsWindows {
        $folder = New-RemoveScriptFolder
        # No docker-compose.yml, so no `down` has proven that the daemon answers.
        Remove-Item -LiteralPath (Join-Path $folder 'docker-compose.yml')
        $before = @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
        $docker = New-FakeDocker -InfoBody 'echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?" >&2; exit 1'

        $result = Invoke-RemoveWithFakeDocker $docker @('-nonInteractive', '-solutionFolder', $folder)

        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Output | Should -BeLike '*Docker is not reachable, so nothing else was removed.*Docker says: Cannot connect to the Docker daemon*Is the docker daemon running?*'
        @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object) | Should -Be $before
        @(Get-FakeCommandCalls $docker.Log | Where-Object { $_ -like 'volume rm*' -or $_ -like 'rmi *' }) | Should -HaveCount 0
    }

    It 'keeps .env and every file, names the volume and Docker''s reason, and exits 1 when a volume cannot be removed' -Skip:$IsWindows {
        $folder = New-RemoveScriptFolder
        $before = @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
        $docker = New-FakeDocker -VolumeRmBody 'case "$*" in *acme_postgres_data*) echo "Error response from daemon: remove acme_postgres_data: volume is in use" >&2; exit 1 ;; esac; exit 0'

        $result = Invoke-RemoveWithFakeDocker $docker @('-nonInteractive', '-solutionFolder', $folder)

        $result.ExitCode | Should -Be 1 -Because $result.Output
        $result.Output | Should -BeLike '*acme_postgres_data*volume is in use*'
        @(Get-ChildItem -LiteralPath $folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object) | Should -Be $before
    }

    It 'counts a volume Docker no longer has as removed, and deletes the folder' -Skip:$IsWindows {
        $folder = New-RemoveScriptFolder
        $docker = New-FakeDocker -VolumeRmBody 'echo "Error response from daemon: get acme_redisdata: no such volume" >&2; exit 1'

        $result = Invoke-RemoveWithFakeDocker $docker @('-nonInteractive', '-solutionFolder', $folder)

        $result.ExitCode | Should -Be 0 -Because $result.Output
        $folder | Should -Not -Exist
    }
}

# remove.ps1 in the roles of a services stack and of a platform stack (S12, P9, Review Focus 4, 5, 6). Run in-process, with
# every call that reaches Docker, Elasticsearch or the database mocked: a mocked Get-ComposeVersion reaches the script, and
# the real Docker of this machine is never asked (the scratch folders' project names and prefixes are real ones' too).
Describe 'remove.ps1 in a stack role' -Tag 'Unit' {
    BeforeAll {
        $script:RoleServicesFiles = @(
            'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
            'docker-compose/elasticsearch.yml', 'docker-compose/services-elasticsearch.yml', 'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
        )
        $script:RoleTenantFiles = @(
            'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/https.yml', 'docker-compose/shared-elasticsearch.yml',
            'docker-compose/shared-redis.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'
        )
        $script:RoleTenantFilesWithoutElasticsearch = @(
            'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/https.yml', 'docker-compose/shared-redis.yml', 'docker-compose/platform.yml'
        )
        $script:RoleRoots = [System.Collections.Generic.List[string]]::new()

        # A started services stack "svc" and a platform stack "tenant" beside it, each holding the payload (remove.ps1 and its
        # scripts) and the .env of New-SharedStackFixture. The tenant is registered in the services folder.
        function script:New-RoleStacks {
            param([string[]]$PlatformFiles = $script:RoleTenantFiles, [hashtable]$PlatformEnv = @{}, [switch]$Unregistered)

            $platformValues = @{
                COMPOSE_PROJECT_NAME = 'tenant'; PLATFORM_HOSTNAME = 'tenant.dev.internal'; DB_NAME = 'VirtoCommerce_tenant'
                SEARCH_SCOPE = 'tenant'; REDIS_CHANNEL = 'VirtoCommerceChannel-tenant'; PLATFORM_PORT = '8091'
            }
            foreach ($key in $PlatformEnv.Keys) { $platformValues[$key] = $PlatformEnv[$key] }
            $servicesValues = @{ COMPOSE_PROJECT_NAME = 'svc'; SERVICES_NETWORK_NAME = 'svc-shared'; SERVICES_CERTS_VOLUME = 'svc_certs' }
            $fixture = New-SharedStackFixture $script:RoleServicesFiles $PlatformFiles $platformValues $servicesValues
            $script:RoleRoots.Add($fixture.Root)
            $tenantFolder = Join-Path $fixture.Root 'tenant'
            Move-Item -LiteralPath $fixture.PlatformFolder -Destination $tenantFolder
            foreach ($folder in $fixture.ServicesFolder, $tenantFolder) {
                Copy-Payload -Root (Get-TestRepositoryRoot) -Destination $folder
            }
            if (-not $Unregistered) {
                $null = Add-RoleRegistration $fixture.ServicesFolder 'tenant'
            }
            [pscustomobject]@{ Root = $fixture.Root; ServicesFolder = $fixture.ServicesFolder; PlatformFolder = $tenantFolder }
        }

        # Registers a stack $Name in the services folder; its folder is the sibling $Name (created when missing).
        function script:Add-RoleRegistration {
            param([string]$ServicesFolder, [string]$Name)

            $folder = Join-Path (Split-Path -Parent $ServicesFolder) $Name
            $null = New-Item -ItemType Directory -Path $folder -Force
            $table = @{
                COMPOSE_PROJECT_NAME = $Name; PLATFORM_HOSTNAME = "$Name.dev.internal"; DB_NAME = "VirtoCommerce_$Name"; SEARCH_SCOPE = $Name
                REDIS_CHANNEL = "VirtoCommerceChannel-$Name"; REDIS_DATABASE = '0'; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = $Name
            }
            Write-StackRegistration $ServicesFolder (New-StackRegistration $table ([string[]]@('docker-compose/shared-redis.yml')) $folder $Name)
            $folder
        }

        function script:Invoke-RoleRemove {
            # -Script: the remove.ps1 to run; the folder's own by default.
            param([Parameter(Mandatory)][string]$Folder, [string[]]$Switches = @(), [string]$Script)

            $global:LASTEXITCODE = 0
            $arguments = @{ solutionFolder = $Folder; nonInteractive = $true }
            foreach ($switch in $Switches) { $arguments[$switch] = $true }
            if (-not $Script) { $Script = Join-Path $Folder 'remove.ps1' }
            $output = & $Script @arguments *>&1 | Out-String
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
        }

        function script:Get-FolderListing {
            param([string]$Folder)
            @(Get-ChildItem -LiteralPath $Folder -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
        }
    }

    AfterAll {
        Remove-Variable -Name RemoveCalls -Scope Global -ErrorAction Ignore
        foreach ($root in $script:RoleRoots) {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Ignore
        }
    }

    BeforeEach {
        $global:RemoveCalls = [System.Collections.Generic.List[string]]::new()
        Mock Test-DockerComposeAvailable { $true }
        Mock Get-ComposeVersion { '2.40.3' }
        Mock Invoke-DockerCompose { $global:RemoveCalls.Add("compose $($args -join ' ')"); $global:LASTEXITCODE = 0 }
        Mock Stop-SourcePlatform { $false }
        Mock Get-DockerDaemonError { $null }
        Mock Remove-DockerResource { $global:RemoveCalls.Add("remove $Kind $Name"); $null }
        Mock Get-ServicesHealthProblems { $global:RemoveCalls.Add("health $($Needs -join ',')"); , [string[]]@() }
        # The default: no registered stack runs. Docker is never asked about a project.
        Mock Get-RunningStackProjects { , [string[]]@() }
        Mock Remove-StackSearchIndexes { $global:RemoveCalls.Add("indexes $Scope"); $null }
        Mock Remove-StackDatabase { $global:RemoveCalls.Add("database $Provider $DbName"); $null }
    }

    Context 'a platform stack, full remove' {
        It 'checks the servers, takes the project down, drops its indexes and database, removes volumes and images, unregisters and deletes the folder, in that order' {
            $stacks = New-RoleStacks
            $null = Add-RoleRegistration $stacks.ServicesFolder 'mgmt'

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:RemoveCalls) | Should -Be @(
                'health vc-db,es'
                'compose down -v --remove-orphans'
                'indexes tenant'
                'database postgres VirtoCommerce_tenant'
                'remove volume tenant_cms-content-data'
                'remove volume tenant_assets-data'
                'remove volume tenant_modules-data'
                'remove image vc-platform:tenant-latest'
                'remove image vc-frontend:tenant-latest'
            )
            Should -Invoke Remove-StackSearchIndexes -Times 1 -Exactly -ParameterFilter { $EnvValues['STACK_ROLE'] -ceq 'services' -and $EnvValues['ES_PORT'] -and $EnvValues['ELASTIC_PASSWORD'] }
            Should -Invoke Remove-StackDatabase -Times 1 -Exactly -ParameterFilter { $ServicesFolder -ceq $stacks.ServicesFolder }
            $stacks.PlatformFolder | Should -Not -Exist
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Not -Exist
            # The services stack and the other stack's registration are untouched.
            Join-Path $stacks.ServicesFolder 'stacks/mgmt.json' | Should -Exist
            Join-Path $stacks.ServicesFolder '.env' | Should -Exist
        }

        It 'asks only for the database server when the stack uses no Elasticsearch, and drops no index' {
            $stacks = New-RoleStacks -PlatformFiles $script:RoleTenantFilesWithoutElasticsearch

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:RemoveCalls) | Should -Contain 'health vc-db'
            @($global:RemoveCalls) | Should -Not -Contain 'indexes tenant'
            @($global:RemoveCalls) | Should -Contain 'database postgres VirtoCommerce_tenant'
        }

        It 'refuses while the services stack''s servers are not running: exit 1 before down, nothing removed, the registration kept (P9)' {
            $stacks = New-RoleStacks
            Mock Get-ServicesHealthProblems { , [string[]]@("The services stack's vc-db is not running. Start the services stack: run ./start.ps1 in 'x'.") }
            $before = Get-FolderListing $stacks.PlatformFolder

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*vc-db is not running*"
            $run.Output | Should -BeLike '*-keepData*'
            @($global:RemoveCalls) | Should -HaveCount 0
            Get-FolderListing $stacks.PlatformFolder | Should -Be $before
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
        }

        It 'exits 1 before down when the services stack lists no database, since none could be dropped' {
            $stacks = New-RoleStacks
            $servicesEnv = Join-Path $stacks.ServicesFolder '.env'
            Set-Content -LiteralPath $servicesEnv -Value (@(Get-Content -LiteralPath $servicesEnv) -replace '^COMPOSE_FILE=.*$', 'COMPOSE_FILE=docker-compose.yml;docker-compose/services-network.yml')

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*lists no database*-keepData*'
            @($global:RemoveCalls) | Should -HaveCount 0
            $stacks.PlatformFolder | Should -Exist
        }

        It 'exits 1 and removes nothing when Docker cannot tell whether the servers run' {
            $stacks = New-RoleStacks
            Mock Get-ServicesHealthProblems { throw [System.InvalidOperationException]::new("'docker compose ps' in the services folder 'x' failed: daemon is down") }

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*daemon is down*'
            @($global:RemoveCalls) | Should -HaveCount 0
            $stacks.PlatformFolder | Should -Exist
        }

        It 'proceeds with a warning, and skips the indexes, the database and the registration, when the services folder is gone (P9)' {
            $stacks = New-RoleStacks
            Remove-Item -LiteralPath $stacks.ServicesFolder -Recurse -Force

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike "*$($stacks.ServicesFolder)*went with it*"
            @($global:RemoveCalls) | Should -Be @(
                'compose down -v --remove-orphans'
                'remove volume tenant_cms-content-data'
                'remove volume tenant_assets-data'
                'remove volume tenant_modules-data'
                'remove image vc-platform:tenant-latest'
                'remove image vc-frontend:tenant-latest'
            )
            $stacks.PlatformFolder | Should -Not -Exist
        }

        It 'proceeds the same way when the services folder is no longer a services stack' {
            $stacks = New-RoleStacks
            $servicesEnv = Join-Path $stacks.ServicesFolder '.env'
            Set-Content -LiteralPath $servicesEnv -Value (@(Get-Content -LiteralPath $servicesEnv) -replace '^STACK_ROLE=.*$', 'STACK_ROLE=')

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*no longer a services stack*went with it*'
            @($global:RemoveCalls | Where-Object { $_ -like 'indexes*' -or $_ -like 'database*' -or $_ -like 'health*' }) | Should -HaveCount 0
            $stacks.PlatformFolder | Should -Not -Exist
        }

        It 'keeps .env, the folder and the registration, and exits 1 naming the reason, when the indexes cannot be deleted; the database is still dropped' {
            $stacks = New-RoleStacks
            Mock Remove-StackSearchIndexes { $global:RemoveCalls.Add("indexes $Scope"); 'Connection refused (localhost:9201)' }
            $before = Get-FolderListing $stacks.PlatformFolder

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*could not be removed*search indexes*tenant*Connection refused*'
            @($global:RemoveCalls) | Should -Contain 'database postgres VirtoCommerce_tenant'
            Get-FolderListing $stacks.PlatformFolder | Should -Be $before
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
        }

        It 'keeps .env, the folder and the registration, and exits 1 naming the reason, when the database cannot be dropped' {
            $stacks = New-RoleStacks
            Mock Remove-StackDatabase { 'ERROR: database is being accessed by other users' }
            $before = Get-FolderListing $stacks.PlatformFolder

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*could not be removed*database VirtoCommerce_tenant*being accessed by other users*'
            Get-FolderListing $stacks.PlatformFolder | Should -Be $before
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
        }

        It 'exits 1 before down for a platform .env without COMPOSE_PROJECT_NAME, and calls nothing (Review Focus 5)' {
            $stacks = New-RoleStacks -PlatformEnv @{ COMPOSE_PROJECT_NAME = '' }

            $run = Invoke-RoleRemove $stacks.PlatformFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike '*COMPOSE_PROJECT_NAME is empty in .env*'
            @($global:RemoveCalls) | Should -HaveCount 0
            $stacks.PlatformFolder | Should -Exist
        }
    }

    Context 'a platform stack, -keepData' {
        It 'needs no servers: it takes the project down, keeps the volumes, the database, the indexes and the registration, and every file but its own payload' {
            $stacks = New-RoleStacks
            Mock Get-ServicesHealthProblems { throw 'keepData asked for the servers' }

            $run = Invoke-RoleRemove $stacks.PlatformFolder @('keepData')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:RemoveCalls) | Should -Contain 'compose down --remove-orphans'
            @($global:RemoveCalls | Where-Object { $_ -like 'indexes*' -or $_ -like 'database*' -or $_ -like 'remove volume*' }) | Should -HaveCount 0
            Join-Path $stacks.PlatformFolder '.env' | Should -Exist
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
        }
    }

    Context 'a services stack' {
        It 'refuses while a registered stack exists, running or not, naming it and the switch, and calls nothing' {
            $stacks = New-RoleStacks
            $before = Get-FolderListing $stacks.ServicesFolder

            $run = Invoke-RoleRemove $stacks.ServicesFolder

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*tenant ($($stacks.PlatformFolder))*-ignoreStacks*"
            @($global:RemoveCalls) | Should -HaveCount 0
            Get-FolderListing $stacks.ServicesFolder | Should -Be $before
        }

        It 'removes with -ignoreStacks: down -v, the volumes and no image, and the folder with its registry' {
            $stacks = New-RoleStacks

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('ignoreStacks')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:RemoveCalls) | Should -Contain 'compose down -v --remove-orphans'
            @($global:RemoveCalls) | Should -Contain 'remove volume svc_postgres_data'
            @($global:RemoveCalls) | Should -Contain 'remove volume svc_certs'
            @($global:RemoveCalls | Where-Object { $_ -like 'remove image*' }) | Should -HaveCount 0
            $stacks.ServicesFolder | Should -Not -Exist
        }

        # Review Focus 4: a registration whose folder is gone is reported and ignored; stacks/ goes with the folder.
        It 'proceeds when only a stale registration exists, names it, and deletes it with the folder (Review Focus 4)' {
            $stacks = New-RoleStacks -Unregistered
            $goneFolder = Add-RoleRegistration $stacks.ServicesFolder 'gone'
            Remove-Item -LiteralPath $goneFolder -Recurse -Force
            $brokenFile = Join-Path $stacks.ServicesFolder 'stacks/broken.json'
            Set-Content -LiteralPath $brokenFile -Value 'not json'

            $run = Invoke-RoleRemove $stacks.ServicesFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            ([regex]::Matches($run.Output, 'stale', 'IgnoreCase')).Count | Should -Be 2 -Because $run.Output
            $run.Output | Should -BeLike "*gone*$goneFolder*"
            $run.Output | Should -BeLike "*$brokenFile*"
            @($global:RemoveCalls) | Should -Contain 'compose down -v --remove-orphans'
            $stacks.ServicesFolder | Should -Not -Exist
        }

        It 'removes a services stack with no registry at all' {
            $stacks = New-RoleStacks -Unregistered

            $run = Invoke-RoleRemove $stacks.ServicesFolder

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $stacks.ServicesFolder | Should -Not -Exist
        }

        # S12: the services stack's -keepData keeps the registry with .env, so a registered stack alone is no reason to refuse.
        It '-keepData proceeds with a registered stack that does not run, keeps .env and stacks/, and removes no volume' {
            $stacks = New-RoleStacks

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('keepData')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Should -Invoke Get-RunningStackProjects -Times 1 -Exactly -ParameterFilter { @($Registrations).Count -eq 1 -and $Registrations[0].project -ceq 'tenant' }
            @($global:RemoveCalls) | Should -Contain 'compose down --remove-orphans'
            @($global:RemoveCalls | Where-Object { $_ -like 'remove volume*' }) | Should -HaveCount 0
            Join-Path $stacks.ServicesFolder '.env' | Should -Exist
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
            (Get-ChildItem -LiteralPath $stacks.ServicesFolder -Force | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('.env', 'stacks')
            $stacks.PlatformFolder | Should -Exist
        }

        It '-keepData refuses while a registered stack runs, naming it like stop does, and calls nothing' {
            $stacks = New-RoleStacks
            Mock Get-RunningStackProjects { , [string[]]@('tenant') }
            $before = Get-FolderListing $stacks.Root

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('keepData')

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*run on this services stack's servers: tenant ($($stacks.PlatformFolder))*./stop.ps1*-keepData -ignoreStacks*"
            @($global:RemoveCalls) | Should -HaveCount 0
            Get-FolderListing $stacks.Root | Should -Be $before
        }

        It '-keepData -ignoreStacks removes the containers although a registered stack runs, and asks Docker nothing' {
            $stacks = New-RoleStacks
            Mock Get-RunningStackProjects { throw 'ignoreStacks asked which stacks run' }

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('keepData', 'ignoreStacks')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($global:RemoveCalls) | Should -Contain 'compose down --remove-orphans'
            Join-Path $stacks.ServicesFolder 'stacks/tenant.json' | Should -Exist
        }

        It '-keepData proceeds with only a stale registration, warns about it and keeps stacks/ (Review Focus 4)' {
            $stacks = New-RoleStacks -Unregistered
            $goneFolder = Add-RoleRegistration $stacks.ServicesFolder 'gone'
            Remove-Item -LiteralPath $goneFolder -Recurse -Force

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('keepData')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -BeLike '*stale*gone*'
            Join-Path $stacks.ServicesFolder 'stacks/gone.json' | Should -Exist
        }

        # A platform stack registered here whose folder sits inside this one: -keepData keeps it whole.
        It '-keepData keeps a registered platform folder that lies inside the services folder' {
            $stacks = New-RoleStacks -Unregistered
            $nestedFolder = Join-Path $stacks.ServicesFolder 'nested-tenant'
            $null = New-Item -ItemType Directory -Path $nestedFolder -Force
            Set-Content -LiteralPath (Join-Path $nestedFolder '.env') -Value 'STACK_ROLE=platform'
            Set-Content -LiteralPath (Join-Path $nestedFolder 'start.ps1') -Value 'x'
            $table = @{
                COMPOSE_PROJECT_NAME = 'nested-tenant'; PLATFORM_HOSTNAME = 'nested-tenant.dev.internal'; DB_NAME = 'VirtoCommerce_nested_tenant'; SEARCH_SCOPE = 'nested-tenant'
                REDIS_CHANNEL = 'VirtoCommerceChannel-nested-tenant'; REDIS_DATABASE = '0'; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = 'nested-tenant'
            }
            Write-StackRegistration $stacks.ServicesFolder (New-StackRegistration $table ([string[]]@('docker-compose/shared-redis.yml')) $nestedFolder 'nested-tenant')

            $run = Invoke-RoleRemove $stacks.ServicesFolder @('keepData')

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Join-Path $nestedFolder '.env' | Should -Exist
            Join-Path $nestedFolder 'start.ps1' | Should -Exist
            Join-Path $stacks.ServicesFolder 'stacks/nested-tenant.json' | Should -Exist
            (Get-ChildItem -LiteralPath $stacks.ServicesFolder -Force | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('.env', 'nested-tenant', 'stacks')
        }
    }

    # Review Focus 6: an older Compose reads a platform folder as the services stack's project.
    Context 'on Compose 2.23.0' {
        It 'exits 1 naming 2.24.6, runs no docker compose command and deletes nothing: <Role>, <Mode>' -ForEach @(
            @{ Role = 'platform'; Mode = 'full'; Switches = @() }
            @{ Role = 'platform'; Mode = 'keepData'; Switches = @('keepData') }
            @{ Role = 'services'; Mode = 'full'; Switches = @('ignoreStacks') }
            @{ Role = 'services'; Mode = 'keepData'; Switches = @('keepData', 'ignoreStacks') }
        ) {
            $stacks = New-RoleStacks
            $folder = if ($Role -eq 'platform') { $stacks.PlatformFolder } else { $stacks.ServicesFolder }
            Mock Get-ComposeVersion { '2.23.0' }
            $before = Get-FolderListing $stacks.Root

            $run = Invoke-RoleRemove $folder $Switches

            $run.ExitCode | Should -Be 1
            $run.Output | Should -BeLike "*Docker Compose 2.23.0 is too old for a $Role stack: 2.24.6 or later is required*"
            @($global:RemoveCalls) | Should -HaveCount 0
            Should -Invoke Stop-SourcePlatform -Times 0
            Get-FolderListing $stacks.Root | Should -Be $before
        }

        It 'still removes a standalone stack' {
            $folder = New-RemoveScriptFolder
            Mock Get-ComposeVersion { '2.23.0' }

            $run = Invoke-RoleRemove $folder -Script $script:RemoveScript

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $folder | Should -Not -Exist
        }
    }
}
