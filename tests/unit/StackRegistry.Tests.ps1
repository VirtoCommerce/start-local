BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    function script:New-StackFolder {
        # An empty folder named $Name under the test drive; returns its path.
        param([string]$Name)

        $folder = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        $folder
    }

    function script:New-Registration {
        # A readable registration as Get-StackRegistrations returns it (State Live, or Stale): the S9 values of project
        # $Project, then the overrides.
        param([string]$Project, [string]$Folder, [hashtable]$Values = @{}, [ValidateSet('Live', 'Stale')][string]$State = 'Live')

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
            State            = $State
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
    Context 'Get-StackRegistryFolder' {
        It 'is the stacks folder of the services folder' {
            Get-StackRegistryFolder -ServicesFolder '/srv/services' | Should -Be (Join-Path '/srv/services' 'stacks')
        }
    }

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
                'docker-compose/shared-redis.yml', 'docker-compose/platform.yml', 'docker-compose/frontend.yml'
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

        It 'registers FRONTEND_PORT as 0, and reads no FRONTEND_PORT, for a stack with no storefront' {
            $values = Get-TestEnvValues @{ FRONTEND_PORT = '' }

            $registration = New-StackRegistration -EnvValues $values -ComposeFiles @('docker-compose/platform.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha'

            $registration.frontendPort | Should -Be 0
            $registration.frontendPort | Should -BeOfType ([int])
        }

        It 'registers FRONTEND_PORT for a stack with a storefront' {
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @('docker-compose/platform.yml', 'docker-compose/frontend.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha'

            $registration.frontendPort | Should -Be 444
        }

        It 'throws naming the key when <Key> is not a number' -ForEach @(
            @{ Key = 'PLATFORM_PORT'; Value = '' }
            @{ Key = 'FRONTEND_PORT'; Value = 'https' }
            @{ Key = 'REDIS_DATABASE'; Value = 'x' }
        ) {
            $values = Get-TestEnvValues @{ $Key = $Value }
            { New-StackRegistration -EnvValues $values -ComposeFiles @('docker-compose/frontend.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha' } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "*$Key*"
        }

        # The writer takes the reader's ranges (Read-StackRegistration): it never writes a file every other stack reads as Unreadable.
        It 'throws naming the key and the range when <Key> is <Value>, outside <Range>' -ForEach @(
            @{ Key = 'PLATFORM_PORT'; Value = '0'; Range = '1 to 65535' }
            @{ Key = 'PLATFORM_PORT'; Value = '70000'; Range = '1 to 65535' }
            @{ Key = 'FRONTEND_PORT'; Value = '0'; Range = '1 to 65535' }
            @{ Key = 'FRONTEND_PORT'; Value = '65536'; Range = '1 to 65535' }
            @{ Key = 'REDIS_DATABASE'; Value = '16'; Range = '0 to 15' }
        ) {
            $values = Get-TestEnvValues @{ $Key = $Value }
            { New-StackRegistration -EnvValues $values -ComposeFiles @('docker-compose/frontend.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha' } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "$Key in .env is '$Value'; expected a whole number from $Range."
        }

        It 'writes a registration for a skipped platform (SKIP_PLATFORM=true) that reads back as Live' {
            $servicesFolder = New-StackFolder "services-$([guid]::NewGuid().ToString('N'))"
            $values = Get-TestEnvValues @{ SKIP_PLATFORM = 'true' }
            $registration = New-StackRegistration -EnvValues $values -ComposeFiles @('docker-compose/shared-redis.yml') -SolutionFolder (New-StackFolder 'alpha') -ProjectName 'alpha'

            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration

            # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
            $registrations = Get-StackRegistrations -ServicesFolder $servicesFolder
            $registrations.Count | Should -Be 1
            $registrations[0].State | Should -BeExactly 'Live' -Because $registrations[0].Error
        }
    }

    Context 'Write-StackRegistration and Get-StackRegistrations' {
        It 'reads a missing stacks folder as empty' {
            $servicesFolder = New-StackFolder 'services-none'
            $result = Get-StackRegistrations -ServicesFolder $servicesFolder
            $result.Count | Should -Be 0
        }

        It 'round-trips a registration, adding State Live for an existing folder' {
            $servicesFolder = New-StackFolder 'services-rt'
            $stackFolder = New-StackFolder 'alpha-rt'
            $registration = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @('docker-compose/shared-redis.yml') -SolutionFolder $stackFolder -ProjectName 'alpha'

            Write-StackRegistration -ServicesFolder $servicesFolder -Registration $registration

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder
            $read.Count | Should -Be 1
            $read[0].State | Should -BeExactly 'Live'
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
            $read[0].State | Should -BeExactly 'Stale'
        }

        It 'gives State Live to a readable entry whose folder exists, and Stale to one whose folder is gone' {
            $servicesFolder = New-StackFolder "services-state-$([guid]::NewGuid().ToString('N'))"
            foreach ($name in 'alpha', 'beta') {
                $stackFolder = New-StackFolder "$name-state-$([guid]::NewGuid().ToString('N'))"
                Write-StackRegistration -ServicesFolder $servicesFolder -Registration (New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName $name)
                if ($name -ceq 'beta') { Remove-Item -LiteralPath $stackFolder -Recurse -Force }
            }

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder

            ($read | Where-Object { $_.project -ceq 'alpha' }).State | Should -BeExactly 'Live'
            ($read | Where-Object { $_.project -ceq 'beta' }).State | Should -BeExactly 'Stale'
            ($read | Where-Object { $_.project -ceq 'beta' }).PSObject.Properties['Error'] | Should -BeNullOrEmpty
        }

        # An unreadable file is not proven gone (S10 ignores only a gone folder): State Unreadable, apart from Stale. State
        # is the one encoding: no other property says whether an entry counts.
        It 'reports an unreadable file as Unreadable with an Error naming the file and the reason, and still reads the others: <Label>' -ForEach @(
            @{ Label = 'not JSON'; Content = '{ not json'; Reason = '*' }
            @{ Label = 'an empty key'; Content = '{"":1}'; Reason = '*' }
            @{ Label = 'keys that differ only in case'; Content = '{"schema":1,"Schema":1}'; Reason = '*' }
            @{ Label = 'not an object'; Content = '[]'; Reason = '*not a JSON object*' }
            @{ Label = 'another schema'; Content = '{"schema": 2, "project": "broken", "folder": "/x"}'; Reason = "*schema '2'*" }
            @{ Label = 'the schema as text'; Content = 'schema:"1"'; Reason = '*schema*' }
            @{ Label = 'a missing property'; Content = '{"schema": 1, "project": "broken"}'; Reason = '*missing*' }
            @{ Label = 'redisDatabase as text'; Content = 'redisDatabase:"abc"'; Reason = "*redisDatabase is 'abc'*0 to 15*" }
            @{ Label = 'redisDatabase null'; Content = 'redisDatabase:null'; Reason = '*redisDatabase*0 to 15*' }
            @{ Label = 'redisDatabase out of range'; Content = 'redisDatabase:99'; Reason = "*redisDatabase is '99'*" }
            @{ Label = 'redisDatabase a fraction'; Content = 'redisDatabase:3.5'; Reason = "*redisDatabase is '3.5'*" }
            @{ Label = 'platformPort as text'; Content = 'platformPort:"8090"'; Reason = '*platformPort*1 to 65535*' }
            @{ Label = 'frontendPort negative'; Content = 'frontendPort:-1'; Reason = '*frontendPort*' }
            @{ Label = 'usesRedis as text'; Content = 'usesRedis:"true"'; Reason = '*usesRedis*true or false*' }
            @{ Label = 'usesElasticsearch a number'; Content = 'usesElasticsearch:1'; Reason = '*usesElasticsearch*' }
            @{ Label = 'dbName empty'; Content = 'dbName:""'; Reason = '*dbName*' }
            @{ Label = 'searchScope a number'; Content = 'searchScope:5'; Reason = '*searchScope*' }
            @{ Label = 'a relative folder'; Content = 'folder:"relative/x"'; Reason = '*folder*' }
            @{ Label = 'a project that is not the file name'; Content = 'project:"other"'; Reason = "*project is 'other'*" }
        ) {
            $servicesFolder = New-StackFolder "services-bad-$([guid]::NewGuid().ToString('N'))"
            $stackFolder = New-StackFolder "alpha-bad-$([guid]::NewGuid().ToString('N'))"
            Write-StackRegistration -ServicesFolder $servicesFolder -Registration (New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName 'alpha')
            $brokenPath = Get-StackRegistryPath -ServicesFolder $servicesFolder -ProjectName 'broken'
            # 'name:value' overrides one property of an otherwise valid registration of "broken".
            if ($Content -cmatch '^(?<name>[A-Za-z]+):(?<value>.*)$') {
                $valid = [ordered]@{}
                $template = New-StackRegistration -EnvValues (Get-TestEnvValues) -ComposeFiles @() -SolutionFolder $stackFolder -ProjectName 'broken'
                foreach ($property in $template.PSObject.Properties) { $valid[$property.Name] = $property.Value }
                $json = ConvertTo-Json -InputObject $valid
                $Content = [regex]::Replace($json, "(?m)^(\s*`"$($Matches['name'])`":\s*).*?(,?)$", { param($match) $match.Groups[1].Value + $Matches['value'] + $match.Groups[2].Value })
            }
            [System.IO.File]::WriteAllText($brokenPath, $Content)

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder

            $read.Count | Should -Be 2
            $broken = $read | Where-Object { $_.project -ceq 'broken' }
            $broken.State | Should -BeExactly 'Unreadable'
            $broken.PSObject.Properties['Stale'] | Should -BeNullOrEmpty
            $broken.Error | Should -BeLike "$brokenPath*"
            $broken.Error | Should -BeLike $Reason
            ($read | Where-Object { $_.project -ceq 'alpha' }).State | Should -BeExactly 'Live'
        }

        It 'reads back a registration it wrote, the whole numbers and booleans included, as Live' {
            $servicesFolder = New-StackFolder "services-types-$([guid]::NewGuid().ToString('N'))"
            $stackFolder = New-StackFolder "alpha-types-$([guid]::NewGuid().ToString('N'))"
            Write-StackRegistration -ServicesFolder $servicesFolder -Registration (New-StackRegistration -EnvValues (Get-TestEnvValues @{ REDIS_DATABASE = '15' }) -ComposeFiles @('docker-compose/frontend.yml') -SolutionFolder $stackFolder -ProjectName 'alpha')

            $read = Get-StackRegistrations -ServicesFolder $servicesFolder

            $read[0].State | Should -BeExactly 'Live'
            $read[0].redisDatabase | Should -Be 15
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

    Context 'Get-LiveRegistrations and Get-UnreadableRegistrations' {
        BeforeAll {
            $script:Mixed = [pscustomobject[]]@(
                New-TestRegistration 'alpha' '/a'
                New-TestRegistration 'gone' '/g' -State Stale
                New-TestRegistration 'broken' -State Unreadable
                New-TestRegistration 'beta' '/b'
                New-TestRegistration 'alpha-broken' -State Unreadable
            )
        }

        It 'Get-LiveRegistrations keeps the Live entries in the order given' {
            # Assigned first: the registry returns its array wrapped (unary comma), and the assignment unwraps it.
            $live = Get-LiveRegistrations -Registrations $script:Mixed

            @($live | ForEach-Object { $_.project }) | Should -Be @('alpha', 'beta')
        }

        It 'Get-LiveRegistrations leaves out the project of -ExceptProject, by exact name' {
            $live = Get-LiveRegistrations -Registrations $script:Mixed -ExceptProject 'alpha'
            $liveOtherCase = Get-LiveRegistrations -Registrations $script:Mixed -ExceptProject 'ALPHA'

            @($live | ForEach-Object { $_.project }) | Should -Be @('beta')
            @($liveOtherCase | ForEach-Object { $_.project }) | Should -Be @('alpha', 'beta')
        }

        It 'Get-UnreadableRegistrations keeps the Unreadable entries, without the project of -ExceptProject' {
            $unreadable = Get-UnreadableRegistrations -Registrations $script:Mixed
            $others = Get-UnreadableRegistrations -Registrations $script:Mixed -ExceptProject 'broken'

            @($unreadable | ForEach-Object { $_.project }) | Should -Be @('broken', 'alpha-broken')
            @($others | ForEach-Object { $_.project }) | Should -Be @('alpha-broken')
        }

        It 'both return an empty array for no registration' {
            (Get-LiveRegistrations -Registrations @()).Count | Should -Be 0
            (Get-UnreadableRegistrations -Registrations @()).Count | Should -Be 0
        }
    }

    Context 'Test-IsolationValueEqual' {
        It 'compares <Key> <Mode>' -ForEach @(
            @{ Key = 'DB_NAME'; Mode = 'without regard to case'; Left = 'VirtoCommerce_A'; Right = 'virtocommerce_a'; Expected = $true }
            @{ Key = 'PLATFORM_HOSTNAME'; Mode = 'without regard to case'; Left = 'A.dev.internal'; Right = 'a.dev.internal'; Expected = $true }
            @{ Key = 'REDIS_CHANNEL'; Mode = 'with regard to case'; Left = 'Channel-A'; Right = 'channel-a'; Expected = $false }
            @{ Key = 'VOLUME_PREFIX'; Mode = 'exactly'; Left = 'alpha'; Right = 'alpha'; Expected = $true }
        ) {
            Test-IsolationValueEqual $Key $Left $Right | Should -Be $Expected
        }

        It 'throws for a key that is not an isolation key, matched with regard to case: <Key>' -ForEach @(
            @{ Key = 'db_name' }
            @{ Key = 'COMPOSE_FILE' }
        ) {
            { Test-IsolationValueEqual $Key 'a' 'a' } | Should -Throw -ExceptionType ([System.ArgumentException])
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
            $registrations = @(New-Registration 'beta' '/b' @{ redisDatabase = 0 } -State 'Stale')
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 0
        }

        It 'ignores the stack''s own index' {
            $registrations = @(
                New-Registration 'alpha' '/a' @{ redisDatabase = 0 }
                New-Registration 'beta' '/b' @{ redisDatabase = 1 }
            )
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 0
        }

        # A stack that uses no Redis holds no index (Get-IsolationConflicts compares REDIS_DATABASE the same way).
        It 'leaves free the index of a registration that uses no Redis' {
            $registrations = @(
                New-Registration 'beta' '/b' @{ redisDatabase = 0; usesRedis = $false }
                New-Registration 'gamma' '/g' @{ redisDatabase = 1 }
            )
            Get-FreeRedisDatabase -Registrations $registrations -ProjectName 'alpha' | Should -Be 0
        }

        It 'reads no index from an unreadable registration, which holds none' {
            $registrations = @(New-TestRegistration 'broken' -State Unreadable)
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

        It 'compares REDIS_DATABASE only when both stacks use Redis: own <Own>, other <Other>' -ForEach @(
            @{ Own = $true; Other = $false }
            @{ Own = $false; Other = $true }
            @{ Own = $false; Other = $false }
        ) {
            $ownRegistration = New-Registration 'alpha' '/a' @{ redisDatabase = 5; usesRedis = $Own }
            $other = New-Registration 'beta' '/b' (Join-Values $script:Distinct @{ redisDatabase = 5; usesRedis = $Other })

            (Get-IsolationConflicts -Registration $ownRegistration -Others @($other) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'skips an unreadable registration, which holds no values (Read-StackRegistration)' {
            $unreadable = New-TestRegistration 'broken' -State Unreadable
            $other = New-Registration 'beta' '/b' (Join-Values $script:Distinct @{ dbName = 'VirtoCommerce_alpha' })

            $conflicts = Get-IsolationConflicts -Registration $script:Own -Others @($unreadable, $other) -ServicesVolumePrefix 'services'

            @($conflicts) | Should -Be @("DB_NAME 'VirtoCommerce_alpha' is already used by the stack 'beta' (/b). Set another DB_NAME in .env.")
        }

        # A stack with no storefront publishes no FRONTEND_PORT: it is registered as 0 and clashes with nothing.
        It 'compares FRONTEND_PORT only when both stacks have a storefront: own <Own>, other <Other>' -ForEach @(
            @{ Own = 443; Other = 0 }
            @{ Own = 0; Other = 443 }
            @{ Own = 0; Other = 0 }
        ) {
            $ownRegistration = New-Registration 'alpha' '/a' @{ frontendPort = $Own }
            $other = New-Registration 'beta' '/b' (Join-Values $script:Distinct @{ frontendPort = $Other })

            (Get-IsolationConflicts -Registration $ownRegistration -Others @($other) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'gives no conflict with a stale entry (Review Focus 4)' {
            $stale = New-Registration 'beta' '/gone' @{} -State 'Stale'
            (Get-IsolationConflicts -Registration $script:Own -Others @($stale) -ServicesVolumePrefix 'services').Count | Should -Be 0
        }

        It 'reports the services stack''s own volume prefix' {
            $conflicts = Get-IsolationConflicts -Registration (New-Registration 'alpha' '/a' @{ volumePrefix = 'services' }) -Others @() -ServicesVolumePrefix 'services'
            $conflicts.Count | Should -Be 1
            $conflicts[0] | Should -BeExactly "VOLUME_PREFIX 'services' is the services stack's own prefix. Set another VOLUME_PREFIX in .env."
        }
    }

    # S9, S12: what a platform stack's full remove would drop is checked against the registry first.
    Context 'Get-RemovalOwnershipErrors' {
        It 'finds nothing when only the stack''s own registration holds the values' {
            $registrations = @((New-Registration 'alpha' '/a'), (New-Registration 'beta' '/b'))

            $errors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'alpha' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'

            $errors.Count | Should -Be 0
        }

        It 'names the registered stack that holds the <Key>, whatever the case' -ForEach @(
            @{ Key = 'DB_NAME'; DbName = 'virtocommerce_BETA'; IndexScope = 'alpha'; Value = 'virtocommerce_BETA' }
            @{ Key = 'SEARCH_SCOPE'; DbName = 'VirtoCommerce_alpha'; IndexScope = 'BETA'; Value = 'BETA' }
        ) {
            $registrations = @(New-Registration 'beta' '/work/beta')

            $errors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'alpha' -DbName $DbName -IndexScope $IndexScope

            @($errors) | Should -Be @("$Key '$Value' in .env belongs to the registered stack beta (/work/beta).")
        }

        It 'names the registered stack that holds the VOLUME_PREFIX, compared with regard to case' {
            $registrations = @(New-Registration 'beta' '/work/beta')

            $errors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'beta' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'
            $otherCase = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'BETA' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'

            @($errors) | Should -Be @("VOLUME_PREFIX 'beta' in .env belongs to the registered stack beta (/work/beta).")
            $otherCase.Count | Should -Be 0
        }

        # An earlier registration of this very folder under another project name holds this stack's own data.
        It 'counts a Live registration of this stack''s own folder, under another project, as its own' {
            $folder = New-StackFolder 'alpha-own'
            $registrations = @(New-Registration 'old' $folder @{ dbName = 'VirtoCommerce_alpha'; searchScope = 'alpha'; volumePrefix = 'alpha' })

            $errors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder "$folder$([System.IO.Path]::DirectorySeparatorChar)" -VolumePrefix 'alpha' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'

            $errors.Count | Should -Be 0
        }

        It 'compares no scope when the stack drops no index' {
            $errors = Get-RemovalOwnershipErrors -Registrations @(New-Registration 'beta' '/b' @{ searchScope = '' }) -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'alpha' -DbName 'VirtoCommerce_alpha' -IndexScope ''

            $errors.Count | Should -Be 0
        }

        It 'ignores a stale registration' {
            $errors = Get-RemovalOwnershipErrors -Registrations @(New-Registration 'beta' '/gone' @{ dbName = 'VirtoCommerce_alpha' } -State 'Stale') -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'alpha' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'

            $errors.Count | Should -Be 0
        }

        # The caller refuses an unreadable registration first (Get-UnreadableRegistrationsError): it holds no values.
        It 'skips a registration that cannot be read, and still names a Live one that holds the values' {
            $registrations = @(
                New-TestRegistration 'broken' -State Unreadable
                New-Registration 'beta' '/work/beta' @{ dbName = 'VirtoCommerce_alpha' }
            )

            $errors = Get-RemovalOwnershipErrors -Registrations $registrations -ProjectName 'alpha' -SolutionFolder '/work/alpha' -VolumePrefix 'alpha' -DbName 'VirtoCommerce_alpha' -IndexScope 'alpha'

            @($errors) | Should -Be @("DB_NAME 'VirtoCommerce_alpha' in .env belongs to the registered stack beta (/work/beta).")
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

    # Only a lock held by another start is worth a retry; any other failure names its cause at once.
    It 'throws at once, naming the lock file and the cause, when the lock cannot be opened for another reason' {
        $null = New-Item -ItemType Directory -Path (Join-Path $script:ServicesFolder 'stacks/.lock') -Force

        $thrown = $null
        try { $null = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder -Attempts 3 } catch { $thrown = $_.Exception }

        $thrown | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Message | Should -BeLike "*$(Join-Path $script:ServicesFolder 'stacks/.lock')*cannot be opened*"
        $thrown.Message | Should -Not -BeLike '*another start*'
        $thrown.InnerException | Should -Not -BeNullOrEmpty
        Should -Invoke Start-Sleep -Times 0
    }

    # The registry lock (DESIGN Amendments, S10): only an IOException of a held lock is retried; a subclass or another HResult names its cause at once.
    It 'throws at once, without retrying, on an IOException that is not a held lock: <Case>' -Skip:$IsWindows -ForEach @(
        @{ Case = 'a link to itself (ELOOP)'; Target = 'self'; ExceptionType = [System.IO.IOException] }
        @{ Case = 'a link into a missing folder (a subclass)'; Target = 'missing/folder/file'; ExceptionType = [System.IO.FileNotFoundException] }
    ) {
        $lock = Join-Path $script:ServicesFolder 'stacks/.lock'
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $lock) -Force
        $linkTarget = if ($Target -ceq 'self') { $lock } else { Join-Path $script:ServicesFolder $Target }
        $null = New-Item -ItemType SymbolicLink -Path $lock -Target $linkTarget

        $thrown = $null
        try { $null = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder -Attempts 3 } catch { $thrown = $_.Exception }

        $thrown | Should -BeOfType ([System.InvalidOperationException])
        $thrown.Message | Should -BeLike '*cannot be opened*'
        $thrown.Message | Should -Not -BeLike '*another start*'
        $thrown.InnerException | Should -BeOfType $ExceptionType
        Should -Invoke Start-Sleep -Times 0
    }

    # A holder runs the preflight and the certificate export (P15): the default budget covers them, and says it waits.
    It 'retries for about 30 seconds by default, saying once that it waits for another start' {
        Mock Write-OutputStep { }
        $held = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        try {
            { Open-StackRegistryLock -ServicesFolder $script:ServicesFolder } | Should -Throw -ExpectedMessage "another start is registering a stack in $($script:ServicesFolder); try again"
        }
        finally {
            $held.Dispose()
        }

        Should -Invoke Start-Sleep -Times 119 -Exactly -ParameterFilter { $Milliseconds -eq 250 }
        Should -Invoke Write-OutputStep -Times 1 -Exactly
        Should -Invoke Write-OutputStep -Times 1 -Exactly -ParameterFilter { $Text -ceq "Waiting for another start to finish registering a stack in $($script:ServicesFolder)..." }
    }

    It 'says nothing when the lock is free' {
        Mock Write-OutputStep { }

        (Open-StackRegistryLock -ServicesFolder $script:ServicesFolder).Dispose()

        Should -Invoke Write-OutputStep -Times 0
    }

    It 'keeps the cause of the last attempt when another start still holds the lock' {
        $held = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder
        try {
            $thrown = $null
            try { $null = Open-StackRegistryLock -ServicesFolder $script:ServicesFolder -Attempts 2 } catch { $thrown = $_.Exception }

            $thrown.InnerException | Should -BeOfType ([System.IO.IOException])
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
