BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"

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

    function script:Write-ExportedCertificate {
        # What Export-DevCertificate leaves in $Destination: localhost.pem with the given DNS names, and a localhost.key.
        param([string]$Destination, [string[]]$DnsNames)

        $null = New-CertificateFile $Destination $DnsNames
        Set-Content -LiteralPath (Join-Path $Destination 'localhost.key') -Value 'key'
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

Describe 'Get-CurrentDevCertificate' -Tag 'Unit' {
    It 'returns the certificate dotnet exports now, and deletes the folder it exported into' {
        Mock Export-DevCertificate { $script:ExportFolder = $Destination; Write-ExportedCertificate $Destination @('localhost', '*.dev.internal'); $true }

        $certificate = Get-CurrentDevCertificate

        $certificate | Should -BeOfType ([System.Security.Cryptography.X509Certificates.X509Certificate2])
        # Assigned first: the function returns its array wrapped (unary comma), and the assignment unwraps it.
        $dnsNames = Get-CertificateDnsNames -Certificate $certificate
        $dnsNames | Should -Be @('localhost', '*.dev.internal')
        $script:ExportFolder | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath $script:ExportFolder | Should -BeFalse
    }

    It 'exports outside the solution folder, into a folder of its own each time' {
        Mock Export-DevCertificate { $script:ExportFolders += @($Destination); Write-ExportedCertificate $Destination @('localhost'); $true }
        $script:ExportFolders = @()

        $null = Get-CurrentDevCertificate
        $null = Get-CurrentDevCertificate

        $script:ExportFolders.Count | Should -Be 2
        $script:ExportFolders[0] | Should -Not -Be $script:ExportFolders[1]
        $script:ExportFolders | ForEach-Object { $_ | Should -BeLike "$([System.IO.Path]::GetTempPath())*" }
    }

    It 'is null, leaving the check to start, without dotnet' {
        Mock Export-DevCertificate { $false }

        Get-CurrentDevCertificate | Should -BeNullOrEmpty
    }

    It 'is null, and deletes the folder, when the export fails' {
        Mock Export-DevCertificate { $script:ExportFolder = $Destination; throw [System.InvalidOperationException]::new('dev-certs failed') }

        Get-CurrentDevCertificate | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:ExportFolder | Should -BeFalse
    }

    It 'is null for an export that cannot be read' {
        Mock Export-DevCertificate { Set-Content -LiteralPath (Join-Path $Destination 'localhost.pem') -Value 'not a certificate'; Set-Content -LiteralPath (Join-Path $Destination 'localhost.key') -Value 'key'; $true }

        Get-CurrentDevCertificate | Should -BeNullOrEmpty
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
        # Start's HTTPS check exports dotnet's certificate: by default one that covers the platform's name.
        Mock Export-DevCertificate { Write-ExportedCertificate $Destination @('localhost', '*.dev.internal'); $true }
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

        Context 'names and certificate (S11)' {
            It 'refuses PEER_PLATFORMS_FROM_SOURCE naming the stack''s own hostname, whatever its case' {
                $values = New-PlatformValues $script:ServicesFolder @{ PEER_PLATFORMS_FROM_SOURCE = 'other.dev.internal;Platform.DEV.internal' }

                $errors = Get-StackPreflightErrors -EnvValues $values -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*PEER_PLATFORMS_FROM_SOURCE*own name*platform.dev.internal*'
            }

            It 'refuses the certificate dotnet has when it does not cover PLATFORM_HOSTNAME, and says how to renew it' {
                Mock Export-DevCertificate { Write-ExportedCertificate $Destination @('localhost'); $true }

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*development certificate*platform.dev.internal*Run: dotnet dev-certs https --clean, then dotnet dev-certs https --trust.'
                $errors[0] | Should -Not -BeLike '*localhost.pem*'
            }

            It 'checks the certificate on a first start too: no backend/certs folder exists yet' {
                Mock Export-DevCertificate { Write-ExportedCertificate $Destination @('localhost'); $true }
                Test-Path -LiteralPath (Join-Path $script:PlatformFolder 'backend') | Should -BeFalse

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform'

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*does not cover PLATFORM_HOSTNAME platform.dev.internal*'
                Should -Invoke Export-DevCertificate -Times 1 -Exactly
            }

            It 'accepts a certificate that covers it' {
                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Should -BeNullOrEmpty
            }

            It 'tests the certificate start will export, not a stale one in backend/certs' {
                $null = New-CertificateFile (Join-Path $script:PlatformFolder 'backend/certs') @('localhost')

                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Should -BeNullOrEmpty
            }

            It 'leaves the certificate to start when dotnet is missing or cannot export it' {
                Mock Export-DevCertificate { $false }

                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Should -BeNullOrEmpty
                Mock Export-DevCertificate { throw [System.InvalidOperationException]::new('dev-certs failed') }
                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Should -BeNullOrEmpty
            }

            It 'does not look at the certificate in HTTP mode' {
                Mock Export-DevCertificate { Write-ExportedCertificate $Destination @('localhost'); $true }

                Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileListHttp -SolutionFolder $script:PlatformFolder -ProjectName 'platform' | Should -BeNullOrEmpty
                Should -Invoke Export-DevCertificate -Times 0
            }

            It 'checks the certificate with -WithoutDocker: dotnet is not Docker' {
                Mock Export-DevCertificate { Write-ExportedCertificate $Destination @('localhost'); $true }

                $errors = Get-StackPreflightErrors -EnvValues (New-PlatformValues $script:ServicesFolder) -ComposeFiles $script:PlatformFileList -SolutionFolder $script:PlatformFolder -ProjectName 'platform' -WithoutDocker

                @($errors).Count | Should -Be 1
                $errors[0] | Should -BeLike '*does not cover PLATFORM_HOSTNAME*'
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
