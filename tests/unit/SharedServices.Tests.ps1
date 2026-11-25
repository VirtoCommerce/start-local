BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    $script:ServicesFileList = @(
        'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
        'docker-compose/elasticsearch.yml', 'docker-compose/services-elasticsearch.yml', 'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
    )
    $script:ServicesFileListWithoutElasticsearch = @(
        'docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-database.yml',
        'docker-compose/redis.yml', 'docker-compose/services-redis.yml'
    )
    # A platform stack's list as start passes it: the services anchor first (P1), the markers, the HTTPS mode and the platform.
    $script:PlatformFileList = [string[]]@(
        '../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/shared-elasticsearch.yml',
        'docker-compose/shared-redis.yml', 'docker-compose/https.yml', 'docker-compose/platform.yml'
    )
    $script:PlatformFileListHttp = [string[]]@(
        '../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/platform.yml'
    )

    function script:New-Folder {
        # An empty folder named $Name under the test drive; returns its path.
        param([string]$Name)

        $folder = Join-Path $TestDrive $Name
        $null = New-Item -ItemType Directory -Path $folder -Force
        $folder
    }

    function script:Write-TestEnv {
        # <Folder>/.env holding exactly the given values, in the order given.
        param([string]$Folder, [System.Collections.IDictionary]$Values)

        $lines = foreach ($key in $Values.Keys) { "$key=$($Values[$key])" }
        Set-Content -LiteralPath (Join-Path $Folder '.env') -Value $lines
    }

    function script:New-ServicesFolder {
        # A started services stack named "services" under a fresh parent (so a platform folder can sit beside it).
        param([hashtable]$Values = @{}, [string[]]$Files = $script:ServicesFileList)

        $parent = New-Folder "stacks-$([guid]::NewGuid().ToString('N'))"
        $folder = New-Folder (Join-Path (Split-Path -Leaf $parent) 'services')
        $table = [ordered]@{
            STACK_ROLE            = 'services'
            COMPOSE_PROJECT_NAME  = 'services'
            COMPOSE_FILE          = $Files -join ';'
            SERVICES_NETWORK_NAME = 'services-shared'
            SERVICES_CERTS_VOLUME = 'services_certs'
        }
        foreach ($key in $Values.Keys) { $table[$key] = $Values[$key] }
        Write-TestEnv $folder $table
        $folder
    }

    function script:New-PlatformValues {
        # The .env table of a platform stack "platform" beside $ServicesFolder, overrides on top.
        param([string]$ServicesFolder, [hashtable]$Override = @{})

        $values = [ordered]@{
            STACK_ROLE           = 'platform'
            SERVICES_FOLDER      = $ServicesFolder
            COMPOSE_PROJECT_NAME = 'platform'
            PLATFORM_HOSTNAME    = 'platform.dev.internal'
            DB_NAME              = 'VirtoCommerce_platform'
            SEARCH_SCOPE         = 'platform'
            REDIS_CHANNEL        = 'VirtoCommerceChannel-platform'
            REDIS_DATABASE       = '0'
            PLATFORM_PORT        = '8090'
            FRONTEND_PORT        = '443'
            VOLUME_PREFIX        = 'platform'
        }
        foreach ($key in $Override.Keys) { $values[$key] = $Override[$key] }
        $values
    }

    function script:Add-OtherStack {
        # Registers a stack $Name (its folder exists unless -Stale) in the services folder, the S9 values of that project.
        param([string]$ServicesFolder, [string]$Name, [hashtable]$Override = @{}, [switch]$Stale, [string[]]$Files = $script:PlatformFileList)

        $folder = Join-Path $TestDrive "other-$Name"
        if (-not $Stale) {
            $null = New-Item -ItemType Directory -Path $folder -Force
        }
        $table = New-PlatformValues $ServicesFolder @{
            COMPOSE_PROJECT_NAME = $Name
            PLATFORM_HOSTNAME    = "$Name.dev.internal"
            DB_NAME              = "VirtoCommerce_$Name"
            SEARCH_SCOPE         = $Name
            REDIS_CHANNEL        = "VirtoCommerceChannel-$Name"
            REDIS_DATABASE       = '1'
            PLATFORM_PORT        = '9000'
            FRONTEND_PORT        = '9443'
            VOLUME_PREFIX        = $Name
        }
        foreach ($key in $Override.Keys) { $table[$key] = $Override[$key] }
        Write-StackRegistration $ServicesFolder (New-StackRegistration $table $Files $folder $Name)
    }

    function script:New-CertificateFile {
        # A self-signed certificate with the given DNS names (and an IP address first, to be skipped) as <Folder>/localhost.pem.
        param([string]$Folder, [string[]]$DnsNames)

        $null = New-Item -ItemType Directory -Path $Folder -Force
        $key = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=localhost', $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        if ($DnsNames.Count -gt 0) {
            $names = [System.Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
            $names.AddIpAddress([System.Net.IPAddress]::Loopback)
            foreach ($name in $DnsNames) { $names.AddDnsName($name) }
            $request.CertificateExtensions.Add($names.Build())
        }
        $certificate = $request.CreateSelfSigned([datetimeoffset]::UtcNow.AddDays(-1), [datetimeoffset]::UtcNow.AddDays(30))
        $path = Join-Path $Folder 'localhost.pem'
        Set-Content -LiteralPath $path -Value $certificate.ExportCertificatePem()
        $path
    }
}

Describe 'Get-ComposeProjectArguments' -Tag 'Unit' {
    It 'names the services folder and both .env files for a platform stack (P3)' {
        $servicesFolder = New-ServicesFolder
        $platformFolder = New-Folder 'tenant'

        $arguments = Get-ComposeProjectArguments -EnvValues (New-PlatformValues $servicesFolder) -SolutionFolder $platformFolder -ProjectName 'tenant'

        $arguments | Should -Be @('-p', 'tenant', '--project-directory', $servicesFolder, '--env-file', (Join-Path $servicesFolder '.env'), '--env-file', (Join-Path $platformFolder '.env'))
    }

    It 'resolves a relative SERVICES_FOLDER against the platform stack''s folder, not the current location' {
        $servicesFolder = New-ServicesFolder
        $platformFolder = New-Folder 'tenant-relative'
        $relative = [System.IO.Path]::GetRelativePath($platformFolder, $servicesFolder)

        Push-Location -LiteralPath $TestDrive
        try {
            $arguments = Get-ComposeProjectArguments -EnvValues (New-PlatformValues $relative) -SolutionFolder $platformFolder -ProjectName 'tenant'
        }
        finally {
            Pop-Location
        }

        $arguments[3] | Should -Be $servicesFolder
    }

    It 'is the project directory of the current folder for role "<Role>"' -ForEach @(
        @{ Role = '' }
        @{ Role = 'services' }
    ) {
        $arguments = Get-ComposeProjectArguments -EnvValues @{ STACK_ROLE = $Role } -SolutionFolder $TestDrive -ProjectName 'solo'

        $arguments | Should -Be @('--project-directory', '.')
    }

    It 'throws naming SERVICES_FOLDER when a platform stack has none' {
        { Get-ComposeProjectArguments -EnvValues @{ STACK_ROLE = 'platform'; SERVICES_FOLDER = ' ' } -SolutionFolder $TestDrive -ProjectName 'tenant' } |
            Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*SERVICES_FOLDER*'
    }
}

Describe 'Get-ServicesHealthProblems' -Tag 'Unit' {
    BeforeEach {
        $script:healthyLines = @(
            '{"Service":"vc-db","State":"running","Health":"healthy"}'
            '{"Service":"es","State":"running","Health":"healthy"}'
            '{"Service":"redis","State":"running","Health":"healthy"}'
            '{"Service":"kibana","State":"running","Health":""}'
        )
    }

    It 'is empty when every needed server runs and is healthy, and asks Compose in the services folder' {
        $servicesFolder = New-ServicesFolder
        $script:dockerArguments = $null
        $script:dockerLocation = $null
        function docker { $script:dockerArguments = $args; $script:dockerLocation = (Get-Location).ProviderPath; $script:healthyLines; $global:LASTEXITCODE = 0 }

        $problems = Get-ServicesHealthProblems -ServicesFolder $servicesFolder -Needs 'vc-db', 'es', 'redis'

        $problems | Should -BeNullOrEmpty
        ($script:dockerArguments -join ' ') | Should -BeExactly 'compose ps --format json'
        $script:dockerLocation | Should -Be $servicesFolder
    }

    It 'reads a JSON array as well (older Compose)' {
        function docker { '[{"Service":"vc-db","State":"running","Health":"healthy"}]'; $global:LASTEXITCODE = 0 }

        Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'vc-db' | Should -BeNullOrEmpty
    }

    It 'accepts a server without a health check that runs' {
        function docker { '{"Service":"vc-db","State":"running","Health":""}'; $global:LASTEXITCODE = 0 }

        Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'vc-db' | Should -BeNullOrEmpty
    }

    It 'names a server that is <Case> and how to start the services stack' -ForEach @(
        @{ Case = 'unhealthy'; Line = '{"Service":"vc-db","State":"running","Health":"unhealthy"}'; Expected = '*vc-db*unhealthy*' }
        @{ Case = 'still starting'; Line = '{"Service":"vc-db","State":"running","Health":"starting"}'; Expected = '*vc-db*starting*' }
        @{ Case = 'restarting'; Line = '{"Service":"vc-db","State":"restarting","Health":""}'; Expected = '*vc-db*restarting*' }
    ) {
        $servicesFolder = New-ServicesFolder
        $script:Line = $Line
        function docker { $script:Line; $global:LASTEXITCODE = 0 }

        $problems = Get-ServicesHealthProblems -ServicesFolder $servicesFolder -Needs 'vc-db'

        @($problems).Count | Should -Be 1
        $problems[0] | Should -BeLike $Expected
        $problems[0] | Should -BeLike "*$servicesFolder*"
    }

    It 'names a needed server that is not listed (not running)' {
        function docker { '{"Service":"vc-db","State":"running","Health":"healthy"}'; $global:LASTEXITCODE = 0 }

        $problems = Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'vc-db', 'redis'

        @($problems).Count | Should -Be 1
        $problems[0] | Should -BeLike '*redis*not running*'
    }

    It 'ignores a server nobody needs' {
        function docker { '{"Service":"vc-db","State":"running","Health":"healthy"}'; $global:LASTEXITCODE = 0 }

        Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'vc-db' | Should -BeNullOrEmpty
    }

    It 'throws with Compose''s message when Compose cannot list the containers' {
        function docker { Write-Error -Message 'no configuration file provided: not found' -ErrorAction Continue; $global:LASTEXITCODE = 1 }

        { Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'vc-db' } |
            Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*no configuration file provided*'
    }

    It 'rejects a server that is not vc-db, es or redis' {
        { Get-ServicesHealthProblems -ServicesFolder (New-ServicesFolder) -Needs 'kibana' } | Should -Throw
    }
}

Describe 'Get-StandaloneServerLeftovers' -Tag 'Unit' {
    BeforeAll {
        function script:New-ContainerLine {
            param([string]$Name, [string]$Project, [string]$Service)

            "{`"Names`":`"$Name`",`"Labels`":`"com.docker.compose.project=$Project,com.docker.compose.service=$Service,other=x`"}"
        }
    }

    It 'lists the server containers of the project and the server volumes of the prefix' {
        $script:containerLines = @(
            (New-ContainerLine 'solo-vc-db-1' 'solo' 'vc-db')
            (New-ContainerLine 'solo-es-1' 'solo' 'es')
            (New-ContainerLine 'solo-es-setup-1' 'solo' 'es-setup')
            (New-ContainerLine 'solo-kibana-1' 'solo' 'kibana')
            (New-ContainerLine 'solo-redis-1' 'solo' 'redis')
            (New-ContainerLine 'solo-vc-platform-web-1' 'solo' 'vc-platform-web')
            (New-ContainerLine 'solo-vc-frontend-1' 'solo' 'vc-frontend')
        )
        $script:volumeNames = @('pre_postgres_data', 'pre_mysql_data', 'pre_mssql_data', 'pre_esdata01', 'pre_redisdata', 'pre_certs', 'pre_assets-data', 'pre_postgres_data_backup', 'xpre_postgres_data')
        $script:dockerCalls = [System.Collections.Generic.List[string]]::new()
        function docker {
            $script:dockerCalls.Add("$args")
            if ($args[0] -eq 'volume') { $script:volumeNames } else { $script:containerLines }
            $global:LASTEXITCODE = 0
        }

        $leftovers = Get-StandaloneServerLeftovers -VolumePrefix 'pre' -ProjectName 'solo'

        $leftovers | Should -Be @(
            'solo-vc-db-1', 'solo-es-1', 'solo-es-setup-1', 'solo-kibana-1', 'solo-redis-1'
            'pre_postgres_data', 'pre_mysql_data', 'pre_mssql_data', 'pre_esdata01', 'pre_redisdata'
        )
        # The containers are found by the Compose project label, in every state.
        ($script:dockerCalls -join "`n") | Should -BeLike '*label=com.docker.compose.project=solo*'
        ($script:dockerCalls -join "`n") | Should -BeLike '*--all*'
    }

    It 'is empty when the project has no server container and the prefix no server volume' {
        function docker { if ($args[0] -eq 'volume') { 'pre_certs' } ; $global:LASTEXITCODE = 0 }

        Get-StandaloneServerLeftovers -VolumePrefix 'pre' -ProjectName 'solo' | Should -BeNullOrEmpty
    }

    It 'throws with Docker''s message when Docker fails' {
        function docker { Write-Error -Message 'Cannot connect to the Docker daemon' -ErrorAction Continue; $global:LASTEXITCODE = 1 }

        { Get-StandaloneServerLeftovers -VolumePrefix 'pre' -ProjectName 'solo' } |
            Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*Cannot connect to the Docker daemon*'
    }
}

Describe 'Test-DevCertificateCoversHostname' -Tag 'Unit' {
    BeforeAll {
        $script:CertificatePath = New-CertificateFile (New-Folder 'cert-covering') @('localhost', '*.dev.internal')
    }

    It 'is <Expected> for <Hostname>' -ForEach @(
        @{ Hostname = 'mgmt.dev.internal'; Expected = $true }
        @{ Hostname = 'MGMT.Dev.Internal'; Expected = $true }
        @{ Hostname = 'localhost'; Expected = $true }
        @{ Hostname = 'a.b.dev.internal'; Expected = $false }
        @{ Hostname = 'dev.internal'; Expected = $false }
        @{ Hostname = 'mgmt.dev.example'; Expected = $false }
        @{ Hostname = 'other'; Expected = $false }
    ) {
        Test-DevCertificateCoversHostname -CertificatePath $script:CertificatePath -Hostname $Hostname | Should -Be $Expected
    }

    It 'matches an exact name without a wildcard' {
        $path = New-CertificateFile (New-Folder 'cert-exact') @('mgmt.dev.internal')

        Test-DevCertificateCoversHostname -CertificatePath $path -Hostname 'mgmt.dev.internal' | Should -BeTrue
        Test-DevCertificateCoversHostname -CertificatePath $path -Hostname 'tenant.dev.internal' | Should -BeFalse
    }

    It 'is false for a certificate without subject alternative names, however its subject reads' {
        $path = New-CertificateFile (New-Folder 'cert-no-san') @()

        Test-DevCertificateCoversHostname -CertificatePath $path -Hostname 'localhost' | Should -BeFalse
    }

    It 'is false for a missing file and for a file that is no certificate' {
        $garbage = Join-Path (New-Folder 'cert-garbage') 'localhost.pem'
        Set-Content -LiteralPath $garbage -Value 'not a certificate'

        Test-DevCertificateCoversHostname -CertificatePath (Join-Path $TestDrive 'nowhere.pem') -Hostname 'localhost' | Should -BeFalse
        Test-DevCertificateCoversHostname -CertificatePath $garbage -Hostname 'localhost' | Should -BeFalse
    }
}

Describe 'Test-HostnameLoopback' -Tag 'Unit' {
    It 'is <Expected> for <Hostname>' -ForEach @(
        @{ Hostname = 'localhost'; Expected = $true }
        @{ Hostname = '127.0.0.1'; Expected = $true }
        @{ Hostname = '127.0.0.5'; Expected = $true }
        @{ Hostname = '::1'; Expected = $true }
        @{ Hostname = '192.0.2.1'; Expected = $false }
    ) {
        Test-HostnameLoopback -Hostname $Hostname | Should -Be $Expected
    }

    It 'is false for a name that does not resolve' {
        Test-HostnameLoopback -Hostname 'no-such-host.invalid' | Should -BeFalse
    }
}

Describe 'Get-HostsLine' -Tag 'Unit' {
    It 'points the names at 127.0.0.1' {
        Get-HostsLine -Hostnames 'mgmt.dev.internal', 'tenant.dev.internal' | Should -BeExactly '127.0.0.1 mgmt.dev.internal tenant.dev.internal'
        Get-HostsLine -Hostnames 'mgmt.dev.internal' | Should -BeExactly '127.0.0.1 mgmt.dev.internal'
    }
}

Describe 'Test-StackRoleValues' -Tag 'Unit' {
    BeforeAll {
        $script:ServicesFolder = New-ServicesFolder
        $script:PlatformFolder = New-Folder 'role-platform'
    }

    It 'has nothing to say about a standalone stack, whatever the platform keys hold' {
        $values = @{ STACK_ROLE = ''; PLATFORM_HOSTNAME = 'Not A Name'; DB_PASSWORD = 'x' }

        Test-StackRoleValues -EnvValues $values -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }

    It 'has nothing to say about a services stack' {
        Test-StackRoleValues -EnvValues @{ STACK_ROLE = 'services'; DB_PASSWORD = 'x'; ES_PORT = '9200' } -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }

    It 'names STACK_ROLE and the values it takes when the role is invalid' {
        $errors = Test-StackRoleValues -EnvValues @{ STACK_ROLE = 'Platform' } -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike '*STACK_ROLE*services*platform*'
    }

    It 'accepts a complete platform stack' {
        Test-StackRoleValues -EnvValues (New-PlatformValues $script:ServicesFolder) -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }

    It 'resolves a relative SERVICES_FOLDER against the solution folder' {
        $relative = [System.IO.Path]::GetRelativePath($script:PlatformFolder, $script:ServicesFolder)

        Test-StackRoleValues -EnvValues (New-PlatformValues $relative) -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }

    It 'names SERVICES_FOLDER when it is empty' {
        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues '' ) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike '*SERVICES_FOLDER*'
    }

    It 'leaves a services folder that is not there to the stack check' {
        Test-StackRoleValues -EnvValues (New-PlatformValues (Join-Path $TestDrive 'nowhere')) -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }

    It 'rejects <Key> "<Value>" and names the key' -ForEach @(
        @{ Key = 'PLATFORM_HOSTNAME'; Value = '' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'Mgmt.dev.internal' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'a.b.dev.internal' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'mgmt.example.com' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = '-mgmt.dev.internal' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'mgmt-.dev.internal' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'mgmt_x.dev.internal' }
        @{ Key = 'DB_NAME'; Value = '' }
        @{ Key = 'DB_NAME'; Value = 'Virto-Commerce' }
        @{ Key = 'DB_NAME'; Value = 'Virto Commerce' }
        @{ Key = 'SEARCH_SCOPE'; Value = '' }
        @{ Key = 'SEARCH_SCOPE'; Value = 'Tenant' }
        @{ Key = 'SEARCH_SCOPE'; Value = '-tenant' }
        @{ Key = 'SEARCH_SCOPE'; Value = 'ten ant' }
        @{ Key = 'REDIS_DATABASE'; Value = '16' }
        @{ Key = 'REDIS_DATABASE'; Value = '-1' }
        @{ Key = 'REDIS_DATABASE'; Value = 'abc' }
        @{ Key = 'REDIS_DATABASE'; Value = '1.5' }
        @{ Key = 'REDIS_DATABASE'; Value = '+1' }
    ) {
        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $script:ServicesFolder @{ $Key = $Value }) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike "*$Key*"
    }

    It 'accepts <Key> "<Value>"' -ForEach @(
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'a.dev.internal' }
        @{ Key = 'PLATFORM_HOSTNAME'; Value = 'mgmt-2.dev.internal' }
        @{ Key = 'DB_NAME'; Value = 'VirtoCommerce_Tenant_2' }
        @{ Key = 'SEARCH_SCOPE'; Value = 'tenant_2-b' }
        @{ Key = 'REDIS_DATABASE'; Value = '' }
        @{ Key = 'REDIS_DATABASE'; Value = '0' }
        @{ Key = 'REDIS_DATABASE'; Value = '15' }
    ) {
        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $script:ServicesFolder @{ $Key = $Value }) -SolutionFolder $script:PlatformFolder

        $errors | Should -BeNullOrEmpty
    }

    It 'names <Key>, present in the platform .env, as overriding the services stack''s value (even empty)' -ForEach @(
        @{ Key = 'DB_PASSWORD'; Value = 'secret' }
        @{ Key = 'ELASTIC_PASSWORD'; Value = '' }
        @{ Key = 'ES_PORT'; Value = '9201' }
        @{ Key = 'STACK_VERSION'; Value = '9.0.0' }
        @{ Key = 'SERVICES_NETWORK_NAME'; Value = 'x' }
    ) {
        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $script:ServicesFolder @{ $Key = $Value }) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike "*$Key*would override the services stack's value*"
    }

    It 'names the services .env, not the platform one, when the services stack''s STACK_ROLE is invalid' {
        $brokenServices = New-ServicesFolder @{ STACK_ROLE = 'Services' }

        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $brokenServices) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike "*$(Join-Path $brokenServices '.env')*STACK_ROLE*"
    }

    It 'names the services .env when it lists two database providers' {
        $twoProviders = New-ServicesFolder -Files ($script:ServicesFileList + 'docker-compose/mysql.yml')

        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $twoProviders) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike "*$(Join-Path $twoProviders '.env')*more than one database provider*"
    }

    It 'names the services folder when its stack lists no database provider (Task 3: it does not answer)' {
        $noProvider = New-ServicesFolder -Files @('docker-compose.yml', 'docker-compose/services-network.yml')

        $errors = Test-StackRoleValues -EnvValues (New-PlatformValues $noProvider) -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike "*$noProvider*no database*"
    }
}

Describe 'Test-EnvValues in a stack with a role' -Tag 'Unit' {
    BeforeAll {
        $script:ServicesFolder = New-ServicesFolder
        $script:PlatformFolder = New-Folder 'envvalues-platform'
    }

    It 'reports the role errors first and alone' {
        $values = New-PlatformValues $script:ServicesFolder @{ PLATFORM_HOSTNAME = 'bad'; SKIP_PLATFORM = 'maybe' }

        $errors = Test-EnvValues -EnvValues $values -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike '*PLATFORM_HOSTNAME*'
    }

    It 'accepts a complete platform stack' {
        $errors = Test-EnvValues -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder

        $errors | Should -BeNullOrEmpty
    }

    It 'names a PEER_PLATFORMS_FROM_SOURCE entry that would break the generated hosts entry: <Entry>' -ForEach @(
        @{ Entry = 'peer one.dev.internal' }
        @{ Entry = 'peer.dev.internal:8090' }
        @{ Entry = 'a.dev.internal;b c.dev.internal' }
    ) {
        $values = New-PlatformValues $script:ServicesFolder @{ PEER_PLATFORMS_FROM_SOURCE = $Entry }

        $errors = Test-EnvValues -EnvValues $values -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder

        @($errors).Count | Should -Be 1
        $errors[0] | Should -BeLike '*PEER_PLATFORMS_FROM_SOURCE*'
        $errors[0] | Should -BeLike "*'$(($Entry -split ';')[-1])'*"
    }

    It 'accepts well-formed peers, in a standalone stack too' {
        $values = @{ STACK_ROLE = ''; PEER_PLATFORMS_FROM_SOURCE = ' a.dev.internal ; b.dev.internal ;' }

        Test-EnvValues -EnvValues $values -ComposeFiles ([string[]]@('docker-compose.yml', 'docker-compose/postgres.yml')) -SolutionFolder $script:PlatformFolder | Should -BeNullOrEmpty
    }
}

Describe 'Get-StackPreflightErrors' -Tag 'Unit' {
    BeforeEach {
        Mock Get-ServicesHealthProblems { [string[]]@() }
        Mock Get-StandaloneServerLeftovers { [string[]]@() }
        $script:ServicesFolder = New-ServicesFolder
        $script:PlatformFolder = New-Folder "platform-$([guid]::NewGuid().ToString('N'))"
    }

    Context 'a standalone stack' {
        It 'asks Docker nothing and reports nothing' {
            $errors = Get-StackPreflightErrors -EnvValues @{ STACK_ROLE = '' } -ComposeFiles ([string[]]@('docker-compose.yml', 'docker-compose/postgres.yml')) -SolutionFolder $script:PlatformFolder -ProjectName 'solo'

            $errors | Should -BeNullOrEmpty
            Should -Invoke Get-StandaloneServerLeftovers -Times 0
            Should -Invoke Get-ServicesHealthProblems -Times 0
        }

        It 'names an EXTRA_CA_CERTS file that is missing, a relative one against the solution folder' {
            $present = Join-Path $script:PlatformFolder 'ca.crt'
            Set-Content -LiteralPath $present -Value 'x'
            $values = @{ STACK_ROLE = ''; EXTRA_CA_CERTS = "ca.crt;missing/other.crt;$(Join-Path $TestDrive 'absent.crt')" }

            $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles ([string[]]@('docker-compose.yml')) -SolutionFolder $script:PlatformFolder -ProjectName 'solo'

            @($errors).Count | Should -Be 2
            $errors[0] | Should -BeLike "*EXTRA_CA_CERTS*$(Join-Path $script:PlatformFolder 'missing/other.crt')*"
            $errors[1] | Should -BeLike "*EXTRA_CA_CERTS*$(Join-Path $TestDrive 'absent.crt')*"
        }

        It 'does not take a folder for a CA file' {
            $values = @{ STACK_ROLE = ''; EXTRA_CA_CERTS = $script:PlatformFolder }

            $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles ([string[]]@('docker-compose.yml')) -SolutionFolder $script:PlatformFolder -ProjectName 'solo'

            $errors.Count | Should -Be 1
        }
    }

    Context 'a services stack (S18, P17)' {
        BeforeEach {
            $script:servicesEnv = @{ STACK_ROLE = 'services'; VOLUME_PREFIX = 'svc' }
            $script:servicesFiles = [string[]]$script:ServicesFileList
        }

        It 'names a standalone server volume while SERVICES_NETWORK_NAME is empty, and how to get rid of it' {
            Mock Get-StandaloneServerLeftovers { [string[]]@('svc_postgres_data') }
            $script:servicesEnv['SERVICES_NETWORK_NAME'] = ''

            $errors = Get-StackPreflightErrors -EnvValues $script:servicesEnv -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike '*holds svc_postgres_data from a standalone start*./remove.ps1*fresh folder*'
            Should -Invoke Get-StandaloneServerLeftovers -Times 1 -ParameterFilter { $VolumePrefix -ceq 'svc' -and $ProjectName -ceq 'services' }
        }

        It 'reads a missing key as empty, and a missing VOLUME_PREFIX as the project name' {
            Mock Get-StandaloneServerLeftovers { [string[]]@('services_esdata01') }

            $errors = Get-StackPreflightErrors -EnvValues @{ STACK_ROLE = 'services' } -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services'

            @($errors).Count | Should -Be 1
            Should -Invoke Get-StandaloneServerLeftovers -Times 1 -ParameterFilter { $VolumePrefix -ceq 'services' }
        }

        It 'treats the volumes as its own once SERVICES_NETWORK_NAME is set' {
            Mock Get-StandaloneServerLeftovers { [string[]]@('svc_postgres_data') }
            $script:servicesEnv['SERVICES_NETWORK_NAME'] = 'services-shared'

            $errors = Get-StackPreflightErrors -EnvValues $script:servicesEnv -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services'

            $errors | Should -BeNullOrEmpty
            Should -Invoke Get-StandaloneServerLeftovers -Times 0
        }

        It 'is empty on a first start with nothing left over' {
            $errors = Get-StackPreflightErrors -EnvValues $script:servicesEnv -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services'

            $errors | Should -BeNullOrEmpty
        }

        It 'reports Docker''s message when Docker cannot list the leftovers' {
            Mock Get-StandaloneServerLeftovers { throw [System.InvalidOperationException]::new("'docker volume ls' failed: socket closed") }

            $errors = Get-StackPreflightErrors -EnvValues $script:servicesEnv -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike '*socket closed*'
        }

        It 'asks Docker nothing with -WithoutDocker' {
            Get-StackPreflightErrors -EnvValues $script:servicesEnv -ComposeFiles $script:servicesFiles -SolutionFolder $script:PlatformFolder -ProjectName 'services' -WithoutDocker | Out-Null

            Should -Invoke Get-StandaloneServerLeftovers -Times 0
        }
    }

    Context 'a platform stack' {
        It 'is empty for a started services stack and a stack that holds nothing in conflict' {
            $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            $errors | Should -BeNullOrEmpty
        }

        It 'says to start the services stack when <Case>' -ForEach @(
            @{ Case = 'it has never been started'; Setup = { New-ServicesFolder @{ SERVICES_NETWORK_NAME = '' } } }
            @{ Case = 'the folder is no services stack'; Setup = { New-ServicesFolder @{ STACK_ROLE = '' } } }
            @{ Case = 'the folder is not there'; Setup = { Join-Path $TestDrive 'nowhere' } }
        ) {
            $servicesFolder = & $Setup

            $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $servicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike "*$servicesFolder*is not a services stack, or it has not been started yet. Start it first*"
            Should -Invoke Get-ServicesHealthProblems -Times 0
        }

        It 'refuses a platform stack that uses <Server> the services stack does not run, and names the switch' -ForEach @(
            @{ Server = 'Elasticsearch'; Switch = '-skipElasticsearch'; Services = 'docker-compose/redis.yml'; Files = @('docker-compose/shared-elasticsearch.yml') }
            @{ Server = 'Redis'; Switch = '-skipRedis'; Services = 'docker-compose/elasticsearch.yml'; Files = @('docker-compose/shared-redis.yml') }
        ) {
            $servicesFolder = New-ServicesFolder -Files @('docker-compose.yml', 'docker-compose/services-network.yml', 'docker-compose/postgres.yml', $Services)
            $files = [string[]]@($script:PlatformFileListHttp + $Files)

            $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $servicesFolder) -ComposeFiles $files -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike "*$Server*does not run*$Switch*add $Server to the services stack*"
            # The health check asks only for what the services stack runs and the stack uses.
            Should -Invoke Get-ServicesHealthProblems -Times 1 -ParameterFilter { ($Needs -join ',') -ceq 'vc-db' }
        }

        It 'asks for the health of the database, and of Elasticsearch and Redis when the stack uses them' {
            Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Out-Null

            Should -Invoke Get-ServicesHealthProblems -Times 1 -ParameterFilter { $ServicesFolder -ceq $script:ServicesFolder -and ($Needs -join ',') -ceq 'vc-db,es,redis' }
        }

        It 'asks for the database only when the stack uses no Elasticsearch and no Redis' {
            Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Out-Null

            Should -Invoke Get-ServicesHealthProblems -Times 1 -ParameterFilter { ($Needs -join ',') -ceq 'vc-db' }
        }

        It 'returns what the health check reports' {
            Mock Get-ServicesHealthProblems { [string[]]@('The services stack''s vc-db is unhealthy.') }

            $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            $errors | Should -Be @('The services stack''s vc-db is unhealthy.')
        }

        It 'reports Docker''s message when Docker cannot answer the health check' {
            Mock Get-ServicesHealthProblems { throw [System.InvalidOperationException]::new("'docker compose ps' failed: no such file") }

            $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike '*no such file*'
        }

        Context 'isolation (S9, P15)' {
            It 'names a <Key> another registered stack holds, and that stack' -ForEach @(
                @{ Key = 'DB_NAME'; Override = @{ DB_NAME = 'VirtoCommerce_platform' } }
                @{ Key = 'SEARCH_SCOPE'; Override = @{ SEARCH_SCOPE = 'platform' } }
                @{ Key = 'REDIS_CHANNEL'; Override = @{ REDIS_CHANNEL = 'VirtoCommerceChannel-platform' } }
                @{ Key = 'REDIS_DATABASE'; Override = @{ REDIS_DATABASE = '0' } }
                @{ Key = 'PLATFORM_HOSTNAME'; Override = @{ PLATFORM_HOSTNAME = 'platform.dev.internal' } }
                @{ Key = 'PLATFORM_PORT'; Override = @{ PLATFORM_PORT = '8090' } }
                @{ Key = 'FRONTEND_PORT'; Override = @{ FRONTEND_PORT = '443' } }
                @{ Key = 'VOLUME_PREFIX'; Override = @{ VOLUME_PREFIX = 'platform' } }
            ) {
                Add-OtherStack $script:ServicesFolder 'other' $Override

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike "*$Key*'other'*"
            }

            It 'names a VOLUME_PREFIX that is the services stack''s own' {
                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ VOLUME_PREFIX = 'services' }) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*VOLUME_PREFIX*services stack''s own prefix*'
            }

            It 'does not flag the stack''s own registration (a re-run) or a stale one' {
                Add-OtherStack $script:ServicesFolder 'platform' @{ PLATFORM_PORT = '8090' }
                Add-OtherStack $script:ServicesFolder 'gone' @{ DB_NAME = 'VirtoCommerce_platform'; PLATFORM_PORT = '8090' } -Stale

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                $errors | Should -BeNullOrEmpty
            }

            It 'lets an empty REDIS_DATABASE take the lowest free index, not clash with stack one at 0' {
                Add-OtherStack $script:ServicesFolder 'other' @{ REDIS_DATABASE = '0' }

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ REDIS_DATABASE = '' }) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                $errors | Should -BeNullOrEmpty
            }

            It 'refuses an empty REDIS_DATABASE when all 16 databases are taken, and names the stacks' {
                foreach ($index in 0..15) {
                    Add-OtherStack $script:ServicesFolder "stack-$index" @{ REDIS_DATABASE = [string]$index; DB_NAME = "db$index"; SEARCH_SCOPE = "scope$index"; REDIS_CHANNEL = "ch$index"; PLATFORM_HOSTNAME = "h$index.dev.internal"; PLATFORM_PORT = [string](9100 + $index); FRONTEND_PORT = [string](9500 + $index); VOLUME_PREFIX = "stack-$index" }
                }

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ REDIS_DATABASE = '' }) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike 'All 16 Redis databases of the services stack are used by registered stacks: stack-0, stack-1*stack-15. Remove one first.'
            }

            It 'does not look for a Redis database when the stack uses no Redis, and its index clashes with nothing' {
                foreach ($index in 0..15) {
                    Add-OtherStack $script:ServicesFolder "stack-$index" @{ REDIS_DATABASE = [string]$index; DB_NAME = "db$index"; SEARCH_SCOPE = "scope$index"; REDIS_CHANNEL = "ch$index"; PLATFORM_HOSTNAME = "h$index.dev.internal"; PLATFORM_PORT = [string](9100 + $index); FRONTEND_PORT = [string](9500 + $index); VOLUME_PREFIX = "stack-$index" }
                }
                $files = [string[]]@($script:PlatformFileList | Where-Object { $_ -ne 'docker-compose/shared-redis.yml' })

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ REDIS_DATABASE = '' }) -ComposeFiles $files -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                $errors | Should -BeNullOrEmpty
            }

            It 'does not clash a stack that uses Redis with one that uses none, on the same index' {
                Add-OtherStack $script:ServicesFolder 'other' @{ REDIS_DATABASE = '' } -Files $script:PlatformFileListHttp

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ REDIS_DATABASE = '0' }) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                $errors | Should -BeNullOrEmpty
            }

            It 'names the key when a port in .env is not a number' {
                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ PLATFORM_PORT = 'abc' }) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*PLATFORM_PORT*'
            }
        }

        Context 'standalone servers (S18)' {
            It 'names a server container or volume the folder still holds, with its volume prefix and project' {
                Mock Get-StandaloneServerLeftovers { [string[]]@('platform-vc-db-1', 'pfx_postgres_data') }

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder @{ VOLUME_PREFIX = 'pfx' }) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 2
                $errors[0] | Should -BeLike '*holds platform-vc-db-1 from a standalone start*./remove.ps1*fresh folder*'
                $errors[1] | Should -BeLike '*holds pfx_postgres_data from a standalone start*'
                Should -Invoke Get-StandaloneServerLeftovers -Times 1 -ParameterFilter { $VolumePrefix -ceq 'pfx' -and $ProjectName -ceq 'platform' }
            }

            It 'asks Docker nothing with -WithoutDocker' {
                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' -WithoutDocker | Out-Null

                Should -Invoke Get-StandaloneServerLeftovers -Times 0
                Should -Invoke Get-ServicesHealthProblems -Times 0
            }
        }

        Context 'peer names (S11)' {
            It 'refuses PEER_PLATFORMS_FROM_SOURCE naming the stack''s own hostname, whatever its case' {
                $values = New-PlatformValues $script:ServicesFolder @{ PEER_PLATFORMS_FROM_SOURCE = 'other.dev.internal;Platform.DEV.internal' }

                $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*PEER_PLATFORMS_FROM_SOURCE*own name*platform.dev.internal*'
            }
        }

        It 'names an EXTRA_CA_CERTS file that is missing' {
            $values = New-PlatformValues $script:ServicesFolder @{ EXTRA_CA_CERTS = 'certs/local-ca.crt' }

            $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            @($errors).Count | Should -Be 1
            $errors[0] | Should -BeLike "*EXTRA_CA_CERTS*$(Join-Path $script:PlatformFolder 'certs/local-ca.crt')*"
        }

        It 'reports the checks that need no services stack even when there is none' {
            $values = New-PlatformValues (Join-Path $TestDrive 'nowhere') @{ EXTRA_CA_CERTS = 'missing.crt' }

            $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

            @($errors).Count | Should -Be 2
            $errors[0] | Should -BeLike '*Start it first*'
            $errors[1] | Should -BeLike '*EXTRA_CA_CERTS*'
        }
    }
}

Describe 'Get-StackPreflightWarnings' -Tag 'Unit' {
    BeforeEach {
        Mock Test-HostnameLoopback { $false }
        $script:ServicesFolder = New-ServicesFolder
    }

    It 'prints the hosts line of a platform whose name is not loopback' {
        $warnings = Get-StackPreflightWarnings -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $TestDrive

        @($warnings).Count | Should -Be 1
        $warnings[0] | Should -BeLike '*Add this line to your hosts file: 127.0.0.1 platform.dev.internal*'
        Should -Invoke Test-HostnameLoopback -Times 1 -ParameterFilter { $Hostname -ceq 'platform.dev.internal' }
    }

    It 'is empty when the name is loopback' {
        Mock Test-HostnameLoopback { $true }

        Get-StackPreflightWarnings -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $TestDrive | Should -BeNullOrEmpty
    }

    It 'asks about no name in a <Role> stack' -ForEach @(
        @{ Role = '' }
        @{ Role = 'services' }
    ) {
        Get-StackPreflightWarnings -EnvValues @{ STACK_ROLE = $Role; PLATFORM_HOSTNAME = 'x.dev.internal' } -ComposeFiles ([string[]]@('docker-compose.yml')) -SolutionFolder $TestDrive | Should -BeNullOrEmpty
        Should -Invoke Test-HostnameLoopback -Times 0
    }
}

Describe 'Get-DevCertificateCoverageError' -Tag 'Unit' {
    BeforeEach {
        $script:SolutionFolder = New-Folder "cert-solution-$([guid]::NewGuid().ToString('N'))"
    }

    It 'is null when backend/certs/localhost.pem covers the name' {
        $null = New-CertificateFile (Join-Path $script:SolutionFolder 'backend/certs') @('localhost', '*.dev.internal')

        Get-DevCertificateCoverageError -SolutionFolder $script:SolutionFolder -Hostname 'tenant.dev.internal' | Should -BeNullOrEmpty
    }

    It 'names the host name and the renewal when the certificate does not cover it (S11)' {
        $null = New-CertificateFile (Join-Path $script:SolutionFolder 'backend/certs') @('localhost')

        $message = Get-DevCertificateCoverageError -SolutionFolder $script:SolutionFolder -Hostname 'tenant.dev.internal'

        $message | Should -BeLike '*development certificate*does not cover PLATFORM_HOSTNAME tenant.dev.internal*https://tenant.dev.internal*.NET SDK 10*Run: dotnet dev-certs https --clean, then dotnet dev-certs https --trust.'
        $message | Should -Not -BeLike '*localhost.pem*'
    }

    It 'reports a missing file the same way: nothing covers the name' {
        Get-DevCertificateCoverageError -SolutionFolder $script:SolutionFolder -Hostname 'tenant.dev.internal' | Should -BeLike '*does not cover PLATFORM_HOSTNAME tenant.dev.internal*'
    }
}

Describe 'Get-RunningStackProjects' -Tag 'Unit' {
    BeforeEach {
        $script:Bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
        $script:PreviousPath = $env:PATH
    }

    AfterEach {
        $env:PATH = $script:PreviousPath
    }

    It 'lists the non-stale projects that have running containers, and never asks about a stale one' -Skip:$IsWindows {
        $log = New-FakeCommand $script:Bin 'docker' @'
case "$*" in
  *project=tenant*) echo abc123; exit 0 ;;
  *project=mgmt*) exit 0 ;;
esac
echo "unexpected: $*" >&2
exit 99
'@
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"
        $registrations = [pscustomobject[]]@(
            [pscustomobject]@{ project = 'mgmt'; folder = '/m'; Stale = $false }
            [pscustomobject]@{ project = 'tenant'; folder = '/t'; Stale = $false }
            [pscustomobject]@{ project = 'gone'; folder = '/g'; Stale = $true }
        )

        $running = Get-RunningStackProjects -Registrations $registrations

        $running | Should -Be @('tenant')
        $calls = @(Get-FakeCommandCalls $log)
        $calls | Should -HaveCount 2
        $calls | ForEach-Object { $_ | Should -BeLike 'container ls --quiet --filter label=com.docker.compose.project=*' }
        $calls -join "`n" | Should -Not -BeLike '*gone*'
    }

    It 'asks Docker nothing for no registration' -Skip:$IsWindows {
        $log = New-FakeCommand $script:Bin 'docker'
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"

        $running = Get-RunningStackProjects -Registrations ([pscustomobject[]]@())

        @($running) | Should -HaveCount 0
        @(Get-FakeCommandCalls $log) | Should -HaveCount 0
    }

    It 'throws with Docker''s message when Docker cannot answer' -Skip:$IsWindows {
        $null = New-FakeCommand $script:Bin 'docker' "echo 'daemon is down' >&2; exit 1"
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"
        $registrations = [pscustomobject[]]@([pscustomobject]@{ project = 'tenant'; folder = '/t'; Stale = $false })

        { Get-RunningStackProjects -Registrations $registrations } |
            Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "*'docker container ls' failed*daemon is down*"
    }
}

Describe 'Format-RunningStacks' -Tag 'Unit' {
    It 'names each running project with the folder of its registration, in the order given' {
        $registrations = [pscustomobject[]]@(
            [pscustomobject]@{ project = 'mgmt'; folder = '/work/mgmt'; Stale = $false }
            [pscustomobject]@{ project = 'tenant'; folder = '/work/tenant'; Stale = $false }
        )

        $names = Format-RunningStacks -Registrations $registrations -Projects ([string[]]@('tenant', 'mgmt'))

        @($names) | Should -Be @('tenant (/work/tenant)', 'mgmt (/work/mgmt)')
    }

    It 'returns nothing for no running project' {
        # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
        $names = Format-RunningStacks -Registrations ([pscustomobject[]]@()) -Projects ([string[]]@())

        $names.Count | Should -Be 0
    }
}

Describe 'Get-PlatformPublicUrl' -Tag 'Unit' {
    BeforeAll {
        $script:PlatformHttps = [string[]]@('../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/https.yml', 'docker-compose/platform.yml')
        $script:PlatformHttp = [string[]]@('../services/docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/platform.yml')
    }

    It 'is the platform''s name and port in a platform stack: the one URL (S19)' {
        $values = @{ STACK_ROLE = 'platform'; PLATFORM_HOSTNAME = 'tenant.dev.internal'; PLATFORM_PORT = '8091' }

        Get-PlatformPublicUrl -EnvValues $values -ComposeFiles $script:PlatformHttps | Should -Be 'https://tenant.dev.internal:8091'
        Get-PlatformPublicUrl -EnvValues $values -ComposeFiles $script:PlatformHttp | Should -Be 'http://tenant.dev.internal:8091'
    }

    It 'is the Platform service URL of a standalone stack, and nothing for a services stack (it has no platform)' {
        # A second listed service: the Platform URL is picked out of a list, not taken as the only one.
        $standalone = [string[]]@('docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/elasticsearch.yml')

        Get-PlatformPublicUrl -EnvValues @{ STACK_ROLE = ''; PLATFORM_HOSTNAME = 'ignored.dev.internal'; PLATFORM_PORT = '8095' } -ComposeFiles $standalone | Should -Be 'http://localhost:8095'
        Get-PlatformPublicUrl -EnvValues @{ STACK_ROLE = 'services' } -ComposeFiles ([string[]]@('docker-compose.yml', 'docker-compose/services-network.yml')) | Should -BeNullOrEmpty
    }
}

Describe 'Get-StackComposeVersionError' -Tag 'Unit' {
    It 'is null for a standalone stack on any Compose, and asks nothing' {
        Mock Get-ComposeVersion { '2.1.0' }

        Get-StackComposeVersionError -EnvValues @{ STACK_ROLE = '' } | Should -BeNullOrEmpty
        Get-StackComposeVersionError -EnvValues @{} | Should -BeNullOrEmpty

        Should -Invoke Get-ComposeVersion -Times 0
    }

    It 'is null for a <Role> stack on a Compose that reads the second .env' -ForEach @(
        @{ Role = 'platform' }, @{ Role = 'services' }
    ) {
        Mock Get-ComposeVersion { '2.24.6' }

        Get-StackComposeVersionError -EnvValues @{ STACK_ROLE = $Role } | Should -BeNullOrEmpty
    }

    It 'names the version, the role and 2.24.6 for a <Role> stack on an older Compose (P18, Review Focus 6)' -ForEach @(
        @{ Role = 'platform' }, @{ Role = 'services' }
    ) {
        Mock Get-ComposeVersion { '2.23.0' }

        Get-StackComposeVersionError -EnvValues @{ STACK_ROLE = $Role } | Should -BeLike "Docker Compose 2.23.0 is too old for a $Role stack: 2.24.6 or later is required.*"
    }

    It 'says not found when Compose does not answer' {
        Mock Get-ComposeVersion { throw [System.InvalidOperationException]::new('no plugin') }

        Get-StackComposeVersionError -EnvValues @{ STACK_ROLE = 'platform' } | Should -BeLike 'Docker Compose not found is too old for a platform stack: 2.24.6 or later is required.*'
    }
}

Describe 'Get-StackProjectNameError' -Tag 'Unit' {
    It 'names COMPOSE_PROJECT_NAME for a platform stack that has none (Review Focus 5)' -ForEach @(
        @{ Values = @{ STACK_ROLE = 'platform' } }
        @{ Values = @{ STACK_ROLE = 'platform'; COMPOSE_PROJECT_NAME = '  ' } }
    ) {
        Get-StackProjectNameError -EnvValues $Values | Should -BeLike '*COMPOSE_PROJECT_NAME is empty in .env*project*services stack*start.ps1*'
    }

    It 'is null for a platform stack that has one, and for the other roles' {
        Get-StackProjectNameError -EnvValues @{ STACK_ROLE = 'platform'; COMPOSE_PROJECT_NAME = 'tenant' } | Should -BeNullOrEmpty
        Get-StackProjectNameError -EnvValues @{ STACK_ROLE = 'services' } | Should -BeNullOrEmpty
        Get-StackProjectNameError -EnvValues @{ STACK_ROLE = '' } | Should -BeNullOrEmpty
    }
}

Describe 'Select-StackIndexNames (P8)' -Tag 'Unit' {
    BeforeAll {
        # GET /_alias: index name -> alias names. Two stacks, "tenant" and "tenant-2", whose names overlap as prefixes.
        $script:Aliases = @{
            'tenant-product-ab12cd34ef'   = @('tenant-product-active')
            'tenant-2-product-zz99yy88xx' = @('tenant-2-product-active')
        }
        $script:IndexNames = [string[]]@(
            'tenant-product-ab12cd34ef', 'tenant-product-0123456789', 'tenant-2-product-zz99yy88xx', 'tenant-2-membership', 'tenant-member', '.kibana_1'
        )
    }

    # Review Focus 3: removing scope tenant while a stack with scope tenant-2 exists.
    It 'returns the indexes of the own aliases, then the own orphans, and nothing of tenant-2 or of a doc type tenant never aliased (Review Focus 3)' {
        $names = Select-StackIndexNames -Scope 'tenant' -Aliases $script:Aliases -IndexNames $script:IndexNames

        $names | Should -Be @('tenant-product-ab12cd34ef', 'tenant-product-0123456789')
    }

    It 'follows the active and the backup alias, each with its index, and lists an index once' {
        $aliases = @{
            'tenant-product-ab12cd34ef'  = @('tenant-product-active')
            'tenant-product-0123456789'  = @('tenant-product-backup')
            'tenant-category-ab12cd34ef' = @('tenant-category-active')
        }

        $names = Select-StackIndexNames -Scope 'tenant' -Aliases $aliases -IndexNames ([string[]]@($aliases.Keys))

        $names | Should -HaveCount 3
        $names | Should -Contain 'tenant-product-0123456789'
        $names | Should -Contain 'tenant-category-ab12cd34ef'
    }

    It 'deletes an orphan without a suffix when its doc type is an own alias type' {
        $names = Select-StackIndexNames -Scope 'tenant' -Aliases $script:Aliases -IndexNames ([string[]]@('tenant-product-ab12cd34ef', 'tenant-product'))

        $names | Should -Be @('tenant-product-ab12cd34ef', 'tenant-product')
    }

    It 'keeps an index whose suffix is not ten lower case letters or digits' {
        $names = Select-StackIndexNames -Scope 'tenant' -Aliases $script:Aliases -IndexNames ([string[]]@('tenant-product-ab12cd34ef', 'tenant-product-short', 'tenant-product-ab12cd34efgh', 'tenant-product-AB12CD34EF'))

        $names | Should -Be @('tenant-product-ab12cd34ef')
    }

    It 'returns nothing for a scope with no alias: there are no own doc types to match an orphan against' {
        $names = Select-StackIndexNames -Scope 'other' -Aliases $script:Aliases -IndexNames $script:IndexNames

        @($names) | Should -HaveCount 0
    }

    It 'lowercases the scope and escapes it: a dot in the scope is no wildcard' {
        $aliases = @{ 'a.b-product-ab12cd34ef' = @('a.b-product-active'); 'axb-product-ab12cd34ef' = @('axb-product-active') }

        $names = Select-StackIndexNames -Scope 'A.B' -Aliases $aliases -IndexNames ([string[]]@($aliases.Keys))

        $names | Should -Be @('a.b-product-ab12cd34ef')
    }

    It 'takes no alias of another stack for its own, whatever the aliases of an index also say' {
        $aliases = @{ 'tenant-product-ab12cd34ef' = @('shared-alias', 'tenant-product-active'); 'elsewhere-1' = @('shared-alias') }

        $names = Select-StackIndexNames -Scope 'tenant' -Aliases $aliases -IndexNames ([string[]]@($aliases.Keys))

        $names | Should -Be @('tenant-product-ab12cd34ef')
    }
}

Describe 'Remove-StackSearchIndexes (S12)' -Tag 'Unit' {
    BeforeEach {
        $global:IndexCalls = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RestMethod {
            $global:IndexCalls.Add("$Method $Uri")
            if ($Method -eq 'Get' -and "$Uri" -like '*/_alias') {
                [pscustomobject]@{
                    'tenant-product-ab12cd34ef'   = [pscustomobject]@{ aliases = [pscustomobject]@{ 'tenant-product-active' = [pscustomobject]@{} } }
                    'tenant-2-product-zz99yy88xx' = [pscustomobject]@{ aliases = [pscustomobject]@{ 'tenant-2-product-active' = [pscustomobject]@{} } }
                    'tenant-product-0123456789'   = [pscustomobject]@{ aliases = [pscustomobject]@{} }
                }
            }
            elseif ($Method -eq 'Get') {
                , @([pscustomobject]@{ index = 'tenant-product-ab12cd34ef' }, [pscustomobject]@{ index = 'tenant-product-0123456789' }, [pscustomobject]@{ index = 'tenant-2-product-zz99yy88xx' }, [pscustomobject]@{ index = 'tenant-member' })
            }
            else {
                [pscustomobject]@{ acknowledged = $true }
            }
        }
        $script:EsValues = [ordered]@{ ES_PORT = '9201'; ELASTIC_PASSWORD = 'es-secret'; COMPOSE_FILE = 'docker-compose.yml;docker-compose/elasticsearch.yml' }
    }

    AfterAll {
        Remove-Variable -Name IndexCalls -Scope Global -ErrorAction Ignore
    }

    It 'lists the aliases and the indexes, then deletes each own index by its exact name, over http without HTTPS' {
        $reason = Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant'

        $reason | Should -BeNullOrEmpty
        @($global:IndexCalls) | Should -Be @(
            'Get http://localhost:9201/_alias'
            'Get http://localhost:9201/_cat/indices?format=json&h=index'
            'Delete http://localhost:9201/tenant-product-ab12cd34ef'
            'Delete http://localhost:9201/tenant-product-0123456789'
        )
    }

    It 'uses https and skips the certificate check when the services stack lists https.yml, and sends the elastic user''s basic credentials' {
        $script:EsValues['COMPOSE_FILE'] = 'docker-compose.yml;docker-compose/https.yml;docker-compose/elasticsearch.yml'

        $null = Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant'

        @($global:IndexCalls) | ForEach-Object { $_ | Should -BeLike '* https://localhost:9201/*' }
        $expected = 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('elastic:es-secret'))
        Should -Invoke Invoke-RestMethod -Times 4 -Exactly -ParameterFilter { $SkipCertificateCheck -and $Headers['Authorization'] -ceq $expected }
    }

    It 'returns Elasticsearch''s reason when a delete fails, after trying the others' {
        Mock Invoke-RestMethod {
            $global:IndexCalls.Add("$Method $Uri")
            if ("$Uri" -like '*/_alias') {
                [pscustomobject]@{ 'tenant-product-ab12cd34ef' = [pscustomobject]@{ aliases = [pscustomobject]@{ 'tenant-product-active' = [pscustomobject]@{} } } }
            }
            elseif ($Method -eq 'Get') {
                , @([pscustomobject]@{ index = 'tenant-product-ab12cd34ef' }, [pscustomobject]@{ index = 'tenant-product-0123456789' })
            }
            elseif ("$Uri" -like '*ab12cd34ef') {
                throw [System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 400 (Bad Request).')
            }
        }

        $reason = Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant'

        $reason | Should -BeLike '*tenant-product-ab12cd34ef*400*'
        @($global:IndexCalls) | Should -Contain 'Delete http://localhost:9201/tenant-product-0123456789'
    }

    It 'treats an index Elasticsearch no longer has as deleted' {
        Mock Invoke-RestMethod {
            $global:IndexCalls.Add("$Method $Uri")
            if ("$Uri" -like '*/_alias') {
                [pscustomobject]@{ 'tenant-product-ab12cd34ef' = [pscustomobject]@{ aliases = [pscustomobject]@{ 'tenant-product-active' = [pscustomobject]@{} } } }
            }
            elseif ($Method -eq 'Get') {
                , @([pscustomobject]@{ index = 'tenant-product-ab12cd34ef' })
            }
            else {
                throw [System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 404 (Not Found).', $null, [System.Net.HttpStatusCode]::NotFound)
            }
        }

        Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant' | Should -BeNullOrEmpty
    }

    It 'returns the reason when Elasticsearch cannot be reached, deleting nothing' {
        Mock Invoke-RestMethod { throw [System.Net.Http.HttpRequestException]::new('Connection refused (localhost:9201)') }

        $reason = Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant'

        $reason | Should -BeLike '*Connection refused*'
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
    }

    # A default of 9200 would send the deletes to whatever else listens there.
    It 'returns a reason, and sends nothing, when the services .env has no <Key>' -ForEach @(
        @{ Key = 'ES_PORT' }
        @{ Key = 'ELASTIC_PASSWORD' }
    ) {
        $script:EsValues[$Key] = ''

        $reason = Remove-StackSearchIndexes -EnvValues $script:EsValues -Scope 'tenant'

        $reason | Should -BeLike "*$Key*"
        Should -Invoke Invoke-RestMethod -Times 0
    }
}

Describe 'Remove-StackDatabase (S12)' -Tag 'Unit' {
    BeforeEach {
        $script:Bin = Join-Path $TestDrive "fake-docker-$([guid]::NewGuid().ToString('N'))"
        $script:PreviousPath = $env:PATH
        $script:ServicesFolder = New-Folder "services-$([guid]::NewGuid().ToString('N'))"
    }

    AfterEach {
        $env:PATH = $script:PreviousPath
    }

    It 'throws for a database name that is not letters, digits and underscores' {
        { Remove-StackDatabase -ServicesFolder $script:ServicesFolder -Provider 'postgres' -DbName 'a;b' } | Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage "*'a;b'*"
        { Remove-StackDatabase -ServicesFolder $script:ServicesFolder -Provider 'postgres' -DbName '' } | Should -Throw -ExceptionType ([System.ArgumentException])
    }

    It 'runs the <Provider> drop in vc-db of the services folder, with the password from the container, and returns $null' -Skip:$IsWindows -ForEach @(
        @{ Provider = 'postgres'; Expected = @('psql -U postgres -c ''DROP DATABASE IF EXISTS "VirtoCommerce_tenant" WITH (FORCE)''') }
        @{ Provider = 'mysql'; Expected = @('mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e ''DROP DATABASE IF EXISTS `VirtoCommerce_tenant`''') }
        @{ Provider = 'sqlserver'; Expected = @('/opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$MSSQL_SA_PASSWORD" -b -Q "IF DB_ID(''VirtoCommerce_tenant'') IS NOT NULL BEGIN ALTER DATABASE [VirtoCommerce_tenant] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [VirtoCommerce_tenant] END"') }
    ) {
        # The fake records the folder it ran in beside the arguments.
        $log = New-FakeCommand $script:Bin 'docker' 'pwd >> "$0.cwd"'
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"

        $reason = Remove-StackDatabase -ServicesFolder $script:ServicesFolder -Provider $Provider -DbName 'VirtoCommerce_tenant'

        $reason | Should -BeNullOrEmpty
        @(Get-FakeCommandCalls $log) | Should -Be @("compose exec -T vc-db sh -c $Expected")
        # One argument for the whole command: compose, exec, -T, vc-db, sh, -c, <command>.
        @(Get-FakeCommandArgumentCounts $log) | Should -Be @(7)
        (Get-Content -LiteralPath (Join-Path $script:Bin 'docker.cwd')) | Should -Be @((Resolve-Path -LiteralPath $script:ServicesFolder).ProviderPath)
    }

    It 'returns the reason when the drop fails' -Skip:$IsWindows {
        $null = New-FakeCommand $script:Bin 'docker' 'echo "ERROR: database is being accessed by other users" >&2; exit 1'
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"

        $reason = Remove-StackDatabase -ServicesFolder $script:ServicesFolder -Provider 'postgres' -DbName 'VirtoCommerce_tenant'

        $reason | Should -BeLike '*being accessed by other users*'
    }

    It 'returns a reason when docker exec exits non-zero and says nothing' -Skip:$IsWindows {
        $null = New-FakeCommand $script:Bin 'docker' 'exit 7'
        $env:PATH = "$script:Bin$([System.IO.Path]::PathSeparator)$script:PreviousPath"

        Remove-StackDatabase -ServicesFolder $script:ServicesFolder -Provider 'mysql' -DbName 'db1' | Should -BeLike '*exit code 7*'
    }
}
