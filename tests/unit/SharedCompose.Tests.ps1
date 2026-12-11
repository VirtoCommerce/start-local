BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    . "$PSScriptRoot/../support/TestHelpers.ps1"

    function script:New-SolutionFolder {
        $folder = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $folder
    }
}

Describe 'SharedCompose' -Tag 'Unit' {
    Context 'Get-PeerHostnames' {
        It 'splits on semicolons, trims, drops empty entries and lowercases' {
            $names = Get-PeerHostnames 'mgmt.dev.internal; ;Tenant.dev.internal'

            $names | Should -Be @('mgmt.dev.internal', 'tenant.dev.internal')
        }

        It 'gives an empty array for an empty value' -ForEach @(
            @{ Value = '' }
            @{ Value = ' ; ' }
        ) {
            $names = Get-PeerHostnames $Value

            @($names).Count | Should -Be 0
            , $names | Should -BeOfType ([string[]])
        }
    }

    Context 'New-PeersComposeYaml and Write-PeersComposeFile' {
        It 'writes one host-gateway line per name on the platform service' {
            $yaml = New-PeersComposeYaml -Hostnames 'mgmt.dev.internal', 'tenant.dev.internal'

            $yaml | Should -Match '(?m)^  vc-platform-web:$'
            $yaml | Should -Match '(?m)^    extra_hosts:$'
            ([regex]::Matches($yaml, '(?m)^      - "[^"]+:host-gateway"$')).Count | Should -Be 2
            $yaml | Should -Match '(?m)^      - "mgmt\.dev\.internal:host-gateway"$'
            $yaml | Should -Match '(?m)^      - "tenant\.dev\.internal:host-gateway"$'
            $yaml | Should -Not -Match "`r"
        }

        It 'writes the file into the solution folder without a BOM' {
            $folder = New-SolutionFolder

            Write-PeersComposeFile -SolutionFolder $folder -Hostnames 'mgmt.dev.internal'

            $path = Join-Path $folder 'docker-compose/platform-peers.yml'
            $path | Should -Exist
            [System.IO.File]::ReadAllBytes($path)[0] | Should -Not -Be 0xEF
            Get-Content -LiteralPath $path -Raw | Should -Be (New-PeersComposeYaml -Hostnames 'mgmt.dev.internal')
        }

        It 'deletes the file when no name is listed, and accepts a missing file' {
            $folder = New-SolutionFolder
            $path = Join-Path $folder 'docker-compose/platform-peers.yml'
            $null = New-Item -ItemType File -Path $path -Force -Value 'services: {}'

            Write-PeersComposeFile -SolutionFolder $folder -Hostnames @()
            $path | Should -Not -Exist

            { Write-PeersComposeFile -SolutionFolder $folder -Hostnames @() } | Should -Not -Throw
        }
    }

    Context 'Get-ExtraCaMountPlan' {
        It 'numbers the entries and keeps the leaf name in the target' {
            $plan = Get-ExtraCaMountPlan -Value '/ca/root.crt; ;/other/root.crt' -BaseDirectory '/solution'

            $plan.Count | Should -Be 2
            $plan[0].Source | Should -BeExactly '/ca/root.crt'
            $plan[0].Target | Should -BeExactly '/usr/local/share/start-local-ca/1-root.crt'
            $plan[1].Source | Should -BeExactly '/other/root.crt'
            $plan[1].Target | Should -BeExactly '/usr/local/share/start-local-ca/2-root.crt'
        }

        It 'resolves a relative path against the base directory' {
            $base = Join-Path $TestDrive 'solution'

            $plan = Get-ExtraCaMountPlan -Value '../certs/local-ca.pem;ca.crt' -BaseDirectory $base

            $plan[0].Source | Should -BeExactly (Join-Path $TestDrive 'certs/local-ca.pem')
            $plan[1].Source | Should -BeExactly (Join-Path $base 'ca.crt')
            [System.IO.Path]::IsPathRooted($plan[0].Source) | Should -BeTrue
            $plan[0].Target | Should -BeExactly '/usr/local/share/start-local-ca/1-local-ca.pem'
        }

        It 'takes the leaf of a Windows path' {
            $plan = Get-ExtraCaMountPlan -Value 'C:\ca\root.crt' -BaseDirectory '/solution'

            $plan[0].Source | Should -BeExactly 'C:\ca\root.crt'
            $plan[0].Target | Should -BeExactly '/usr/local/share/start-local-ca/1-root.crt'
        }

        It 'gives an empty plan for an empty value' {
            $plan = Get-ExtraCaMountPlan -Value ' ' -BaseDirectory '/solution'

            @($plan).Count | Should -Be 0
            , $plan | Should -BeOfType ([pscustomobject[]])
        }
    }

    Context 'New-ExtraCaComposeYaml and Write-ExtraCaComposeFile' {
        BeforeAll {
            $script:plan = @([pscustomobject]@{ Source = '/ca/root.crt'; Target = '/usr/local/share/start-local-ca/1-root.crt' })
        }

        It 'mounts each file read-only and names the extra folder next to the system roots' {
            $yaml = New-ExtraCaComposeYaml -MountPlan $script:plan -WithElasticsearchCa $false

            $yaml | Should -Match '(?m)^  vc-platform-web:$'
            $yaml | Should -Match '(?m)^      - type: bind$'
            $yaml | Should -Match '(?m)^        source: "/ca/root\.crt"$'
            $yaml | Should -Match '(?m)^        target: "/usr/local/share/start-local-ca/1-root\.crt"$'
            $yaml | Should -Match '(?m)^        read_only: true$'
            $yaml | Should -Match '(?m)^      - "SSL_CERT_DIR=/etc/ssl/certs:/usr/local/share/start-local-ca"$'
            $yaml | Should -Not -Match "`r"
        }

        It 'joins SSL_CERT_DIR with /certs/ca only with -WithElasticsearchCa' {
            $yaml = New-ExtraCaComposeYaml -MountPlan $script:plan -WithElasticsearchCa $true

            $yaml | Should -Match '(?m)^      - "SSL_CERT_DIR=/etc/ssl/certs:/certs/ca:/usr/local/share/start-local-ca"$'
        }

        It 'writes a dollar sign of a path as $$ (Compose interpolates it)' {
            $dollarPlan = @([pscustomobject]@{ Source = '/ca/$HOME/root.crt'; Target = '/usr/local/share/start-local-ca/1-root.crt' })

            $yaml = New-ExtraCaComposeYaml -MountPlan $dollarPlan -WithElasticsearchCa $false

            $yaml | Should -Match ([regex]::Escape('source: "/ca/$$HOME/root.crt"'))
        }

        It 'writes the file into the solution folder without a BOM' {
            $folder = New-SolutionFolder

            Write-ExtraCaComposeFile -SolutionFolder $folder -MountPlan $script:plan -WithElasticsearchCa $true

            $path = Join-Path $folder 'docker-compose/platform-extra-ca.yml'
            $path | Should -Exist
            [System.IO.File]::ReadAllBytes($path)[0] | Should -Not -Be 0xEF
            Get-Content -LiteralPath $path -Raw | Should -Be (New-ExtraCaComposeYaml -MountPlan $script:plan -WithElasticsearchCa $true)
        }

        It 'deletes the file when the plan is empty, and accepts a missing file' {
            $folder = New-SolutionFolder
            $path = Join-Path $folder 'docker-compose/platform-extra-ca.yml'
            $null = New-Item -ItemType File -Path $path -Force -Value 'services: {}'

            Write-ExtraCaComposeFile -SolutionFolder $folder -MountPlan @() -WithElasticsearchCa $true
            $path | Should -Not -Exist

            { Write-ExtraCaComposeFile -SolutionFolder $folder -MountPlan @() -WithElasticsearchCa $true } | Should -Not -Throw
        }
    }

    Context 'Write-GeneratedComposeFile' {
        It 'writes UTF-8 without a BOM and creates the folder' {
            $folder = New-SolutionFolder

            Write-GeneratedComposeFile $folder 'docker-compose/generated.yml' "services: {}`n"

            $path = Join-Path $folder 'docker-compose/generated.yml'
            [System.IO.File]::ReadAllText($path) | Should -BeExactly "services: {}`n"
            ([System.IO.File]::ReadAllBytes($path))[0] | Should -Be ([byte][char]'s')
        }

        It 'deletes the file for null or empty content, and accepts a missing file' {
            $folder = New-SolutionFolder
            $path = Join-Path $folder 'docker-compose/generated.yml'
            $null = New-Item -ItemType File -Path $path -Force -Value 'services: {}'

            Write-GeneratedComposeFile $folder 'docker-compose/generated.yml' $null
            $path | Should -Not -Exist

            { Write-GeneratedComposeFile $folder 'docker-compose/generated.yml' '' } | Should -Not -Throw
        }
    }
}
