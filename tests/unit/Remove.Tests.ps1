# Defined outside BeforeAll: Pester reads -Skip at discovery time.
# remove.ps1 talks to the daemon (it refuses to guess "absent" without one), so these runs need a reachable daemon.
$composeMissing = $true
if (Get-Command docker -CommandType Application -ErrorAction Ignore) {
    $null = & docker compose version 2>&1
    $composeAvailable = $LASTEXITCODE -eq 0
    $null = & docker info --format '{{.ServerVersion}}' 2>&1
    $composeMissing = -not $composeAvailable -or $LASTEXITCODE -ne 0
}

BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    $script:RemoveScript = Join-Path (Get-TestRepositoryRoot) 'remove.ps1'

    # A solution folder with a .env that holds the given lines. -Name decides the Compose project name.
    function script:New-RemoveFolder {
        param([string]$Name = 'VirtoLocal', [string[]]$EnvLines = @('START_LOCAL_LAYOUT=2', 'VOLUME_PREFIX='))
        $folder = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/$Name"
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value $EnvLines
        $folder
    }

    # A platform stack folder "tenant" under a fresh parent, its .env made from $Override on top of the defaults; the services
    # folder is a path (it needs not exist: the plan reads the platform .env only).
    function script:New-PlatformPlanFolder {
        param([Parameter(Mandatory)][string]$ServicesFolder, [hashtable]$Override = @{}, [string]$Name = 'tenant', [switch]$WithoutElasticsearch)
        $files = @('../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml')
        if (-not $WithoutElasticsearch) { $files += 'docker-compose/shared-elasticsearch.yml' }
        $files += 'docker-compose/platform.yml'
        $values = [ordered]@{
            START_LOCAL_LAYOUT = '2'; STACK_ROLE = 'platform'; SERVICES_FOLDER = $ServicesFolder; COMPOSE_PROJECT_NAME = $Name
            COMPOSE_PATH_SEPARATOR = ';'; COMPOSE_FILE = $files -join ';'; VOLUME_PREFIX = $Name
            DB_NAME = "VirtoCommerce_$Name"; SEARCH_SCOPE = $Name
        }
        foreach ($key in $Override.Keys) { $values[$key] = $Override[$key] }
        $parent = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $folder = Join-Path $parent $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value @($values.Keys | ForEach-Object { "$_=$($values[$_])" })
        $folder
    }

    # A services stack folder "services" under a fresh parent.
    function script:New-ServicesPlanFolder {
        param([hashtable]$Override = @{})
        $values = [ordered]@{
            START_LOCAL_LAYOUT = '2'; STACK_ROLE = 'services'; COMPOSE_PROJECT_NAME = 'services'; VOLUME_PREFIX = 'services'
            COMPOSE_PATH_SEPARATOR = ';'; COMPOSE_FILE = 'docker-compose.yml;docker-compose/services-network.yml;docker-compose/postgres.yml'
        }
        foreach ($key in $Override.Keys) { $values[$key] = $Override[$key] }
        $folder = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/services"
        $null = New-Item -ItemType Directory -Path $folder -Force
        Set-Content -LiteralPath (Join-Path $folder '.env') -Value @($values.Keys | ForEach-Object { "$_=$($values[$_])" })
        $folder
    }

    function script:Invoke-RemoveScript {
        param([string[]]$Arguments)
        $output = & pwsh -NoProfile -File $script:RemoveScript @Arguments *>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}

Describe 'Remove' -Tag 'Unit' {
    Context 'Test-RemovableFolder' {
        It 'refuses a git checkout' {
            $folder = New-RemoveFolder
            $null = New-Item -ItemType Directory -Path (Join-Path $folder '.git')
            Test-RemovableFolder -Folder $folder | Should -BeFalse
        }

        It 'refuses a worktree, whose .git is a file' {
            $folder = New-RemoveFolder
            Set-Content -LiteralPath (Join-Path $folder '.git') -Value 'gitdir: ../elsewhere'
            Test-RemovableFolder -Folder $folder | Should -BeFalse
        }

        It 'accepts a folder without .git' {
            Test-RemovableFolder -Folder (New-RemoveFolder) | Should -BeTrue
        }
    }

    Context 'Get-RemovalPlan' {
        It 'full plan: down -v, the eleven volumes of VOLUME_PREFIX, both images, the folder' {
            $folder = New-RemoveFolder -Name 'Shop One' -EnvLines 'VOLUME_PREFIX=acme'
            $plan = Get-RemovalPlan -Folder $folder -KeepData $false
            $plan.DownArgs | Should -Be @('down', '-v', '--remove-orphans')
            $plan.Volumes | Should -Be (Get-SolutionVolumeNames -Prefix 'acme')
            $plan.Volumes | Should -HaveCount 11
            $plan.Images | Should -Be @('vc-platform:shopone-latest', 'vc-frontend:shopone-latest')
            $plan.DeletePaths | Should -Be @($folder)
        }

        It 'uses COMPOSE_PROJECT_NAME for the prefix and the images when VOLUME_PREFIX is empty' {
            $folder = New-RemoveFolder -EnvLines 'VOLUME_PREFIX=', 'COMPOSE_PROJECT_NAME=demo'
            $plan = Get-RemovalPlan -Folder $folder -KeepData $false
            $plan.Volumes[0] | Should -BeExactly 'demo_postgres_data'
            $plan.Images[0] | Should -BeExactly 'vc-platform:demo-latest'
        }

        It 'falls back to the folder name for the prefix and the images' {
            $folder = New-RemoveFolder -Name 'My_Shop' -EnvLines 'VOLUME_PREFIX='
            $plan = Get-RemovalPlan -Folder $folder -KeepData $false
            $plan.Volumes[0] | Should -BeExactly 'my_shop_postgres_data'
            $plan.Images[1] | Should -BeExactly 'vc-frontend:my_shop-latest'
        }

        It 'keepData plan: down without -v, no volumes, every child but .env' {
            $folder = New-RemoveFolder -EnvLines 'VOLUME_PREFIX=acme'
            foreach ($child in 'start.ps1', 'docker-compose.yml', '.env.example', '.hidden') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child)
            }
            $null = New-Item -ItemType Directory -Path (Join-Path $folder 'backend/publish') -Force
            $plan = Get-RemovalPlan -Folder $folder -KeepData $true
            $plan.DownArgs | Should -Be @('down', '--remove-orphans')
            @($plan.Volumes) | Should -HaveCount 0
            $plan.Images | Should -HaveCount 2
            $names = $plan.DeletePaths | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object
            $names | Should -Be @('.env.example', '.hidden', 'backend', 'docker-compose.yml', 'start.ps1')
            ($plan.DeletePaths | ForEach-Object { Split-Path -Parent $_ } | Sort-Object -Unique) | Should -Be @($folder)
        }

        # The kept database is migrated up to the last build's versions: the next build compares with its manifest.
        It 'keepData plan keeps vc-package.json, the manifest of the last build' {
            $folder = New-RemoveFolder
            foreach ($child in 'start.ps1', 'vc-package.json') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child)
            }
            $plan = Get-RemovalPlan -Folder $folder -KeepData $true
            $plan.DeletePaths | ForEach-Object { Split-Path -Leaf $_ } | Should -Be @('start.ps1')
        }

        # F6 deletes the payload, not the user's own compose files: Compose fails to load a project whose COMPOSE_FILE
        # names a missing file, so a reinstall would stop at the preflight.
        It 'keepData plan keeps the user''s own compose files that COMPOSE_FILE names: <Label>' -ForEach @(
            @{ Label = 'beside docker-compose.yml'; Own = 'my-override.yml'; Deleted = @('docker-compose', 'docker-compose.yml', 'start.ps1') }
            @{ Label = 'inside docker-compose/'; Own = 'docker-compose/local.yml'; Deleted = @('docker-compose/postgres.yml', 'docker-compose.yml', 'start.ps1') }
        ) {
            $folder = New-RemoveFolder -EnvLines 'COMPOSE_PATH_SEPARATOR=;', "COMPOSE_FILE=docker-compose.yml;docker-compose/postgres.yml;$Own;/elsewhere/wrapper.yml"
            foreach ($child in 'start.ps1', 'docker-compose.yml', 'docker-compose/postgres.yml', $Own) {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child) -Force
            }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $true

            $names = $plan.DeletePaths | ForEach-Object { [System.IO.Path]::GetRelativePath($folder, $_) -replace '\\', '/' } | Sort-Object
            $names | Should -Be ($Deleted | Sort-Object)
        }

        # A link's children live elsewhere: entering it would list files outside the folder for deletion.
        It 'keepData plan never enters a linked folder: one holding a kept file stays whole, another is deleted as a link' -Skip:$IsWindows {
            $root = Split-Path -Parent (New-RemoveFolder)
            $outside = Join-Path $root 'outside'
            $other = Join-Path $root 'other'
            $null = New-Item -ItemType Directory -Path $outside, $other
            foreach ($file in (Join-Path $outside 'my.yml'), (Join-Path $outside 'precious.txt'), (Join-Path $other 'data.txt')) {
                $null = New-Item -ItemType File -Path $file
            }
            $folder = New-RemoveFolder -EnvLines 'COMPOSE_PATH_SEPARATOR=;', 'COMPOSE_FILE=docker-compose.yml;linked/my.yml'
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $folder 'linked') -Target $outside
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $folder 'otherlink') -Target $other

            $plan = Get-RemovalPlan -Folder $folder -KeepData $true

            $plan.DeletePaths | Should -Be @((Join-Path $folder 'otherlink'))
        }

        It 'keepData plan of a folder that holds only .env deletes nothing' {
            $plan = Get-RemovalPlan -Folder (New-RemoveFolder) -KeepData $true
            @($plan.DeletePaths) | Should -HaveCount 0
        }

        It 'names the virto_* volumes of a migrated layout 1 folder' {
            $folder = New-RemoveFolder -Name 'VirtoLocal' -EnvLines 'DB_PROVIDER=postgres', 'DB_PASSWORD=secret'
            $template = Read-EnvFile -Path (Join-Path (Get-TestRepositoryRoot) '.env.example')
            $migration = Convert-EnvToLayout2 -Document (Read-EnvFile -Path (Join-Path $folder '.env')) -Template $template
            Write-EnvFile -Document $migration.Document -Path (Join-Path $folder '.env')
            $plan = Get-RemovalPlan -Folder $folder -KeepData $false
            $plan.Volumes | Should -Contain 'virto_postgres_data'
            $plan.Volumes | Should -Contain 'virto_redisdata'
            $plan.Images | Should -Be @('vc-platform:virtolocal-latest', 'vc-frontend:virtolocal-latest')
        }

        It 'works on a folder without .env, using the folder name' {
            $folder = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/Bare"
            $null = New-Item -ItemType Directory -Path $folder -Force
            (Get-RemovalPlan -Folder $folder -KeepData $false).Volumes[0] | Should -BeExactly 'bare_postgres_data'
        }
    }

    Context 'Get-RemovalPlan in a stack role' {
        It 'a standalone plan has no role, no services folder and nothing to drop' {
            $plan = Get-RemovalPlan -Folder (New-RemoveFolder) -KeepData $false

            $plan.Role | Should -BeExactly ''
            # Not applicable, which is not "nothing registered".
            $null -eq $plan.Registrations | Should -BeTrue
            $plan.ServicesFolder | Should -BeNullOrEmpty
            $plan.DropDatabase | Should -BeNullOrEmpty
            $plan.DropIndexScope | Should -BeNullOrEmpty
        }

        It 'full platform plan: its own three volumes, the images, its database and index scope, the folder' {
            $servicesFolder = New-ServicesPlanFolder
            $folder = New-PlatformPlanFolder -ServicesFolder $servicesFolder

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            $plan.Role | Should -BeExactly 'platform'
            $plan.ProjectName | Should -BeExactly 'tenant'
            $null -eq $plan.Registrations | Should -BeTrue
            $plan.DownArgs | Should -Be @('down', '-v', '--remove-orphans')
            $plan.Volumes | Should -Be @('tenant_cms-content-data', 'tenant_assets-data', 'tenant_platform-modules', 'tenant_modules-data')
            $plan.Images | Should -Be @('vc-platform:tenant-latest', 'vc-frontend:tenant-latest')
            $plan.ServicesFolder | Should -BeExactly $servicesFolder
            $plan.DropDatabase | Should -BeExactly 'VirtoCommerce_tenant'
            $plan.DropIndexScope | Should -BeExactly 'tenant'
            $plan.DeletePaths | Should -Be @($folder)
        }

        It 'a platform plan never lists a server volume or the certificates volume' {
            $folder = New-PlatformPlanFolder -ServicesFolder (New-ServicesPlanFolder) -Override @{ VOLUME_PREFIX = 'services' }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            foreach ($forbidden in 'postgres_data', 'mysql_data', 'mssql_data', 'esdata01', 'redisdata', 'certs') {
                $plan.Volumes | Should -Not -Contain "services_$forbidden"
            }
            $plan.Volumes | ForEach-Object { $_ | Should -Match '_(cms-content-data|assets-data|platform-modules|modules-data)$' }
        }

        It 'resolves a relative SERVICES_FOLDER against the platform folder' {
            $servicesFolder = New-ServicesPlanFolder
            $folder = New-PlatformPlanFolder -ServicesFolder '../services'
            Move-Item -LiteralPath $servicesFolder -Destination (Join-Path (Split-Path -Parent $folder) 'services')

            (Get-RemovalPlan -Folder $folder -KeepData $false).ServicesFolder | Should -BeExactly (Join-Path (Split-Path -Parent $folder) 'services')
        }

        It 'drops no index scope for a platform stack that uses no Elasticsearch' {
            $folder = New-PlatformPlanFolder -ServicesFolder (New-ServicesPlanFolder) -WithoutElasticsearch

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            $plan.DropIndexScope | Should -BeNullOrEmpty
            $plan.DropDatabase | Should -BeExactly 'VirtoCommerce_tenant'
        }

        # An empty value must never fall back to what a standalone stack uses: VirtoCommerce3 and the scope "default" are
        # another stack's, and the services stack's own database holds them.
        It 'takes the P11 defaults of the project for an empty DB_NAME and SEARCH_SCOPE, never the standalone ones' {
            $folder = New-PlatformPlanFolder -ServicesFolder (New-ServicesPlanFolder) -Name 'my-tenant' -Override @{ DB_NAME = ''; SEARCH_SCOPE = ''; VOLUME_PREFIX = '' }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            $plan.DropDatabase | Should -BeExactly 'VirtoCommerce_my_tenant'
            $plan.DropIndexScope | Should -BeExactly 'my-tenant'
            $plan.Volumes[0] | Should -BeExactly 'my-tenant_cms-content-data'
        }

        It 'keepData platform plan: down without -v, no volume, nothing to drop, every child but .env' {
            $folder = New-PlatformPlanFolder -ServicesFolder (New-ServicesPlanFolder)
            foreach ($child in 'start.ps1', 'docker-compose.yml') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child)
            }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $true

            $plan.DownArgs | Should -Be @('down', '--remove-orphans')
            @($plan.Volumes) | Should -HaveCount 0
            $plan.DropDatabase | Should -BeNullOrEmpty
            $plan.DropIndexScope | Should -BeNullOrEmpty
            ($plan.DeletePaths | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object) | Should -Be @('docker-compose.yml', 'start.ps1')
        }

        It 'full services plan: no image, the servers'' volumes, nothing to drop, the folder' {
            $folder = New-ServicesPlanFolder

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            $plan.Role | Should -BeExactly 'services'
            @($plan.Images) | Should -HaveCount 0
            $plan.Volumes | Should -Contain 'services_postgres_data'
            $plan.Volumes | Should -Contain 'services_esdata01'
            $plan.Volumes | Should -Contain 'services_certs'
            $plan.ServicesFolder | Should -BeExactly $folder
            $plan.DropDatabase | Should -BeNullOrEmpty
            $plan.DropIndexScope | Should -BeNullOrEmpty
            $plan.DeletePaths | Should -Be @($folder)
        }

        It 'keepData services plan keeps stacks/ beside .env, and deletes the other children' {
            $folder = New-ServicesPlanFolder
            $null = New-Item -ItemType Directory -Path (Join-Path $folder 'stacks') -Force
            foreach ($child in 'stacks/tenant.json', 'stacks/.lock', 'start.ps1', 'docker-compose.yml') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child)
            }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $true

            @($plan.Images) | Should -HaveCount 0
            @($plan.Volumes) | Should -HaveCount 0
            ($plan.DeletePaths | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object) | Should -Be @('docker-compose.yml', 'start.ps1')
        }

        # Review fix: -keepData keeps the registry, and a registered platform stack that sits inside the services folder is not
        # the services stack's to delete. A stale registration, and an unregistered folder whose .env names no platform
        # stack of this services folder, are no such stack.
        It 'keepData services plan keeps a registered platform folder inside it whole, and deletes every other child (a stale registration and an unregistered folder keep nothing)' {
            $folder = New-ServicesPlanFolder
            foreach ($child in 'stacks/placeholder', 'start.ps1', 'registered/.env', 'registered/start.ps1', 'unregistered/.env', 'gone/.env') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child) -Force
            }
            $platformTable = {
                param([string]$Name)
                @{
                    COMPOSE_PROJECT_NAME = $Name; PLATFORM_HOSTNAME = "$Name.dev.internal"; DB_NAME = "VirtoCommerce_$Name"; SEARCH_SCOPE = $Name
                    REDIS_CHANNEL = "VirtoCommerceChannel-$Name"; REDIS_DATABASE = '0'; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = $Name
                }
            }
            foreach ($name in 'registered', 'gone') {
                Write-StackRegistration $folder (New-StackRegistration (& $platformTable $name) ([string[]]@('docker-compose/shared-redis.yml')) (Join-Path $folder $name) $name)
            }
            Remove-Item -LiteralPath (Join-Path $folder 'gone') -Recurse -Force

            $plan = Get-RemovalPlan -Folder $folder -KeepData $true

            # The registry, every entry with its State, for remove.ps1's guards.
            @($plan.Registrations | ForEach-Object { "$($_.project):$($_.State)" }) | Should -Be @('gone:Stale', 'registered:Live')
            $relative = $plan.DeletePaths | ForEach-Object { [System.IO.Path]::GetRelativePath($folder, $_) -replace '\\', '/' } | Sort-Object
            @($relative | Where-Object { $_ -eq 'registered' -or $_ -like 'registered/*' }) | Should -HaveCount 0
            $relative | Should -Contain 'start.ps1'
            $relative | Should -Contain 'unregistered'
            @($relative | Where-Object { $_ -eq 'stacks' -or $_ -like 'stacks/*' -or $_ -eq '.env' }) | Should -HaveCount 0
        }

        # Only -ignoreStacks reaches a full services remove with a registered stack. It takes that stack's servers away, but
        # a platform stack's files are not the services stack's to delete: its folder inside this one stays whole.
        It 'full services plan keeps a registered platform folder inside it, and deletes every other child, stacks/ included' {
            $folder = New-ServicesPlanFolder
            $null = New-Item -ItemType File -Path (Join-Path $folder 'registered/.env') -Force
            Write-StackRegistration $folder (New-StackRegistration @{
                    COMPOSE_PROJECT_NAME = 'registered'; PLATFORM_HOSTNAME = 'registered.dev.internal'; DB_NAME = 'VirtoCommerce_registered'; SEARCH_SCOPE = 'registered'
                    REDIS_CHANNEL = 'VirtoCommerceChannel-registered'; REDIS_DATABASE = '0'; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = 'registered'
                } ([string[]]@('docker-compose/shared-redis.yml')) (Join-Path $folder 'registered') 'registered')

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            $relative = @($plan.DeletePaths | ForEach-Object { [System.IO.Path]::GetRelativePath($folder, $_) -replace '\\', '/' } | Sort-Object)
            $relative | Should -Be @('.env', 'stacks')
            @($plan.KeptPaths) | Should -Be @((Join-Path $folder 'registered'))
        }

        # A missing or unreadable registration names no folder: a child folder's own .env says that it is a platform stack here.
        It 'services plan keeps, once each, a child folder whose .env is a platform stack of this services folder, registered or not' {
            $folder = New-ServicesPlanFolder
            foreach ($name in 'registered', 'unregistered') {
                $null = New-Item -ItemType Directory -Path (Join-Path $folder $name) -Force
                Set-Content -LiteralPath (Join-Path $folder "$name/.env") -Value 'STACK_ROLE=platform', 'SERVICES_FOLDER=..'
            }
            Write-StackRegistration $folder (New-StackRegistration @{
                    COMPOSE_PROJECT_NAME = 'registered'; PLATFORM_HOSTNAME = 'registered.dev.internal'; DB_NAME = 'VirtoCommerce_registered'; SEARCH_SCOPE = 'registered'
                    REDIS_CHANNEL = 'VirtoCommerceChannel-registered'; REDIS_DATABASE = '0'; PLATFORM_PORT = '9000'; FRONTEND_PORT = '9443'; VOLUME_PREFIX = 'registered'
                } ([string[]]@('docker-compose/shared-redis.yml')) (Join-Path $folder 'registered') 'registered')

            $plan = Get-RemovalPlan -Folder $folder -KeepData $false

            @($plan.KeptPaths) | Should -Be @((Join-Path $folder 'registered'), (Join-Path $folder 'unregistered'))
        }

        # Task 3 note: the services folder may sit inside the platform folder (SERVICES_FOLDER=./services). Deleting it would
        # destroy the services stack's .env, its secrets and its registry.
        It 'full platform plan with the services folder inside it deletes every child but that folder (<Mode>)' -ForEach @(
            @{ Mode = 'full'; KeepData = $false }
            @{ Mode = 'keepData'; KeepData = $true }
        ) {
            $folder = New-PlatformPlanFolder -ServicesFolder './services'
            $servicesFolder = Join-Path $folder 'services'
            $null = New-Item -ItemType Directory -Path (Join-Path $servicesFolder 'stacks') -Force
            foreach ($child in 'services/.env', 'services/docker-compose.yml', 'services/stacks/tenant.json', 'start.ps1', 'docker-compose/platform.yml', 'backend/x.txt') {
                $null = New-Item -ItemType File -Path (Join-Path $folder $child) -Force
            }

            $plan = Get-RemovalPlan -Folder $folder -KeepData $KeepData

            $relative = $plan.DeletePaths | ForEach-Object { [System.IO.Path]::GetRelativePath($folder, $_) -replace '\\', '/' } | Sort-Object
            $relative | Should -Not -Contain '.'
            @($relative | Where-Object { $_ -eq 'services' -or $_ -like 'services/*' }) | Should -HaveCount 0
            $relative | Should -Contain 'start.ps1'
            $relative | Should -Contain 'backend'
            $relative | Should -Contain 'docker-compose'
            # A full remove takes .env too; keepData keeps it.
            if ($KeepData) { $relative | Should -Not -Contain '.env' } else { $relative | Should -Contain '.env' }
        }
    }

    Context 'remove.ps1' {
        It 'refuses a git checkout and leaves it untouched' {
            $folder = New-RemoveFolder
            $null = New-Item -ItemType Directory -Path (Join-Path $folder '.git')
            $result = Invoke-RemoveScript @('-solutionFolder', $folder, '-nonInteractive')
            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match 'git'
            Test-Path -LiteralPath (Join-Path $folder '.env') | Should -BeTrue
        }

        It 'keeps .env and the folder, and exits 1, when the Docker daemon cannot be reached' -Skip:$IsWindows {
            # A fake docker: the Compose plugin answers, the daemon does not.
            $bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType Directory -Path $bin
            $fake = Join-Path $bin 'docker'
            Set-Content -LiteralPath $fake -Value "#!/bin/sh`nif [ `"`$1 `$2`" = 'compose version' ]; then echo 2.40.3; exit 0; fi`necho 'Cannot connect to the Docker daemon' >&2`nexit 1"
            & chmod +x $fake
            $folder = New-RemoveFolder -Name "rm-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
            $previousPath = $env:PATH
            $env:PATH = "$bin$([System.IO.Path]::PathSeparator)$previousPath"
            try {
                $result = Invoke-RemoveScript @('-nonInteractive', '-solutionFolder', $folder)
            }
            finally {
                $env:PATH = $previousPath
            }

            $result.ExitCode | Should -Be 1
            $result.Output | Should -Match 'Cannot connect to the Docker daemon'
            Join-Path $folder '.env' | Should -Exist
        }

        It 'removes the folder it is run from' -Skip:$composeMissing {
            # A unique folder name keeps the volume and image names it derives from matching nothing real.
            $folder = New-RemoveFolder -Name "rm-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
            Push-Location -LiteralPath $folder
            try {
                $result = Invoke-RemoveScript @('-nonInteractive', '-solutionFolder', $folder)
            }
            finally {
                Pop-Location
            }
            $result.ExitCode | Should -Be 0
            Test-Path -LiteralPath $folder | Should -BeFalse
        }

        It 'stops a platform run from source before it deletes anything (<Mode>)' -Skip:$composeMissing -ForEach @(
            @{ Mode = 'full'; Arguments = @() }
            @{ Mode = 'keepData'; Arguments = @('-keepData') }
        ) {
            $folder = New-RemoveFolder -Name "rm-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
            $command = [pscustomobject]@{
                FilePath         = (Get-Process -Id $PID).Path
                Arguments        = [string[]]@('-NoProfile', '-Command', 'Start-Sleep -Seconds 120')
                WorkingDirectory = $folder
            }
            $processId = Start-SourcePlatform -Command $command -LogDir (Get-SourcePlatformLogDir -SolutionFolder $folder)
            try {
                $result = Invoke-RemoveScript (@('-nonInteractive', '-solutionFolder', $folder) + $Arguments)

                $result.ExitCode | Should -Be 0
                $deadline = [datetime]::UtcNow.AddSeconds(30)
                while ([datetime]::UtcNow -lt $deadline -and (Get-Process -Id $processId -ErrorAction Ignore) -and -not (Get-Process -Id $processId).HasExited) {
                    Start-Sleep -Milliseconds 200
                }
                $process = Get-Process -Id $processId -ErrorAction Ignore
                ((-not $process) -or $process.HasExited) | Should -BeTrue
            }
            finally {
                Get-Process -Id $processId -ErrorAction Ignore | Stop-Process -Force -ErrorAction Ignore
            }
        }

        It 'stops on a folder that has no .env' {
            $folder = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N'))/NoEnv"
            $null = New-Item -ItemType Directory -Path $folder -Force
            $result = Invoke-RemoveScript @('-solutionFolder', $folder, '-nonInteractive')
            $result.ExitCode | Should -Not -Be 0
            $result.Output | Should -Match '\.env'
            Test-Path -LiteralPath $folder | Should -BeTrue
        }
    }
}
