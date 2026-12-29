# The development certificate of the HTTPS mode (SPEC §10): exported with `dotnet dev-certs`, delivered to the
# containers through the certificates volume (E10), and trusted on this machine only when the user says yes to the
# interactive installer (E5).

$script:DevCertificateFileName = 'localhost.pem'
$script:DevCertificateKeyFileName = 'localhost.key'

function Get-DevCertificateFolder {
    # <SolutionFolder>/backend/certs: the exported development certificate and its private key. The export stages beside
    # it, never in the shared temp folder; start copies it into the certificates volume (Copy-DevCertificateToVolume).
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$SolutionFolder
    )

    Join-Path (Join-Path $SolutionFolder 'backend') 'certs'
}

function Get-MissingDevCertificateFiles {
    # The files of an exported development certificate (localhost.pem, localhost.key) that <Directory> lacks.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Directory
    )

    $missing = $script:DevCertificateFileName, $script:DevCertificateKeyFileName |
        ForEach-Object { Join-Path $Directory $_ } |
        Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) }
    , [string[]]@($missing)
}

function Export-DevCertificate {
    # Exports the dotnet development certificate as <Destination>/localhost.pem + localhost.key (PEM, no password).
    # $false when dotnet is missing. Throws InvalidOperationException with dotnet's output when the export fails or
    # leaves either file out.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Destination
    )

    if (-not (Get-Command dotnet -CommandType Application -ErrorAction Ignore)) {
        return $false
    }
    $null = New-Item -ItemType Directory -Path $Destination -Force
    $exportPath = Join-Path $Destination $script:DevCertificateFileName
    $output = & dotnet dev-certs https --export-path $exportPath --format PEM --no-password 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw [System.InvalidOperationException]::new("'dotnet dev-certs https --export-path' failed with exit code ${LASTEXITCODE}: $(ConvertTo-NativeMessage $output 'no output')")
    }
    $missing = Get-MissingDevCertificateFiles $Destination
    if ($missing.Count -gt 0) {
        throw [System.InvalidOperationException]::new("'dotnet dev-certs https --export-path' succeeded but did not write $($missing -join ' and '): $(ConvertTo-NativeMessage $output 'no output')")
    }
    $true
}

function Copy-DevCertificateToVolume {
    # Copies the files of SourceDir into dev/ of the named certificates volume, through a short-lived container.
    # A named volume needs no Docker Desktop File Sharing, unlike a bind mount (E10). Throws when Docker fails.
    # The volume is created first, when missing, with the ownership labels Compose puts on its own volumes (R29):
    # otherwise Compose warns "was not created by Docker Compose" on every start and `down -v` skips the volume.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$VolumeName,
        [Parameter(Mandatory, Position = 1)][string]$SourceDir,
        [Parameter(Mandatory, Position = 2)][string]$ProjectName
    )

    # Docker's own output ("Successfully copied 3.15kB", an image pull) is captured, and shown only in a failure's message.
    $volumeOutput = & docker volume create --label "com.docker.compose.project=$ProjectName" --label 'com.docker.compose.volume=certs' $VolumeName 2>&1
    Assert-NativeSuccess "docker volume create for the volume '$VolumeName'" $volumeOutput

    # Capture first, check the exit code, then take the first line: `| Select-Object -First 1` stops the pipeline
    # before PowerShell updates $LASTEXITCODE, so the check would read the previous native command's code.
    $createOutput = & docker container create -v "${VolumeName}:/certs" alpine 2>&1
    $createExitCode = $LASTEXITCODE
    $containerId = (@($createOutput | Select-NativeStdout) | Select-Object -First 1)
    if ($createExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($containerId)) {
        throw [System.InvalidOperationException]::new("docker container create for the volume '$VolumeName' failed with exit code ${createExitCode}: $(ConvertTo-NativeMessage $createOutput 'no output')")
    }
    try {
        $sourcePath = (Resolve-Path -LiteralPath $SourceDir).ProviderPath
        $copyOutput = & docker cp "$sourcePath/." "${containerId}:/certs/dev/" 2>&1
        Assert-NativeSuccess "docker cp of '$SourceDir' into the volume '$VolumeName'" $copyOutput
    }
    finally {
        $null = & docker rm $containerId 2>&1
    }
}

function Get-DevCertificateFile {
    # The certificate in <Directory>/localhost.pem, or $null when that file or localhost.key is missing, or the
    # certificate cannot be read (a half or damaged export).
    [CmdletBinding()]
    [OutputType([System.Security.Cryptography.X509Certificates.X509Certificate2])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Directory
    )

    if ((Get-MissingDevCertificateFiles $Directory).Count -gt 0) {
        return $null
    }
    try {
        [System.Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem(
            [System.IO.File]::ReadAllText((Join-Path $Directory $script:DevCertificateFileName)))
    }
    catch [System.Security.Cryptography.CryptographicException] {
        $null
    }
}

# The staging folder of Sync-DevCertificate, under backend/: it holds the private key while start runs, and
# backend/.dockerignore keeps one that a killed start left behind out of the platform image's build context.
$script:DevCertificateStagingPrefix = '.dev-certificate-'

function Sync-DevCertificate {
    # Puts dotnet's current development certificate in <SolutionFolder>/backend/certs (Get-DevCertificateFolder); start
    # then copies that folder into the certificates volume (Copy-DevCertificateToVolume). It is exported into a staging
    # folder on every run and replaces the files only when its thumbprint differs, so a renewed certificate (expiry, or
    # dotnet dev-certs https --clean) reaches the stack, and a half export is never copied. Without dotnet, or when the
    # export fails, a usable earlier export is kept (with a warning for a failed export). Warns when the certificate in
    # use has expired. Returns $true when it replaced a usable certificate: running containers keep the old one until they
    # restart.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$SolutionFolder
    )

    $certsDirectory = Get-DevCertificateFolder -SolutionFolder $SolutionFolder
    $inUse = Get-DevCertificateFile $certsDirectory
    $changed = $false
    # Beside backend/certs, with its permissions: the private key never lands in the shared temp folder.
    $staging = Join-Path (Join-Path $SolutionFolder 'backend') "$script:DevCertificateStagingPrefix$([guid]::NewGuid().ToString('N'))"
    try {
        $exportError = $null
        $current = $null
        try {
            if (Export-DevCertificate -Destination $staging) {
                $current = Get-DevCertificateFile $staging
                if ($null -eq $current) {
                    $exportError = "'dotnet dev-certs https --export-path' wrote a certificate that cannot be read."
                }
            }
        }
        catch [System.InvalidOperationException] {
            if ($null -eq $inUse) {
                throw
            }
            $exportError = $_.Exception.Message
        }

        if ($current -and ($null -eq $inUse -or $inUse.Thumbprint -cne $current.Thumbprint)) {
            $null = New-Item -ItemType Directory -Path $certsDirectory -Force
            foreach ($fileName in $script:DevCertificateFileName, $script:DevCertificateKeyFileName) {
                Copy-Item -LiteralPath (Join-Path $staging $fileName) -Destination (Join-Path $certsDirectory $fileName) -Force
            }
            $changed = $null -ne $inUse
            $inUse = $current
        }
        elseif ($null -eq $inUse) {
            throw [System.InvalidOperationException]::new("The development certificate could not be exported into '$certsDirectory'. $exportError Install the .NET SDK, then run: dotnet dev-certs https --export-path '$(Join-Path $certsDirectory $script:DevCertificateFileName)' --format PEM --no-password")
        }
        elseif ($exportError) {
            Write-Warning "The current development certificate could not be exported, so the stack keeps the one in '$certsDirectory': $exportError"
        }
    }
    finally {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction Ignore
    }

    if ($inUse.NotAfter -lt [datetime]::Now) {
        Write-Warning "The development certificate expired on $($inUse.NotAfter.ToString('yyyy-MM-dd')). Renew it with: dotnet dev-certs https --clean, then dotnet dev-certs https --trust, and run start again."
    }
    $changed
}

function Test-CertificateChainTrusted {
    # True when the certificate's chain builds against the trusted roots: the system store, on Linux also the folders of
    # SSL_CERT_DIR (where dotnet dev-certs https --trust puts it). Revocation is not checked.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory, Position = 0)][System.Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)

    $chain = [System.Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $chain.Build($Certificate)
    }
    finally {
        $chain.Dispose()
    }
}

function Test-DevCertificateTrusted {
    # True when the development certificate the stack serves (backend/certs of the solution folder) is trusted.
    # `dotnet dev-certs https --check --trust` is not asked: it misses the Linux system store (FC §11) and says untrusted
    # for a certificate trusted there. On Linux, `dotnet dev-certs https --trust` gives it to the browsers at once, while the
    # chain needs SSL_CERT_DIR too: there a certificate that is in
    # every store of the browsers counts as trusted (its trust flags are not read).
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory, Position = 0)][string]$SolutionFolder)

    $certificate = Get-DevCertificateFile (Get-DevCertificateFolder -SolutionFolder $SolutionFolder)
    if ($null -eq $certificate) {
        return $false
    }
    if (Test-CertificateChainTrusted $certificate) {
        return $true
    }
    if (-not $IsLinux -or -not (Test-CertutilAvailable)) {
        return $false
    }
    # The name dotnet gives the certificate there. Its own file in ~/.aspnet proves nothing: it is written before the stores.
    $nickname = "aspnetcore-localhost-$($certificate.Thumbprint)"
    $stores = @(Get-BrowserCertificateStores)
    $without = @($stores | Where-Object {
            $listed = Invoke-NativeWithin certutil '-L', '-d', "sql:$_", '-n', $nickname
            $listed.Problem -or $listed.ExitCode -ne 0
        })
    $stores.Count -gt 0 -and $without.Count -eq 0
}

function Get-BrowserCertificateStores {
    # The certificate stores of the browsers that `dotnet dev-certs https --trust` writes on Linux, as far as they exist:
    # Chromium's, and one for each Firefox profile, each also of the snap package.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string]$UserFolder = [Environment]::GetFolderPath('UserProfile'))

    foreach ($store in '.pki/nssdb', 'snap/chromium/current/.pki/nssdb') {
        $path = Join-Path $UserFolder $store
        if (Test-Path -LiteralPath $path -PathType Container) { $path }
    }
    foreach ($folder in '.mozilla/firefox', 'snap/firefox/common/.mozilla/firefox') {
        Get-ChildItem -LiteralPath (Join-Path $UserFolder $folder) -Directory -ErrorAction Ignore |
            Where-Object { $_.Name -like '*.default' -or $_.Name -like '*.default-*' } |
            Sort-Object Name | ForEach-Object { $_.FullName }
    }
}

function Test-DotnetAvailable {
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [bool](Get-Command dotnet -CommandType Application -ErrorAction Ignore)
}

function Test-CertutilAvailable {
    # certutil writes the certificate stores of the browsers on Linux; dotnet dev-certs runs it.
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    [bool](Get-Command certutil -CommandType Application -ErrorAction Ignore)
}

function Invoke-DevCertsTrust {
    # Its exit code is not used: on Linux it is an error also when the browsers got the certificate and only SSL_CERT_DIR is
    # not set. The caller checks the result.
    [CmdletBinding()]
    [OutputType([void])]
    param()

    # Off for this call: with it, an exit code would end the installer.
    $PSNativeCommandUseErrorActionPreference = $false
    & dotnet dev-certs https --trust | Out-Host
}

function Request-DevCertificateTrust {
    # Asks the user of an interactive install whether to trust the development certificate, so that the browser opens the
    # stack without a warning (E5). Says nothing when it is trusted already. Never fails the install: without trust the
    # browser warns, and start prints the instructions.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory, Position = 0)][string]$SolutionFolder)

    try {
        $null = Sync-DevCertificate -SolutionFolder $SolutionFolder
    }
    catch [System.InvalidOperationException], [System.IO.IOException], [System.UnauthorizedAccessException] {
        # The build, which needs the certificate, exports it again.
        Write-Warning "There is no development certificate to trust yet, so the browser may warn about it: $($_.Exception.Message)"
        return
    }
    if (Test-DevCertificateTrusted -SolutionFolder $SolutionFolder) {
        return
    }
    if (-not (Test-DotnetAvailable)) {
        Write-Warning "The browser will warn about the development certificate. To trust it, install the .NET SDK ('dotnet' is not on PATH), then run: dotnet dev-certs https --trust"
        return
    }
    if ($IsLinux -and -not (Test-CertutilAvailable)) {
        Write-Warning 'The browser will warn about the development certificate. To trust it, install certutil (Ubuntu: sudo apt install libnss3-tools; Fedora: sudo dnf install nss-tools), then run: dotnet dev-certs https --trust'
        return
    }
    if (-not (Read-YesNo -Prompt 'Trust the development certificate, so that the browser opens the stack without a warning (dotnet dev-certs https --trust)?' -Default $true -NonInteractive $false)) {
        return
    }
    Invoke-DevCertsTrust
    if (Test-DevCertificateTrusted -SolutionFolder $SolutionFolder) {
        # On Linux dotnet has just printed an error for it, unless SSL_CERT_DIR is set already.
        $toolsNote = if ($IsLinux) { ' An error above is about curl and .NET, which also need SSL_CERT_DIR.' } else { '' }
        Write-Host "The browsers trust the development certificate. Restart the browser if it is open.$toolsNote" -ForegroundColor Green
    }
    else {
        Write-Warning 'The development certificate is still not trusted, so the browser will warn about it. To try again: dotnet dev-certs https --trust'
    }
}

function Get-TrustInstructions {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    @(
        'Browsers and tools warn about the development certificate until it is trusted. Pick a route:'
        '  1. dotnet dev-certs https --trust'
        '     Windows, macOS, and Linux with .NET 9 or later. On Linux the browsers need certutil installed first (Ubuntu: libnss3-tools, Fedora: nss-tools),'
        '     and curl and .NET need: export SSL_CERT_DIR="$HOME/.aspnet/dev-certs/trust:<OpenSSL certificate folder>"'
        '     (dotnet dev-certs https --trust --verbose prints the folder; Ubuntu: /usr/lib/ssl/certs)'
        '  2. Linux system store:'
        '     sudo cp backend/certs/localhost.pem /usr/local/share/ca-certificates/start-local-dev.crt'
        '     sudo update-ca-certificates'
    ) -join [Environment]::NewLine
}

function Get-CertsVolumeName {
    # The certificates volume of a solution folder, named as docker-compose/https.yml names it. A platform stack uses
    # the services stack's volume (shared-services P6): -EnvValues is the merged table (Get-StackEnvTable), whose
    # SERVICES_CERTS_VOLUME the services start wrote. Throws InvalidOperationException when that is empty: the services
    # stack has not started.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][psobject]$Document,
        [Parameter(Mandatory, Position = 1)][string]$SolutionFolder,
        [System.Collections.IDictionary]$EnvValues
    )

    if ($EnvValues -and (Get-StackRole -EnvValues $EnvValues) -ceq 'platform') {
        $volume = ([string]$EnvValues['SERVICES_CERTS_VOLUME']).Trim()
        if (-not $volume) {
            throw [System.InvalidOperationException]::new("SERVICES_CERTS_VOLUME is empty in the services stack's .env: the services stack has not been started. Run ./start.ps1 in its folder first.")
        }
        return $volume
    }
    "$(Get-VolumePrefix -Document $Document -SolutionFolder $SolutionFolder)_certs"
}
