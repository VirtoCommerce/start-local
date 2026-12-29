# The shell the compose files hand to containers, run on this machine against stand-ins: the platform health checks
# (only a 200 reply is healthy) and es-setup's kibana_system loop (gives up after 120 attempts, records the outcome).
# The commands come from `docker compose config`, so an escaping slip in the YAML shows here and not only in the smoke
# tier. Needs bash, plus openssl and python3 for the health checks. It runs only off Windows: the commands are written
# for a Linux container's shell.
# The stand-in platform is a few lines of Python: it answers GET /health with the status in its status file, over plain
# HTTP or over TLS with a self-signed certificate.
BeforeDiscovery {
    $script:hasTools = -not $IsWindows -and [bool](Get-Command docker -ErrorAction SilentlyContinue) -and
        [bool](Get-Command bash -ErrorAction SilentlyContinue)
    $script:hasServers = $script:hasTools -and [bool](Get-Command openssl -ErrorAction SilentlyContinue) -and
        [bool](Get-Command python3 -ErrorAction SilentlyContinue)
    # modules-sync is written for the container's GNU tools; macOS has others (find without -printf).
    $script:hasGnuTools = $script:hasTools -and $IsLinux
    # Asked here: a -Skip is evaluated on every system, also where there is no `id`.
    $script:isRoot = $script:hasGnuTools -and (id -u) -eq 0
}

BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    # The service's command or health check as Compose renders it, with Compose's $$ escape undone (what the
    # container's shell receives).
    function script:Get-RenderedShell {
        param([Parameter(Mandatory)][string[]]$ComposeFiles, [Parameter(Mandatory)][string]$Service, [switch]$HealthCheck)
        $folder = New-ComposeFixtureFolder -ComposeFiles $ComposeFiles
        try {
            $rendered = (Invoke-ComposeConfigJson $folder).services.$Service
            $text = if ($HealthCheck) { $rendered.healthcheck.test[-1] } else { $rendered.command[-1] }
            $text.Replace('$$', '$')
        }
        finally {
            Remove-Item -LiteralPath (Split-Path $folder -Parent) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    function script:Get-FreePort {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    }

    # Starts a server in $Root and waits until it accepts connections. Returns the process.
    function script:Start-StandIn {
        param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string[]]$Arguments, [Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][int]$Port)
        $process = Start-Process -FilePath $FilePath -ArgumentList $Arguments -WorkingDirectory $Root -PassThru `
            -RedirectStandardOutput (Join-Path $Root 'server.out') -RedirectStandardError (Join-Path $Root 'server.err')
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        while ([DateTime]::UtcNow -lt $deadline) {
            $client = [System.Net.Sockets.TcpClient]::new()
            try {
                $client.Connect([System.Net.IPAddress]::Loopback, $Port)
                return $process
            }
            catch [System.Net.Sockets.SocketException] {
                Start-Sleep -Milliseconds 100
            }
            finally {
                $client.Dispose()
            }
        }
        $process.Kill()
        throw [System.InvalidOperationException]::new("The stand-in server '$FilePath' did not listen on port ${Port}: $(Get-Content -LiteralPath (Join-Path $Root 'server.err') -Raw -ErrorAction Ignore)")
    }

    # Runs the health check, pointed at $Port instead of the container's PLATFORM_PORT (the fixture's .env has the
    # standard one), and returns bash's exit code.
    function script:Invoke-HealthCheck {
        param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][int]$Port)
        $containerPort = Get-PortDefault 'PLATFORM_PORT'
        $null = & bash -c $Command.Replace("127.0.0.1:$containerPort", "127.0.0.1:$Port").Replace("127.0.0.1/$containerPort", "127.0.0.1/$Port") 2>&1
        $LASTEXITCODE
    }
}

Describe 'Platform health checks' -Tag 'Compose' -Skip:(-not $script:hasServers) {
    BeforeAll {
        $script:Root = Join-Path (Get-TestScratchRoot) "sl-health-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $script:Root
        $script:Port = Get-FreePort
        $script:StatusFile = Join-Path $script:Root 'status'
        Set-Content -LiteralPath (Join-Path $script:Root 'server.py') -Value @'
import http.server, ssl, sys
port, status_file, cert, key = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def do_GET(self):
        status = int(open(status_file).read().strip())
        body = b'Healthy' if status == 200 else b'Unhealthy'
        self.send_response(status)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
server = http.server.HTTPServer(('127.0.0.1', port), Handler)
if cert != '-':
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
'@
        $null = & openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' -keyout (Join-Path $script:Root 'key.pem') -out (Join-Path $script:Root 'cert.pem') 2>&1
        Assert-NativeSuccess 'openssl req'

        # Runs the check against the stand-in for each status; returns the exit codes by status.
        function script:Get-CheckResults {
            param([Parameter(Mandatory)][string]$Check, [switch]$Tls)
            # '-' for no TLS: Start-Process drops an empty argument.
            $tlsArguments = if ($Tls) { 'cert.pem', 'key.pem' } else { '-', '-' }
            Set-Content -LiteralPath $script:StatusFile -Value '200'
            $server = Start-StandIn -FilePath 'python3' -Arguments (@('server.py', $script:Port, 'status') + $tlsArguments) -Root $script:Root -Port $script:Port
            try {
                $results = [ordered]@{}
                foreach ($status in 200, 503, 404) {
                    Set-Content -LiteralPath $script:StatusFile -Value $status
                    $results[[string]$status] = Invoke-HealthCheck -Command $Check -Port $script:Port
                }
                $results
            }
            finally {
                $server.Kill()
                $server.WaitForExit()
            }
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context '<Mode>' -ForEach @(
        @{ Mode = 'HTTP mode (bash /dev/tcp)'; Tls = $false; Files = @('docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml') }
        @{ Mode = 'HTTPS mode (openssl s_client, unverified self-signed certificate)'; Tls = $true; Files = @('docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/platform.https.yml') }
    ) {
        BeforeAll {
            $script:Check = Get-RenderedShell -ComposeFiles $Files -Service 'vc-platform-web' -HealthCheck
        }

        It 'is unhealthy while nothing listens' {
            Invoke-HealthCheck -Command $script:Check -Port $script:Port | Should -Not -Be 0
        }

        It 'is healthy for 200 only' {
            $results = Get-CheckResults -Check $script:Check -Tls:$Tls

            $results['200'] | Should -Be 0
            $results['503'] | Should -Not -Be 0
            $results['404'] | Should -Not -Be 0
        }
    }

    # S7: a platform stack's container listens on its own PLATFORM_PORT, not the standalone default, and the check probes
    # that port. The stand-in listens on the stack's PLATFORM_PORT, so nothing here rewrites the port.
    Context 'a platform stack, <Mode>' -ForEach @(
        @{
            Mode = 'HTTP mode'; Tls = $false
            ServicesFiles = @('docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/services-network.yml', 'docker-compose/services-database.yml')
            PlatformFiles = @('docker-compose.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/platform.yml', 'docker-compose/platform-shared.yml', 'docker-compose/platform-shared-postgres.yml')
        }
        @{
            Mode = 'HTTPS mode'; Tls = $true
            ServicesFiles = @('docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/services-network.yml', 'docker-compose/services-database.yml')
            PlatformFiles = @('docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/shared-certs.yml', 'docker-compose/shared-network.yml', 'docker-compose/shared-postgres.yml', 'docker-compose/platform.yml', 'docker-compose/platform.https.yml', 'docker-compose/platform-shared.yml', 'docker-compose/platform-shared.https.yml', 'docker-compose/platform-shared-postgres.yml')
        }
    ) {
        BeforeAll {
            $fixture = New-SharedStackFixture -ServicesFiles $ServicesFiles -PlatformFiles $PlatformFiles -PlatformEnv @{ PLATFORM_PORT = $script:Port }
            try {
                $script:Check = (Invoke-ComposeConfigJson $fixture.PlatformFolder).services.'vc-platform-web'.healthcheck.test[-1].Replace('$$', '$')
            }
            finally {
                Remove-Item -LiteralPath $fixture.Root -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It 'probes the stack''s PLATFORM_PORT, not the standalone default' {
            $script:Check | Should -Match "127\.0\.0\.1[:/]$($script:Port)\b"
            $script:Check | Should -Not -Match "127\.0\.0\.1[:/]$(Get-PortDefault 'PLATFORM_PORT')\b"
        }

        It 'is unhealthy while nothing listens, and healthy for 200 only' {
            Invoke-HealthCheck -Command $script:Check -Port $script:Port | Should -Not -Be 0

            $results = Get-CheckResults -Check $script:Check -Tls:$Tls

            $results['200'] | Should -Be 0
            $results['503'] | Should -Not -Be 0
            $results['404'] | Should -Not -Be 0
        }
    }
}

Describe 'es-setup kibana_system loop' -Tag 'Compose' -Skip:(-not $script:hasTools) {
    BeforeAll {
        $script:SecuredKibanaFiles = [string[]]@('docker-compose.yml', 'docker-compose/https.yml', 'docker-compose/postgres.yml', 'docker-compose/elasticsearch.yml', 'docker-compose/elasticsearch.https.yml', 'docker-compose/kibana.yml')
        $command = Get-RenderedShell -ComposeFiles ($script:SecuredKibanaFiles -ne 'docker-compose/kibana.yml') -Service 'es-setup'
        # The reset of the outcome record, then the password step up to the new record; the rest needs the
        # Elasticsearch image.
        $lines = $command -split "`n"
        $reset = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -like 'rm -f /tmp/kibana-password-*' })
        $wait = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -like 'echo "Waiting for Elasticsearch"' })
        $first = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -like 'attempt=0' })
        $last = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -like '*touch /tmp/kibana-password-failed*' })
        $reset | Should -BeGreaterOrEqual 0
        # Before the wait for Elasticsearch: a restarted container keeps its /tmp, and until the reset start.ps1 would
        # read the last run's outcome.
        $wait | Should -BeGreaterThan $reset
        $first | Should -BeGreaterThan $wait
        $last | Should -BeGreaterThan $first
        $script:Loop = (@($lines[$reset]) + $lines[$first..$last]) -join "`n"
        $script:Root = Join-Path (Get-TestScratchRoot) "sl-es-setup-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $script:Root
    }

    AfterAll {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'records <Expected> after <Attempts> curl call(s) when Elasticsearch accepts the password <Accepts>, and start.ps1 reads that record' -TestCases @(
        @{ Accepts = 'at once'; SucceedsOnCall = 1; Attempts = 1; Expected = 'kibana-password-set' }
        # The last attempt the loop makes still counts.
        @{ Accepts = 'on the last attempt'; SucceedsOnCall = 120; Attempts = 120; Expected = 'kibana-password-set' }
        @{ Accepts = 'never'; SucceedsOnCall = 0; Attempts = 120; Expected = 'kibana-password-failed' }
    ) {
        param($Accepts, $SucceedsOnCall, $Attempts, $Expected)
        $folder = Join-Path $script:Root ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        # The records of an earlier run of the same container: the reset must clear both.
        foreach ($staleRecord in 'kibana-password-set', 'kibana-password-failed') {
            $null = New-Item -ItemType File -Path (Join-Path $folder $staleRecord)
        }
        # curl and sleep are stubbed, and the records go to the scratch folder instead of /tmp. curl counts its calls and
        # answers {} (the password is set) from call SucceedsOnCall on; 0 means never.
        $curlStub = "curl() { echo x >> '$folder/calls'; if [ $SucceedsOnCall -gt 0 ] && [ `$(wc -l < '$folder/calls') -ge $SucceedsOnCall ]; then echo '{}'; else echo '{`"error`":`"unauthorized`"}'; fi; }"
        $shellScript = "$curlStub`nsleep() { :; }`n" + $script:Loop.Replace('/tmp/', "$folder/")

        $output = & bash -c $shellScript 2>&1 | Out-String

        $LASTEXITCODE | Should -Be 0 -Because $output
        @(Get-ChildItem -LiteralPath $folder -Filter 'kibana-password-*' | ForEach-Object { $_.Name }) | Should -Be @($Expected)
        @(Get-Content -LiteralPath (Join-Path $folder 'calls')).Count | Should -Be $Attempts
        if ($Expected -like '*failed') {
            $output | Should -Match 'Gave up setting the kibana_system password'
            # Every 12th attempt logs the last reply.
            ([regex]::Matches($output, 'Still setting the kibana_system password')).Count | Should -Be 10
        }

        # The reader of start.ps1, run here against the records the loop just wrote: both sides name the same files.
        Mock Invoke-DockerCompose { & bash -c ($args[-1].Replace('/tmp/', "$folder/")) }
        $warning = Get-KibanaPasswordWarning -ComposeFiles $script:SecuredKibanaFiles -TimeoutSeconds 0
        if ($Expected -like '*failed') {
            $warning | Should -BeLike '*gave up*'
        }
        else {
            $warning | Should -BeNullOrEmpty
        }
    }

    It 'reads a run that has recorded nothing yet as pending' {
        $folder = Join-Path $script:Root ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        Mock Invoke-DockerCompose { & bash -c ($args[-1].Replace('/tmp/', "$folder/")) }

        Get-KibanaPasswordWarning -ComposeFiles $script:SecuredKibanaFiles -TimeoutSeconds 0 | Should -BeLike '*not set the kibana_system password yet*'
    }
}

# The modules-sync container: the volume follows the image, and keeps what the admin UI installed or updated.
Describe 'modules-sync' -Tag 'Compose' -Skip:(-not $script:hasGnuTools) {
    BeforeAll {
        $script:Sync = Get-RenderedShell -ComposeFiles 'docker-compose.yml', 'docker-compose/postgres.yml', 'docker-compose/platform.yml', 'docker-compose/platform-modules-sync.yml' -Service 'modules-sync'
        $script:Root = Join-Path (Get-TestScratchRoot) "sl-modules-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $script:Root

        # Writes the module <Name> into <Folder>; -Content tells two builds of one version apart.
        function script:Set-TestModule {
            param([string]$Folder, [string]$Name, [string]$Version, [string]$Tag, [string]$Content = 'x')
            $path = Join-Path $Folder $Name
            $null = New-Item -ItemType Directory -Path (Join-Path $path 'bin') -Force
            $tagLine = if ($Tag) { "<version-tag>$Tag</version-tag>" } else { '<version-tag />' }
            Set-Content -LiteralPath (Join-Path $path 'module.manifest') -Value "<module>`n  <id>$Name</id>`n  <version>$Version</version>`n  $tagLine`n  <platformVersion>3.9.0</platformVersion>`n</module>"
            Set-Content -LiteralPath (Join-Path $path 'bin/module.dll') -Value $Content
        }

        # Runs the sync with the stand-in image and volume folders; returns "<name> <version> <content>" of each module.
        function script:Invoke-ModuleSync {
            $shellScript = $script:Sync.Replace('/opt/virtocommerce/platform/modules', $image).Replace('/platform-modules', $volume)
            $script:SyncOutput = & bash -c $shellScript 2>&1 | Out-String
            $LASTEXITCODE | Should -Be 0 -Because $script:SyncOutput
            [string[]]@(Get-ChildItem -LiteralPath $volume -Directory -Force | Where-Object { Get-ChildItem -LiteralPath $_.FullName -Force } | Sort-Object Name | ForEach-Object {
                    $version = ([xml](Get-Content -LiteralPath (Join-Path $_.FullName 'module.manifest') -Raw)).module.version
                    "$($_.Name) $version $(Get-Content -LiteralPath (Join-Path $_.FullName 'bin/module.dll'))"
                })
        }

        function script:Get-UninstalledFromVolume {
            & bash -c $script:UninstalledModulesShell.Replace('/opt/virtocommerce/platform/modules', $volume)
            $LASTEXITCODE | Should -Be 0
        }

        function script:Get-VersionsForSwitch {
            & bash -c $script:VolumeVersionsShell.Replace('/platform-modules', $volume)
            $LASTEXITCODE | Should -Be 0
        }

        # The same script, killed (SIGKILL, as by `docker kill`) just before it runs <Command> with an argument that ends in <Target>.
        function script:Stop-ModuleSync {
            param([string]$Command, [string]$Target)
            $trap = "$Command() { for argument in `"`$@`"; do case `"`$argument`" in *'$Target') kill -9 `$`$ ;; esac; done; command $Command `"`$@`"; }"
            $shellScript = $script:Sync.Replace('/opt/virtocommerce/platform/modules', $image).Replace('/platform-modules', $volume)
            $null = & bash -c "$trap`n$shellScript" 2>&1
            $LASTEXITCODE | Should -Be 137 -Because "the sync must be killed at '$Command ... $Target'"
        }
    }

    AfterAll {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $image = Join-Path $script:Root "$([guid]::NewGuid().ToString('N'))/image"
        $volume = Join-Path (Split-Path -Parent $image) 'volume'
        $null = New-Item -ItemType Directory -Path $image, $volume
        Set-TestModule $image 'Cart' '3.1.0' -Content 'first'
        Set-TestModule $image 'Orders' '3.1.0' -Content 'first'
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first'
    }

    It 'keeps a module installed from the admin UI, over a restart and over a new image' {
        Set-TestModule $volume 'Quote' '3.2.0' -Content 'admin'
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first', 'Quote 3.2.0 admin'

        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second', 'Orders 3.1.0 first', 'Quote 3.2.0 admin'
    }

    It 'replaces every module of the image with a new build''s, of the same version too' {
        Set-TestModule $image 'Cart' '3.1.0' -Content 'rebuilt, longer'
        # A file the new build no longer has must not stay.
        Set-Content -LiteralPath (Join-Path $volume 'Cart/bin/old.dll') -Value 'x'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 rebuilt, longer', 'Orders 3.1.0 first'
        Join-Path $volume 'Cart/bin/old.dll' | Should -Not -Exist
    }

    It 'keeps a module updated from the admin UI until the image has the same or a newer version' {
        Set-TestModule $volume 'Cart' '3.10.0' -Content 'admin'
        Set-TestModule $image 'Orders' '3.2.0' -Content 'second'
        Invoke-ModuleSync | Should -Be 'Cart 3.10.0 admin', 'Orders 3.2.0 second'
        $script:SyncOutput | Should -Match '(?m)^Kept Cart 3\.10\.0 from the admin UI: the image has 3\.1\.0$'

        Set-TestModule $image 'Cart' '3.11.0' -Content 'third'
        Invoke-ModuleSync | Should -Be 'Cart 3.11.0 third', 'Orders 3.2.0 second'
    }

    It 'takes a release over the prerelease of the same version that the admin UI installed' {
        Set-TestModule $volume 'Cart' '3.2.0' 'alpha.5' -Content 'admin'
        Set-TestModule $image 'Cart' '3.2.0' -Content 'release'

        Invoke-ModuleSync | Should -Be 'Cart 3.2.0 release', 'Orders 3.1.0 first'
    }

    It 'goes back with an image that was built on older versions on purpose' {
        Set-TestModule $image 'Cart' '3.0.0' -Content 'older'

        Invoke-ModuleSync | Should -Be 'Cart 3.0.0 older', 'Orders 3.1.0 first'
    }

    It 'removes a module that a new image no longer has' {
        Remove-Item -LiteralPath (Join-Path $image 'Orders') -Recurse

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first'
        $script:SyncOutput | Should -Match '(?m)^Removed Orders: the image no longer has it$'
    }

    It 'changes no file of the same image''s modules, which a running platform may use' {
        Set-Content -LiteralPath (Join-Path $volume 'Cart/bin/module.dll') -Value 'in use'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 in use', 'Orders 3.1.0 first'
    }

    It 'adds a module that is new in the image' {
        Set-TestModule $image 'Quote' '3.2.0' -Content 'second'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first', 'Quote 3.2.0 second'
    }

    It 'leaves a module uninstalled in the admin UI out: at the next start, over a rebuild, and over a newer version' {
        Remove-Item -LiteralPath (Join-Path $volume 'Orders') -Recurse
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first'
        $script:SyncOutput | Should -Match '(?m)^Left out Orders: uninstalled in the admin UI'

        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second'

        Set-TestModule $image 'Orders' '3.4.0' -Content 'third'
        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second'
    }

    # Docker leaves an empty folder in the volume where a *.Web folder of MODULE_SOURCE_PATHS was mounted.
    It 'counts an empty folder as uninstalled, and a folder with files but no manifest as broken' {
        Get-ChildItem -LiteralPath (Join-Path $volume 'Orders') | Remove-Item -Recurse
        Remove-Item -LiteralPath (Join-Path $volume 'Cart/module.manifest')

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first'
    }

    It 'keeps an uninstalled module that the admin UI installed again' {
        Remove-Item -LiteralPath (Join-Path $volume 'Orders') -Recurse
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first'
        Set-TestModule $volume 'Orders' '3.5.0' -Content 'admin'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.5.0 admin'
    }

    It 'adds an uninstalled module again once the package dropped it and then listed it again' {
        Remove-Item -LiteralPath (Join-Path $volume 'Orders'), (Join-Path $image 'Orders') -Recurse
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first'
        Set-TestModule $image 'Orders' '3.1.0' -Content 'again'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 again'
    }

    # What the admin UI did wins in this mode: only it removes a module that it updated.
    It 'keeps a module updated from the admin UI when a new image no longer has it' {
        Set-TestModule $volume 'Orders' '3.2.0' -Content 'admin'
        Remove-Item -LiteralPath (Join-Path $image 'Orders') -Recurse

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.2.0 admin'
        $script:SyncOutput | Should -Match '(?m)^Kept Orders 3\.2\.0 from the admin UI: the image no longer has it$'
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.2.0 admin'
    }

    It 'takes no module for uninstalled after a run that was killed <Label>' -ForEach @(
        @{ Label = 'before it removes the old folder'; Kills = @(, @('rm', '/Cart')) }
        @{ Label = 'between the old folder and the new one'; Kills = @(, @('mv', '/Cart')) }
        @{ Label = 'twice at the same place'; Kills = @(@('mv', '/Cart'), @('mv', '/Cart')) }
        @{ Label = 'at one module, then at the next one'; Kills = @(@('mv', '/Cart'), @('mv', '/Orders')) }
        @{ Label = 'before it writes the record'; Kills = @(, @('mv', '/.start-local-image')) }
        @{ Label = 'after it wrote the record'; Kills = @(, @('rm', '/.start-local-sync')) }
    ) {
        Set-TestModule $volume 'Quote' '3.2.0' -Content 'admin'
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Set-TestModule $image 'Orders' '3.3.0' -Content 'second'
        foreach ($kill in $Kills) {
            Stop-ModuleSync $kill[0] $kill[1]
        }

        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second', 'Orders 3.3.0 second', 'Quote 3.2.0 admin'
        # The interrupted run is over: from here on a folder that is gone was uninstalled.
        Remove-Item -LiteralPath (Join-Path $volume 'Cart') -Recurse
        Invoke-ModuleSync | Should -Be 'Orders 3.3.0 second', 'Quote 3.2.0 admin'
    }

    It 'still leaves an uninstalled module out after a run that was killed at another one' {
        Remove-Item -LiteralPath (Join-Path $volume 'Orders') -Recurse
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Stop-ModuleSync 'mv' '/Cart'

        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second'
    }

    # The image of the killed run is gone again: the volume must follow the earlier image, whose fingerprint the record has.
    It 'follows the earlier image again after a run for another one was killed (<Command> <Target>)' -ForEach @(
        @{ Command = 'mv'; Target = '/.start-local-image' }, @{ Command = 'rm'; Target = '/Orders' }, @{ Command = 'mv'; Target = '/Quote' }
    ) {
        $earlier = "$image-earlier"
        & cp -a $image $earlier
        Set-TestModule $volume 'Extra' '1.0.0' -Content 'admin'
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Set-TestModule $image 'Quote' '3.3.0' -Content 'second'
        Remove-Item -LiteralPath (Join-Path $image 'Orders') -Recurse
        Stop-ModuleSync $Command $Target
        $image = $earlier

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Extra 1.0.0 admin', 'Orders 3.1.0 first'
    }

    It 'takes a module for uninstalled again after it had repaired it with the same image' {
        Remove-Item -LiteralPath (Join-Path $volume 'Cart/module.manifest')
        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first'
        Remove-Item -LiteralPath (Join-Path $volume 'Cart') -Recurse

        Invoke-ModuleSync | Should -Be 'Orders 3.1.0 first'
    }

    # The journal names a module only once its copy is complete.
    It 'leaves no trace of a module whose copy failed: its uninstall counts afterwards' {
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Stop-ModuleSync 'cp' '/.new'
        Remove-Item -LiteralPath (Join-Path $volume 'Cart') -Recurse

        Invoke-ModuleSync | Should -Be 'Orders 3.1.0 first'
    }

    It 'stops with the file''s name instead of overwriting a module whose version it cannot read' {
        Set-TestModule $volume 'Cart' '3.9.0' -Content 'admin'
        Set-Content -LiteralPath (Join-Path $volume 'Cart/module.manifest') -Value '<module><id>Cart</id></module>'
        Set-TestModule $image 'Cart' '3.2.0' -Content 'second'

        { Invoke-ModuleSync } | Should -Throw '*No version in *Cart/module.manifest*'

        Get-Content -LiteralPath (Join-Path $volume 'Cart/bin/module.dll') | Should -BeExactly 'admin'
    }

    It 'stops instead of taking a folder that it cannot read for uninstalled' -Skip:$script:isRoot {
        $folder = Join-Path $volume 'Orders'
        & chmod 000 $folder
        try {
            { Invoke-ModuleSync } | Should -Throw '*Orders*'
        }
        finally {
            & chmod 755 $folder
        }
    }

    It 'skips a folder of the image that is no module' {
        $null = New-Item -ItemType Directory -Path (Join-Path $image 'NoModule')
        Set-Content -LiteralPath (Join-Path $image 'NoModule/readme.txt') -Value 'x'

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first'
        $script:SyncOutput | Should -Match 'Skipped NoModule'
        Get-Content -LiteralPath (Join-Path $volume '.start-local-image') | Should -Not -Match 'NoModule'

        $null = Invoke-ModuleSync
        $script:SyncOutput | Should -Not -Match 'NoModule' -Because 'it is said once for each image'
    }

    It 'finishes the work of a run that was killed midway' {
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Set-TestModule $volume '.new' '3.3.0' -Content 'half'

        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second', 'Orders 3.1.0 first'
    }

    It 'leaves the volume alone when the image has no modules folder (a modules folder in MODULE_SOURCE_PATHS)' {
        Remove-Item -LiteralPath $image -Recurse

        Invoke-ModuleSync | Should -Be 'Cart 3.1.0 first', 'Orders 3.1.0 first'
    }

    # The other shells that read this volume (modules-mode.ps1), over what the real sync left.
    It 'lists as uninstalled exactly the modules that the sync left out' {
        Get-UninstalledFromVolume | Should -BeNullOrEmpty
        Remove-Item -LiteralPath (Join-Path $volume 'Orders') -Recurse
        Set-TestModule $volume 'Quote' '3.2.0' -Content 'admin'
        $null = Invoke-ModuleSync

        Get-UninstalledFromVolume | Should -Be 'Orders'
    }

    It 'lists nothing as uninstalled where a modules folder of MODULE_SOURCE_PATHS covers the volume' {
        Get-ChildItem -LiteralPath $volume -Force | Remove-Item -Recurse -Force

        Get-UninstalledFromVolume | Should -BeNullOrEmpty
    }

    It 'lists the versions for the switch to the package until they are reported, and again after the admin UI has decided in between' {
        Set-TestModule $volume 'Cart' '3.10.0' 'alpha.5' -Content 'admin'
        Get-VersionsForSwitch | Should -Be 'Cart 3.10.0-alpha.5', 'Orders 3.1.0'
        Get-VersionsForSwitch | Should -Be 'Cart 3.10.0-alpha.5', 'Orders 3.1.0'
        # What Set-PackageSwitchReported does.
        $null = New-Item -ItemType File -Path (Join-Path $volume '.start-local-package')
        Get-VersionsForSwitch | Should -BeNullOrEmpty

        Invoke-ModuleSync | Should -Be 'Cart 3.10.0 admin', 'Orders 3.1.0 first'
        Get-VersionsForSwitch | Should -Be 'Cart 3.10.0-alpha.5', 'Orders 3.1.0'
    }

    # Both directions: what the admin UI did is as it was when it decides again, and the changed package applies.
    It 'goes back to what the admin UI did after the package decided for a while' {
        Remove-Item -LiteralPath (Join-Path $volume 'Orders') -Recurse
        Set-TestModule $volume 'Quote' '3.2.0' -Content 'admin'
        $null = Invoke-ModuleSync
        $null = New-Item -ItemType File -Path (Join-Path $volume '.start-local-package')
        Set-TestModule $image 'Cart' '3.3.0' -Content 'second'
        Set-TestModule $image 'Search' '3.3.0' -Content 'second'

        Invoke-ModuleSync | Should -Be 'Cart 3.3.0 second', 'Quote 3.2.0 admin', 'Search 3.3.0 second'
    }
}
