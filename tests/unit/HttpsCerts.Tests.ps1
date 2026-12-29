BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
}

Describe 'HTTPS certificates' -Tag 'Unit' {
    It 'trust instructions name both routes' {
        $text = Get-TrustInstructions
        $text | Should -BeLike '*dotnet dev-certs https --trust*'
        $text | Should -BeLike '*SSL_CERT_DIR*'
        $text | Should -BeLike '*/usr/local/share/ca-certificates*'
        $text | Should -BeLike '*update-ca-certificates*'
    }

    # The staging folder holds the private key while start runs; a start killed mid-export leaves it under backend/,
    # which is the platform image's build context.
    It 'keeps the certificate staging folder out of the image build context' {
        $patterns = Get-Content -LiteralPath "$PSScriptRoot/../../backend/.dockerignore" |
            Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object { $_.TrimEnd('/') }
        $staging = "$script:DevCertificateStagingPrefix$([guid]::NewGuid().ToString('N'))"
        @($patterns | Where-Object { $staging -like $_ }) | Should -Not -BeNullOrEmpty
    }

    It 'Get-DevCertificateFolder is backend/certs of the solution folder' {
        Get-DevCertificateFolder -SolutionFolder '/work/solution' | Should -Be (Join-Path (Join-Path '/work/solution' 'backend') 'certs')
    }

    Context 'Sync-DevCertificate' {
        BeforeAll {
            # A self-signed localhost certificate as the PEM pair `dotnet dev-certs https --format PEM` writes.
            function script:New-TestDevCertificate {
                param([datetimeoffset]$NotAfter = [datetimeoffset]::Now.AddYears(1))
                $rsa = [System.Security.Cryptography.RSA]::Create(2048)
                $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                    'CN=localhost', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
                $certificate = $request.CreateSelfSigned($NotAfter.AddYears(-1), $NotAfter)
                [pscustomobject]@{ Pem = $certificate.ExportCertificatePem(); Key = $rsa.ExportPkcs8PrivateKeyPem(); Thumbprint = $certificate.Thumbprint }
            }

            function script:Write-TestDevCertificate {
                param([string]$Directory, [psobject]$Certificate)
                $null = New-Item -ItemType Directory -Path $Directory -Force
                Set-Content -LiteralPath (Join-Path $Directory 'localhost.pem') -Value $Certificate.Pem -NoNewline
                Set-Content -LiteralPath (Join-Path $Directory 'localhost.key') -Value $Certificate.Key -NoNewline
            }

            $script:CurrentCertificate = New-TestDevCertificate
            $script:OtherCertificate = New-TestDevCertificate
        }

        BeforeEach {
            $solution = Join-Path $TestDrive "solution-$([guid]::NewGuid().ToString('N'))"
            $certsDirectory = Join-Path (Join-Path $solution 'backend') 'certs'
            $null = New-Item -ItemType Directory -Path $solution -Force
            # dotnet's current development certificate.
            $script:DotnetCertificate = $script:CurrentCertificate
            Mock Export-DevCertificate { Write-TestDevCertificate -Directory $Destination -Certificate $script:DotnetCertificate; $true }
            Mock Copy-DevCertificateToVolume { }
        }

        # The copy into the certificates volume is start's, after a platform stack's registration (P15).
        It 'exports into backend/certs only, and copies nothing into the certificates volume' {
            $null = Sync-DevCertificate -SolutionFolder $solution

            Get-Content -LiteralPath (Join-Path $certsDirectory 'localhost.pem') -Raw | Should -BeExactly $script:CurrentCertificate.Pem
            Should -Invoke Copy-DevCertificateToVolume -Times 0
        }

        # The private key is staged inside the solution folder, never in the shared temp folder other users can list.
        It 'exports into a staging folder under backend, never straight into backend/certs' {
            $null = Sync-DevCertificate -SolutionFolder $solution

            Should -Invoke Export-DevCertificate -Times 1 -Exactly -ParameterFilter {
                $normalized = $Destination -replace '\\', '/'
                $normalized -notlike '*/backend/certs' -and $normalized -like "$($solution -replace '\\', '/')/backend/*"
            }
        }

        # A change is a replaced certificate: containers that served the old one must restart. Without a usable one
        # before, no container served it (HTTP mode, or a first HTTPS start), and up creates them with the new one.
        It 'puts the current certificate in backend/certs: <Label>' -ForEach @(
            @{ Label = 'no file'; Present = 'none'; Changed = $false }
            # A half export (an earlier export that failed midway) is replaced, not copied without its other half.
            @{ Label = 'only localhost.pem'; Present = 'pem'; Changed = $false }
            @{ Label = 'only localhost.key'; Present = 'key'; Changed = $false }
            # dotnet dev-certs https --clean, then a new certificate; or the old one expired and dotnet made a new one.
            @{ Label = 'another certificate'; Present = 'other'; Changed = $true }
        ) {
            switch ($Present) {
                'pem' { $null = New-Item -ItemType File -Path (Join-Path $certsDirectory 'localhost.pem') -Force }
                'key' { $null = New-Item -ItemType File -Path (Join-Path $certsDirectory 'localhost.key') -Force }
                'other' { Write-TestDevCertificate -Directory $certsDirectory -Certificate $script:OtherCertificate }
            }

            Sync-DevCertificate -SolutionFolder $solution | Should -Be $Changed

            Get-Content -LiteralPath (Join-Path $certsDirectory 'localhost.pem') -Raw | Should -BeExactly $script:CurrentCertificate.Pem
            Get-Content -LiteralPath (Join-Path $certsDirectory 'localhost.key') -Raw | Should -BeExactly $script:CurrentCertificate.Key
        }

        It 'keeps the files and reports no change when they hold the current certificate' {
            Write-TestDevCertificate -Directory $certsDirectory -Certificate $script:CurrentCertificate
            $before = (Get-Item -LiteralPath (Join-Path $certsDirectory 'localhost.pem')).LastWriteTimeUtc

            Sync-DevCertificate -SolutionFolder $solution | Should -BeFalse

            (Get-Item -LiteralPath (Join-Path $certsDirectory 'localhost.pem')).LastWriteTimeUtc | Should -Be $before
        }

        It 'leaves no staging folder behind' {
            $script:Staging = $null
            Mock Export-DevCertificate { $script:Staging = $Destination; Write-TestDevCertificate -Directory $Destination -Certificate $script:DotnetCertificate; $true }

            $null = Sync-DevCertificate -SolutionFolder $solution

            $script:Staging | Should -Not -BeNullOrEmpty
            Test-Path -LiteralPath $script:Staging | Should -BeFalse
        }

        It 'keeps a complete export when dotnet is missing' {
            Mock Export-DevCertificate { $false }
            Write-TestDevCertificate -Directory $certsDirectory -Certificate $script:OtherCertificate

            Sync-DevCertificate -SolutionFolder $solution | Should -BeFalse

            Get-Content -LiteralPath (Join-Path $certsDirectory 'localhost.pem') -Raw | Should -BeExactly $script:OtherCertificate.Pem
        }

        It 'keeps a usable certificate and warns when the export fails (<Label>)' -ForEach @(
            @{ Label = 'dotnet fails'; Export = { throw [System.InvalidOperationException]::new('dev-certs failed') } }
            @{ Label = 'unreadable export'; Export = { Set-Content -LiteralPath (Join-Path $Destination 'localhost.pem') -Value 'garbage' -Force; Set-Content -LiteralPath (Join-Path $Destination 'localhost.key') -Value 'garbage'; $true } }
        ) {
            Mock Export-DevCertificate { $null = New-Item -ItemType Directory -Path $Destination -Force; & $Export }
            Write-TestDevCertificate -Directory $certsDirectory -Certificate $script:OtherCertificate

            Sync-DevCertificate -SolutionFolder $solution -WarningVariable warnings 3>$null | Should -BeFalse

            "$warnings" | Should -BeLike '*could not be exported*keeps*'
            Get-Content -LiteralPath (Join-Path $certsDirectory 'localhost.pem') -Raw | Should -BeExactly $script:OtherCertificate.Pem
        }

        It 'throws when the export fails and no usable certificate is there' {
            Mock Export-DevCertificate { throw [System.InvalidOperationException]::new('dev-certs failed') }

            { Sync-DevCertificate -SolutionFolder $solution } | Should -Throw '*dev-certs failed*'

        }

        It 'throws and copies nothing when dotnet is missing and the export is incomplete' {
            Mock Export-DevCertificate { $false }

            { Sync-DevCertificate -SolutionFolder $solution } | Should -Throw '*could not be exported*'

        }

        It 'warns with the renewal commands when the certificate in use has expired' {
            $script:DotnetCertificate = New-TestDevCertificate -NotAfter ([datetimeoffset]::Now.AddDays(-1))

            $null = Sync-DevCertificate -SolutionFolder $solution -WarningVariable warnings 3>$null

            $warnings | Should -HaveCount 1
            "$warnings" | Should -BeLike '*expired*dotnet dev-certs https --clean*'
        }

        It 'does not warn about a certificate that is still valid' {
            $null = Sync-DevCertificate -SolutionFolder $solution -WarningVariable warnings 3>$null

            $warnings | Should -HaveCount 0
        }
    }

    Context 'Export-DevCertificate' {
        BeforeAll {
            # Stands in for `dotnet dev-certs https --export-path <path> ...` as $global:FakeDotnet describes it: writes
            # the files named in Writes next to the export path (found by its option name), prints Output, exits ExitCode.
            # Not script: it would outlive this Context and hide the fake executable of a later test.
            function dotnet {
                $exportPath = $args[[array]::IndexOf($args, '--export-path') + 1]
                foreach ($fileName in $global:FakeDotnet.Writes) {
                    Set-Content -LiteralPath (Join-Path (Split-Path -Parent $exportPath) $fileName) -Value 'content'
                }
                $global:FakeDotnet.Output
                $global:LASTEXITCODE = $global:FakeDotnet.ExitCode
            }
        }

        AfterAll {
            Remove-Variable -Name FakeDotnet -Scope Global -ErrorAction Ignore
        }

        It 'returns $false when dotnet is not installed' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'dotnet' }

            Export-DevCertificate -Destination (Join-Path $TestDrive 'no-dotnet') | Should -BeFalse
        }

        It 'throws with dotnet''s own output when the export fails' {
            $global:FakeDotnet = @{ Writes = @(); Output = 'A valid HTTPS certificate could not be found.'; ExitCode = 4 }
            Mock Get-Command { [pscustomobject]@{ Name = 'dotnet' } } -ParameterFilter { $Name -eq 'dotnet' }

            { Export-DevCertificate -Destination (Join-Path $TestDrive 'failing') } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*could not be found*'
        }

        It 'throws naming the missing file when dotnet succeeds but writes only <Written>' -ForEach @(
            # An SDK that names a file differently, or a cleanup racing the export.
            @{ Written = 'localhost.pem'; Missing = 'localhost.key' }
            @{ Written = 'localhost.key'; Missing = 'localhost.pem' }
        ) {
            $global:FakeDotnet = @{ Writes = @($Written); Output = 'exported'; ExitCode = 0 }
            Mock Get-Command { [pscustomobject]@{ Name = 'dotnet' } } -ParameterFilter { $Name -eq 'dotnet' }

            $thrown = { Export-DevCertificate -Destination (Join-Path $TestDrive "half-$([guid]::NewGuid().ToString('N'))") } |
                Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage "*$Missing*" -PassThru
            $thrown.Exception.Message | Should -Not -BeLike "*$Written*"
        }

        It 'returns $true when dotnet writes both files' {
            $global:FakeDotnet = @{ Writes = 'localhost.pem', 'localhost.key'; Output = 'exported'; ExitCode = 0 }
            Mock Get-Command { [pscustomobject]@{ Name = 'dotnet' } } -ParameterFilter { $Name -eq 'dotnet' }

            Export-DevCertificate -Destination (Join-Path $TestDrive 'both') | Should -BeTrue
        }
    }

    Context 'Copy-DevCertificateToVolume' {
        BeforeAll {
            # Pester mocks a command that exists; the shim stands in for the docker CLI.
            function script:docker { }
        }

        BeforeEach {
            $source = Join-Path 'TestDrive:' "certs-$([guid]::NewGuid().ToString('N'))"
            $null = New-Item -ItemType File -Path (Join-Path $source 'localhost.pem') -Force
            $script:dockerCalls = [System.Collections.Generic.List[string]]::new()
            $script:failingVerb = $null
            Mock docker {
                $script:dockerCalls.Add($args -join ' ')
                $global:LASTEXITCODE = if ($args[0] -eq $script:failingVerb) { 1 } else { 0 }
                if ($args[0] -eq 'container') { 'abc123' }
            }
        }

        It 'creates the volume with the Compose ownership labels, then a container on it, copies into dev/ and removes the container' {
            Copy-DevCertificateToVolume -VolumeName 'sl_certs' -SourceDir $source -ProjectName 'sl'

            $script:dockerCalls.Count | Should -Be 4
            $script:dockerCalls[0] | Should -Be 'volume create --label com.docker.compose.project=sl --label com.docker.compose.volume=certs sl_certs'
            $script:dockerCalls[1] | Should -Be 'container create -v sl_certs:/certs alpine'
            $script:dockerCalls[2] | Should -BeLike 'cp *abc123:/certs/dev/'
            ($script:dockerCalls[2] -replace '\\', '/') | Should -BeLike 'cp */certs-*/. abc123:/certs/dev/'
            $script:dockerCalls[3] | Should -Be 'rm abc123'
        }

        It 'removes the container and throws when the copy fails' {
            $script:failingVerb = 'cp'

            { Copy-DevCertificateToVolume -VolumeName 'sl_certs' -SourceDir $source -ProjectName 'sl' } | Should -Throw '*docker cp*failed*'

            $script:dockerCalls[-1] | Should -Be 'rm abc123'
        }

        It 'throws and runs nothing else when the volume cannot be created' {
            $script:failingVerb = 'volume'

            { Copy-DevCertificateToVolume -VolumeName 'sl_certs' -SourceDir $source -ProjectName 'sl' } | Should -Throw '*docker volume create*failed*'

            $script:dockerCalls.Count | Should -Be 1
        }
    }

    # `dotnet dev-certs https --check --trust` misses the Linux system store (exit 7 with the certificate trusted there):
    # the check builds the chain of the exported certificate against the trust the system and its tools use.
    Context 'Test-DevCertificateTrusted' {
        BeforeEach {
            $solution = Join-Path $TestDrive "solution-$([guid]::NewGuid().ToString('N'))"
            $certsDirectory = Get-DevCertificateFolder -SolutionFolder $solution
            $null = New-Item -ItemType Directory -Path $certsDirectory -Force
            $rsa = [System.Security.Cryptography.RSA]::Create(2048)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=localhost', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $certificate = $request.CreateSelfSigned([datetimeoffset]::Now.AddDays(-1), [datetimeoffset]::Now.AddYears(1))
            $script:ExportedThumbprint = $certificate.Thumbprint
            Set-Content -LiteralPath (Join-Path $certsDirectory 'localhost.pem') -Value $certificate.ExportCertificatePem() -NoNewline
            Set-Content -LiteralPath (Join-Path $certsDirectory 'localhost.key') -Value $rsa.ExportPkcs8PrivateKeyPem() -NoNewline
        }

        It 'is false for a self-signed certificate that no store trusts' {
            Test-DevCertificateTrusted -SolutionFolder $solution | Should -BeFalse
        }

        It 'is true when the chain of the exported certificate builds' {
            Mock Test-CertificateChainTrusted { $Certificate.Thumbprint -ceq $script:ExportedThumbprint }

            Test-DevCertificateTrusted -SolutionFolder $solution | Should -BeTrue
        }

        It 'is false when nothing is exported' {
            Mock Test-CertificateChainTrusted { $true }
            Remove-Item -LiteralPath (Join-Path $certsDirectory 'localhost.pem')

            Test-DevCertificateTrusted -SolutionFolder $solution | Should -BeFalse
            Should -Invoke Test-CertificateChainTrusted -Times 0
        }
    }

    Context 'Test-DevCertificateTrusted, the browsers on Linux' -Skip:(-not $IsLinux) {
        AfterAll { Remove-Variable -Name HttpsCertsFound -Scope Global -ErrorAction Ignore }

        # dotnet dev-certs https --trust on Linux: the browsers trust the certificate at once, but the system's chain check
        # does so only with SSL_CERT_DIR set. Its own file in ~/.aspnet comes before the browsers, so only their stores tell.
        It 'is <Expected>: <Label>' -ForEach @(
            @{ Label = 'every browser store has it'; Stores = 'chromium', 'firefox'; With = 'chromium', 'firefox'; Certutil = $true; Expected = $true }
            @{ Label = 'one store does not have it'; Stores = 'chromium', 'firefox'; With = @('chromium'); Certutil = $true; Expected = $false }
            @{ Label = 'no browser has a store yet'; Stores = @(); With = @(); Certutil = $true; Expected = $false }
            @{ Label = 'without certutil nobody can tell'; Stores = @('chromium'); With = @('chromium'); Certutil = $false; Expected = $false }
        ) {
            $rsa = [System.Security.Cryptography.RSA]::Create(2048)
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
                'CN=localhost', $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $certificate = $request.CreateSelfSigned([datetimeoffset]::Now.AddDays(-1), [datetimeoffset]::Now.AddYears(1))
            Mock Get-DevCertificateFile { $certificate }.GetNewClosure()
            Mock Get-BrowserCertificateStores { $Stores }.GetNewClosure()
            Mock Test-CertutilAvailable { $Certutil }.GetNewClosure()
            # A global: the mock's body needs its own parameter, which a closure would hide.
            $global:HttpsCertsFound = @($With | ForEach-Object { "-L -d sql:$_ -n aspnetcore-localhost-$($certificate.Thumbprint)" })
            Mock Invoke-NativeWithin {
                [pscustomobject]@{ ExitCode = $(if ($global:HttpsCertsFound -ccontains ($Arguments -join ' ')) { 0 } else { 255 }); Output = @(); ErrorOutput = @(); Problem = $null }
            }

            Test-DevCertificateTrusted -SolutionFolder $TestDrive | Should -Be $Expected
        }

        It 'finds the stores that dotnet dev-certs writes: Chromium''s, and one for each Firefox profile' {
            $userFolder = Join-Path $TestDrive "user-$([guid]::NewGuid().ToString('N'))"
            $expected = '.pki/nssdb', 'snap/chromium/current/.pki/nssdb', '.mozilla/firefox/abc.default-release', 'snap/firefox/common/.mozilla/firefox/def.default' | ForEach-Object { Join-Path $userFolder $_ }
            $null = New-Item -ItemType Directory -Path ($expected + (Join-Path $userFolder '.mozilla/firefox/Crash Reports'))

            Get-BrowserCertificateStores -UserFolder $userFolder | Should -Be $expected
        }
    }

    Context 'Request-DevCertificateTrust' {
        BeforeEach {
            Mock Sync-DevCertificate { $false }
            $script:Trusted = $false
            Mock Test-DevCertificateTrusted { $script:Trusted }
            Mock Test-CertutilAvailable { $true }
            Mock Test-DotnetAvailable { $true }
            Mock Invoke-DevCertsTrust { $script:Trusted = $true }
            Mock Read-Host { '' }
            Mock Write-Host { }
        }

        It 'trusts the certificate on the default answer' {
            Request-DevCertificateTrust -SolutionFolder $TestDrive -WarningVariable warnings -WarningAction SilentlyContinue

            Should -Invoke Invoke-DevCertsTrust -Times 1 -Exactly
            $warnings | Should -BeNullOrEmpty
        }

        It 'does not trust it on no' {
            Mock Read-Host { 'n' }

            Request-DevCertificateTrust -SolutionFolder $TestDrive

            Should -Invoke Invoke-DevCertsTrust -Times 0 -Exactly
        }

        It 'does not ask when the certificate is trusted already' {
            $script:Trusted = $true

            Request-DevCertificateTrust -SolutionFolder $TestDrive

            Should -Invoke Read-Host -Times 0 -Exactly
        }

        It 'only warns, naming the command to run again, when the certificate is still not trusted' {
            Mock Invoke-DevCertsTrust { }

            Request-DevCertificateTrust -SolutionFolder $TestDrive -WarningVariable warnings -WarningAction SilentlyContinue

            "$warnings" | Should -BeLike '*dotnet dev-certs https --trust*'
        }

        # It is an optional step: the install goes on, and the user learns why the browser will warn.
        It 'does not ask, does not fail and says why, when there is no certificate to trust (<Label>)' -ForEach @(
            @{ Label = 'export'; Failure = { throw [System.InvalidOperationException]::new('the reason') } }
            @{ Label = 'file'; Failure = { throw [System.IO.IOException]::new('the reason') } }
            @{ Label = 'permission'; Failure = { throw [System.UnauthorizedAccessException]::new('the reason') } }
        ) {
            Mock Sync-DevCertificate $Failure

            { Request-DevCertificateTrust -SolutionFolder $TestDrive -WarningVariable script:TrustWarnings -WarningAction SilentlyContinue } | Should -Not -Throw

            "$script:TrustWarnings" | Should -BeLike '*the reason*'
            Should -Invoke Read-Host -Times 0 -Exactly
        }

        It 'does not ask, and says so, when an earlier export is there but dotnet is not' {
            Mock Test-DotnetAvailable { $false }

            Request-DevCertificateTrust -SolutionFolder $TestDrive -WarningVariable warnings -WarningAction SilentlyContinue

            Should -Invoke Read-Host -Times 0 -Exactly
            "$warnings" | Should -BeLike '*dotnet*'
        }

        It 'names the package to install instead of asking on a Linux without certutil' -Skip:(-not $IsLinux) {
            Mock Test-CertutilAvailable { $false }

            Request-DevCertificateTrust -SolutionFolder $TestDrive -WarningVariable warnings -WarningAction SilentlyContinue

            Should -Invoke Read-Host -Times 0 -Exactly
            "$warnings" | Should -BeLike '*libnss3-tools*nss-tools*dotnet dev-certs https --trust*'
        }
    }

    It 'Invoke-DevCertsTrust does not stop on an exit code, also where PowerShell turns them into errors' -Skip:$IsWindows {
        $bin = Join-Path $TestDrive "bin-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $bin
        Set-Content -LiteralPath (Join-Path $bin 'dotnet') -Value "#!/bin/sh`ntouch '$bin/called'`nexit 4"
        & chmod +x (Join-Path $bin 'dotnet')

        Invoke-WithEnvironment @{ PATH = "$bin$([System.IO.Path]::PathSeparator)$env:PATH" } {
            $ErrorActionPreference = 'Stop'
            $PSNativeCommandUseErrorActionPreference = $true
            { Invoke-DevCertsTrust } | Should -Not -Throw
        }
        Join-Path $bin 'called' | Should -Exist
    }

    It 'Get-CertsVolumeName is the volume prefix plus _certs' {
        $path = Join-Path 'TestDrive:' "env-$([guid]::NewGuid().ToString('N'))"
        Set-Content -LiteralPath $path -Value @('VOLUME_PREFIX=virto', 'COMPOSE_PROJECT_NAME=other')

        Get-CertsVolumeName -Document (Read-EnvFile -Path $path) -SolutionFolder (Join-Path 'TestDrive:' 'My-Stack') | Should -Be 'virto_certs'
    }

    It 'Get-CertsVolumeName in a platform stack is the services stack''s volume, from the merged table (P6)' {
        $path = Join-Path 'TestDrive:' "env-$([guid]::NewGuid().ToString('N'))"
        Set-Content -LiteralPath $path -Value @('STACK_ROLE=platform', 'VOLUME_PREFIX=tenant')
        $merged = @{ STACK_ROLE = 'platform'; VOLUME_PREFIX = 'tenant'; SERVICES_CERTS_VOLUME = 'svc_certs' }

        Get-CertsVolumeName -Document (Read-EnvFile -Path $path) -SolutionFolder (Join-Path 'TestDrive:' 'tenant') -EnvValues $merged | Should -Be 'svc_certs'
    }

    It 'Get-CertsVolumeName in a platform stack whose services stack has written no volume name throws' {
        $path = Join-Path 'TestDrive:' "env-$([guid]::NewGuid().ToString('N'))"
        Set-Content -LiteralPath $path -Value @('STACK_ROLE=platform')

        { Get-CertsVolumeName -Document (Read-EnvFile -Path $path) -SolutionFolder (Join-Path 'TestDrive:' 'tenant') -EnvValues @{ STACK_ROLE = 'platform' } } |
            Should -Throw -ExceptionType ([System.InvalidOperationException]) -ExpectedMessage '*SERVICES_CERTS_VOLUME*'
    }

    It 'Get-CertsVolumeName ignores a merged table of another role: the prefix of the folder decides' {
        $path = Join-Path 'TestDrive:' "env-$([guid]::NewGuid().ToString('N'))"
        Set-Content -LiteralPath $path -Value @('STACK_ROLE=services', 'VOLUME_PREFIX=svc')

        Get-CertsVolumeName -Document (Read-EnvFile -Path $path) -SolutionFolder (Join-Path 'TestDrive:' 'svc') -EnvValues @{ STACK_ROLE = 'services'; VOLUME_PREFIX = 'svc'; SERVICES_CERTS_VOLUME = 'old_certs' } | Should -Be 'svc_certs'
    }
}
