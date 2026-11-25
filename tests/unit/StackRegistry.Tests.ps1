BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"

    function script:New-StackFolder {
        # An empty folder named $Name under the test drive; returns its path.
        param([string]$Name)

        $folder = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        $folder
    }

    function script:New-Registration {
        # A registration as Get-StackRegistrations returns it: the S9 values of project $Project, then the overrides.
        param([string]$Project, [string]$Folder, [hashtable]$Values = @{}, [bool]$Stale = $false)

        $registration = [ordered]@{
            schema           = 1
            project          = $Project
            folder           = $Folder
            dbName           = "VirtoCommerce_$Project"
            searchScope      = $Project
            redisChannel     = "VirtoCommerceChannel-$Project"
            redisDatabase    = 0
            platformHostname = "$Project.dev.internal"
            platformPort     = 8090
            frontendPort     = 443
            volumePrefix     = $Project
            usesElasticsearch = $true
            usesRedis        = $true
            Stale            = $Stale
        }
        foreach ($key in $Values.Keys) {
            $registration[$key] = $Values[$key]
        }
        [pscustomobject]$registration
    }

    function script:Get-TestEnvValues {
        # The merged .env table of a platform stack, the S9 keys of project "alpha" unless overridden.
        param([hashtable]$Values = @{})

        $table = [ordered]@{
            STACK_ROLE        = 'platform'
            DB_NAME           = 'VirtoCommerce_alpha'
            SEARCH_SCOPE      = 'alpha'
            REDIS_CHANNEL     = 'VirtoCommerceChannel-alpha'
            REDIS_DATABASE    = '3'
            PLATFORM_HOSTNAME = 'alpha.dev.internal'
            PLATFORM_PORT     = '8091'
            FRONTEND_PORT     = '444'
            VOLUME_PREFIX     = ''
        }
        foreach ($key in $Values.Keys) {
            $table[$key] = $Values[$key]
        }
        $table
    }

    function script:Join-Values {
        # The hashtable $Base with the entries of $Override on top.
        param([hashtable]$Base, [hashtable]$Override)

        $merged = $Base.Clone()
        foreach ($key in $Override.Keys) {
            $merged[$key] = $Override[$key]
        }
        $merged
    }
}

Describe 'StackRegistry' -Tag 'Unit' {
    Context 'Get-StackRegistryPath' {
        It 'is stacks/<project>.json in the services folder' {
            Get-StackRegistryPath -ServicesFolder '/srv/services' -ProjectName 'alpha' |
                Should -Be (Join-Path (Join-Path '/srv/services' 'stacks') 'alpha.json')
        }

        It 'throws for a project name that is not a plain Compose project name: "<Name>"' -ForEach @(
            @{ Name = '../evil' }
            @{ Name = 'a/b' }
            @{ Name = 'a\b' }
            @{ Name = '..' }
            @{ Name = '.hidden' }
            @{ Name = 'Alpha' }
        ) {
            { Get-StackRegistryPath -ServicesFolder '/srv/services' -ProjectName $Name } |
                Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'New-StackRegistration' {
        It 'collects the S9 values, the ports, the volume prefix and the servers the stack uses' {
            $folder = New-StackFolder 'alpha'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @(
                '../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml',
                'docker-compose/shared-redis.yml', 'docker-compose/platform.yml'
            ) -SolutionFolder $folder -ProjectName 'alpha'

            $registration.schema | Should -Be 1
            $registration.project | Should -BeExactly 'alpha'
            $registration.folder | Should -BeExactly $folder
            $registration.dbName | Should -BeExactly 'VirtoCommerce_alpha'
            $registration.searchScope | Should -BeExactly 'alpha'
            $registration.redisChannel | Should -BeExactly 'VirtoCommerceChannel-alpha'
            $registration.redisDatabase | Should -Be 3
            $registration.redisDatabase | Should -BeOfType ([int])
            $registration.platformHostname | Should -BeExactly 'alpha.dev.internal'
            $registration.platformPort | Should -Be 8091
            $registration.platformPort | Should -BeOfType ([int])
            $registration.frontendPort | Should -Be 444
            $registration.volumePrefix | Should -BeExactly 'alpha'
            $registration.usesElasticsearch | Should -BeFalse
            $registration.usesRedis | Should -BeTrue
        }

        It 'takes VOLUME_PREFIX when it is set, the project name otherwise' {
            $folder = New-StackFolder 'alpha'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues @{ VOLUME_PREFIX = 'custom' }) -ComposeFiles @() -SolutionFolder $folder -ProjectName 'alpha'
            $registration.volumePrefix | Should -BeExactly 'custom'
        }

        It 'reads Elasticsearch from the shared marker' {
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @('docker-compose/shared-elasticsearch.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha'
            $registration.usesElasticsearch | Should -BeTrue
            $registration.usesRedis | Should -BeFalse
        }

        It 'counts an empty REDIS_DATABASE as 0, as Compose does' {
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues @{ REDIS_DATABASE = '' }) -ComposeFiles @() -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha'
            $registration.redisDatabase | Should -Be 0
        }

        It 'derives an empty isolation key from the project name (P11)' {
            $values = Get-TestEnvValues @{ DB_NAME = ''; SEARCH_SCOPE = ''; REDIS_CHANNEL = ''; PLATFORM_HOSTNAME = '' }
            $registration = New-StackRegistration -EnvValues $values -ComposeFiles @() -SolutionFolder (New-StackFolder 'my_stack') -ProjectName 'my-stack'
            $registration.dbName | Should -BeExactly 'VirtoCommerce_my_stack'
            $registration.searchScope | Should -BeExactly 'my-stack'
            $registration.redisChannel | Should -BeExactly 'VirtoCommerceChannel-my-stack'
            $registration.platformHostname | Should -BeExactly 'my-stack.dev.internal'
        }

        It 'throws naming the key when <Key> is not a number' -ForEach @(
            @{ Key = 'PLATFORM_PORT'; Value = '' }
            @{ Key = 'FRONTEND_PORT'; Value = 'https' }
            @{ Key = 'REDIS_DATABASE'; Value = 'x' }
        ) {
            $values = Get-TestEnvValues @{ $Key = $Value }
            { New-StackRegistration -EnvValues $values -ComposeFiles @() -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha' } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "*$Key*"
        }
    }

    Context 'Write-StackRegistration and Get-StackRegistrations' {
        It 'reads a missing stacks folder as empty' {
            $servicesFolder = New-StackFolder 'services-none'
            $result = Get-StackRegistrations -ServicesFolder $servicesFolder
            $result.Count | Should -Be 0
        }

        It 'round-trips a registration, adding Stale = false for an existing folder' {
            $servicesFolder = New-StackFolder 'services-rt'
            $stackFolder = New-StackFolder 'alpha-rt'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @('docker-compose/shared-redis.yml') -SolutionFolder $stackFolder -ProjectName 'alpha'

            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder
            $read.Count | Should -Be 1
            $read[0].Stale | Should -BeFalse
            foreach ($property in $registration.PSObject.Properties) {
                $read[0].($property.Name) | Should -Be $property.Value -Because "the property '$($property.Name)' is kept"
            }
        }

        It 'writes UTF-8 without a BOM, with the schema, no secrets, and leaves no temporary file' {
            $servicesFolder = New-StackFolder 'services-file'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues @{ DB_PASSWORD = 'secret-value' }) -ComposeFiles @() -SolutionFolder (New-StackFolder 'alpha-file') -ProjectName 'alpha'

            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration

            $path = Get-StackRegistryPath -ServicesFolder $servicesFolder -ProjectName 'alpha'
            $bytes = [System.IO.File]::ReadAllBytes($path)
            $bytes[0] | Should -Be ([byte][char]'{')
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
            ($text | ConvertFrom-Json).schema | Should -Be 1
            $text | Should -Not -Match 'secret-value'
            Test-Path -LiteralPath "$path.tmp" | Should -BeFalse
        }

        It 'replaces the file of the same project' {
            $servicesFolder = New-StackFolder 'services-replace'
            $stackFolder = New-StackFolder 'alpha-replace'
            foreach ($scope in 'first', 'second') {
                $registration = New-StackRegistration -EnvValues (Get-TestEnvValues @{ SEARCH_SCOPE = $scope }) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName 'alpha'
                Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration
            }

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder
            $read.Count | Should -Be 1
            $read[0].searchScope | Should -BeExactly 'second'
        }

        It 'flags an entry whose folder is gone as stale' {
            $servicesFolder = New-StackFolder 'services-stale'
            $stackFolder = New-StackFolder 'alpha-stale'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName 'alpha'
            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration
            Remove-Item -LiteralPath $stackFolder -Recurse -Force

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder
            $read[0].project | Should -BeExactly 'alpha'
            $read[0].Stale | Should -BeTrue
        }

        It 'reports an unreadable file as stale with an Error, and still reads the others' -ForEach @(
            @{ Content = '{ not json' }
            @{ Content = '[]' }
            @{ Content = '{"schema": 2, "project": "broken", "folder": "/x"}' }
            @{ Content = '{"schema": 1, "project": "broken"}' }
        ) {
            $servicesFolder = New-StackFolder "services-bad-$([guid]::NewGuid().ToString('N'))"
            $stackFolder = New-StackFolder "alpha-bad-$([guid]::NewGuid().ToString('N'))"
            Write-StackRegistration -ServicesFolder $servicesFolder -Registration (New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName 'alpha')
            [System.IO.File]::WriteAllText((Get-StackRegistryPath -ServicesFolder $servicesFolder -ProjectName 'broken'), $Content)

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder

            $read.Count | Should -Be 2
            $broken = $read | Where-Object { $_.project -ceq 'broken' }
            $broken.Stale | Should -BeTrue
            $broken.Error | Should -Not -BeNullOrEmpty
            ($read | Where-Object { $_.project -ceq 'alpha' }).Stale | Should -BeFalse
        }
    }

    Context 'Remove-StackRegistration' {
        It 'deletes the file and says so' {
            $servicesFolder = New-StackFolder 'services-remove'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder (New-StackFolder 'alpha-remove') -ProjectName 'alpha'
            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration

            Remove-StackRegistration -ServicesFolder $servicesFolder -ProjectName 'alpha' | Should -BeTrue

            Test-Path -LiteralPath (Get-StackRegistryPath -ServicesFolder $servicesFolder -ProjectName 'alpha') | Should -BeFalse
        }

        It 'returns false when there is nothing to remove' {
            Remove-StackRegistration -ServicesFolder (New-StackFolder 'services-remove-none') -ProjectName 'alpha' | Should -BeFalse
        }
    }

    Context 'Get-FreeRedisDatabase' {
        It 'gives 0 when nothing is registered' {
            Get-FreeRedisDatabase -Registrations @() -ProjectName 'alpha' | Should -Be 0
        }

        It 'skips the indexes other stacks use' {
            $registrations = @(
                New-Registration 'beta' '/b' @{ redisDatabase = 0 }
                New-Registration 'gamma' '/g' @{ redisDatabase = 1 }
            )
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 2
        }

        It 'takes the lowest gap, not the one after the highest' {
            $registrations = @(
                New-Registration 'beta' '/b' @{ redisDatabase = 0 }
                New-Registration 'gamma' '/g' @{ redisDatabase = 2 }
            )
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 1
        }

        It 'ignores a stale entry''s index' {
            $registrations = @(New-Registration 'beta' '/b' @{ redisDatabase = 0 } -Stale $true)
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 0
        }

        It 'ignores the stack''s own index' {
            $registrations = @(
                New-Registration 'alpha' '/a' @{ redisDatabase = 0 }
                New-Registration 'beta' '/b' @{ redisDatabase = 1 }
            )
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 0
        }

        It 'gives $null when 0 to 15 are all taken' {
            $registrations = @(0..15 | ForEach-Object { New-Registration "stack-$_" "/s$_" @{ redisDatabase = $_ } })
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -BeNullOrEmpty
        }

        It 'gives the last index when only 15 is free' {
            $registrations = @(0..14 | ForEach-Object { New-Registration "stack-$_" "/s$_" @{ redisDatabase = $_ } })
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 15
        }
    }

    Context 'Get-IsolationConflicts' {
        BeforeAll {
            $script:Own = New-Registration 'alpha' '/a'
            $script:Distinct = @{
                dbName = 'db-b'; searchScope = 'scope-b'; redisChannel = 'channel-b'; redisDatabase = 5
                platformHostname = 'b.dev.internal'; platformPort = 9001; frontendPort = 9002; volumePrefix = 'prefix-b'
            }
        }

        It 'finds nothing when every value differs' {
            $other = New-Registration 'beta' '/b' $script:Distinct
            (Get-IsolationConflicts -Registration $script:Own -Others @($other) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'finds nothing without other stacks' {
            (Get-IsolationConflicts -Registration $script:Own -Others @() -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'reports a clash of <Key> with the stack and its folder' -ForEach @(
            @{ Key = 'DB_NAME'; Property = 'dbName'; Value = 'VirtoCommerce_alpha' }
            @{ Key = 'SEARCH_SCOPE'; Property = 'searchScope'; Value = 'alpha' }
            @{ Key = 'REDIS_CHANNEL'; Property = 'redisChannel'; Value = 'VirtoCommerceChannel-alpha' }
            @{ Key = 'REDIS_DATABASE'; Property = 'redisDatabase'; Value = 0 }
            @{ Key = 'PLATFORM_HOSTNAME'; Property = 'platformHostname'; Value = 'alpha.dev.internal' }
            @{ Key = 'PLATFORM_PORT'; Property = 'platformPort'; Value = 8090 }
            @{ Key = 'FRONTEND_PORT'; Property = 'frontendPort'; Value = 443 }
            @{ Key = 'VOLUME_PREFIX'; Property = 'volumePrefix'; Value = 'alpha' }
        ) {
            $values = $script:Distinct.Clone()
            $values[$Property] = $Value
            $other = New-Registration 'beta' '/work/beta' $values

            $conflicts = Get-IsolationConflicts -Registration $script:Own -Others @($other) -ServicesVolumePrefix 'services'

            $conflicts.Count | Should -Be 1
            $conflicts[0] | Should -BeExactly "$Key '$Value' is already used by the stack 'beta' (/work/beta). Set another $Key in .env."
        }

        It 'reports one message per clash, across stacks' {
            $first = New-Registration 'beta' '/b' (Join-Values $script:Distinct @{ dbName = 'VirtoCommerce_alpha'; platformPort = 8090 })
            $second = New-Registration 'gamma' '/g' (Join-Values $script:Distinct @{ searchScope = 'alpha' })

            $conflicts = Get-IsolationConflicts -Registration $script:Own -Others @($first, $second) -ServicesVolumePrefix 'services'

            $conflicts.Count | Should -Be 3
            $conflicts | Should -Contain "DB_NAME 'VirtoCommerce_alpha' is already used by the stack 'beta' (/b). Set another DB_NAME in .env."
            $conflicts | Should -Contain "PLATFORM_PORT '8090' is already used by the stack 'beta' (/b). Set another PLATFORM_PORT in .env."
            $conflicts | Should -Contain "SEARCH_SCOPE 'alpha' is already used by the stack 'gamma' (/g). Set another SEARCH_SCOPE in .env."
        }

        It 'compares hostnames, scopes and database names without regard to case' {
            $other = New-Registration 'beta' '/b' (Join-Values $script:Distinct @{ platformHostname = 'ALPHA.dev.internal'; searchScope = 'ALPHA'; dbName = 'virtocommerce_ALPHA' })
            (Get-IsolationConflicts -Registration $script:Own -Others @($other) -ServicesVolumePrefix 'services').Count | Should -Be 3
        }

        It 'gives no conflict with the registration of the same project (Review Focus 2: start run again)' {
            $itself = New-Registration 'alpha' '/a'
            (Get-IsolationConflicts -Registration $script:Own -Others @($itself) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'gives no conflict with a stale entry (Review Focus 4)' {
            $stale = New-Registration 'beta' '/gone' @{} -Stale $true
            (Get-IsolationConflicts -Registration $script:Own -Others @($stale) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'reports the services stack''s own volume prefix' {
            $conflicts = Get-IsolationConflicts -Registration (New-Registration 'alpha' '/a' @{ volumePrefix = 'services' }) -Others @() -ServicesVolumePrefix 'services'
            $conflicts.Count | Should -Be 1
            $conflicts[0] | Should -BeExactly "VOLUME_PREFIX 'services' is the services stack's own prefix. Set another VOLUME_PREFIX in .env."
        }
    }
}

Describe 'Open-StackRegistryLock' -Tag 'Unit' {
    BeforeEach {
        Mock Start-Sleep { }
        $script:ServicesFolder = New-StackFolder "services-$([guid]::NewGuid().ToString('N'))"
    }

    It 'takes the lock in stacks/.lock of the services folder, creating the folder, and a second taker is refused with the message while it is held' {
        $held = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        try {
            Join-Path $script:ServicesFolder 'stacks/.lock' | Should -Exist

            { Open-StackRegistryLock -ServicesFolder $script:ServicesFolder -Attempts 3 } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "another start is registering a stack in $($script:ServicesFolder); try again"
            # It retried by count, with a pause between the attempts, and not once.
            Should -Invoke Start-Sleep -Times 2 -Exactly
        }
        finally {
            $held.Dispose()
        }
    }

    It 'can be taken again once the holder released it' {
        $first = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        $first.Dispose()

        $second = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        $second.Dispose()
    }

    It 'is not a registration: the registry reads nothing from the lock file' {
        $held = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        try {
            # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
            $registrations = Get-StackRegistrations -ServicesFolder $script:ServicesFolder
            $registrations.Count | Should -Be 0
        }
        finally {
            $held.Dispose()
        }
    }

    It 'gets the lock on a later attempt when the holder lets go meanwhile' {
        $script:Held = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        Mock Start-Sleep { $script:Held.Dispose() }

        $taken = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder -Attempts 3
        $taken.Dispose()

        Should -Invoke Start-Sleep -Times 1 -Exactly
    }
}
