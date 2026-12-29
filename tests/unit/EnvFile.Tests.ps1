BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    $script:FixtureFolder = Join-Path $PSScriptRoot '../fixtures/env'
    $script:ExampleText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../.env.example') -Raw
}

Describe 'EnvFile' -Tag 'Unit' {
    It 'round-trips .env.example byte for byte' {
        ConvertTo-EnvText (ConvertFrom-EnvText $script:ExampleText) | Should -BeExactly $script:ExampleText
    }

    It 'round-trips CRLF and keeps the BOM (<Name>)' -TestCases @(
        @{ Name = 'layout1-edited-crlf.env' }
        @{ Name = 'bom.env' }
    ) {
        $source = Join-Path $script:FixtureFolder $Name
        $copy = Join-Path $TestDrive $Name
        Write-EnvFile -Document (Read-EnvFile -Path $source) -Path $copy
        [System.IO.File]::ReadAllBytes($copy) | Should -Be ([System.IO.File]::ReadAllBytes($source))
    }

    It 'reads and writes through a PSDrive path and a path relative to the current location' {
        Set-Content -LiteralPath (Join-Path $TestDrive 'a.env') -Value "A=1`n"
        (Get-EnvValue (Read-EnvFile -Path 'TestDrive:/a.env') 'A') | Should -BeExactly '1'
        Push-Location $TestDrive
        try {
            $document = Read-EnvFile -Path 'a.env'
            Set-EnvValue $document 'A' '2'
            Write-EnvFile -Document $document -Path 'b.env'
        }
        finally {
            Pop-Location
        }
        (Get-EnvValue (Read-EnvFile -Path (Join-Path $TestDrive 'b.env')) 'A') | Should -BeExactly '2'
    }

    It 'reads the BOM and CRLF into the document' {
        $document = Read-EnvFile -Path (Join-Path $script:FixtureFolder 'bom.env')
        $document.Bom | Should -BeTrue
        $document.Eol | Should -BeExactly "`r`n"
        (Get-EnvValue $document 'COMPOSE_PROJECT_NAME') | Should -BeExactly 'virto'
        (Get-EnvValue $document 'BIND_ADDRESS') | Should -BeExactly '127.0.0.1'
        (Get-EnvValue $document 'PLATFORM_PORT') | Should -BeExactly '8090'
    }

    It 'strips inline comments from unquoted values' {
        $document = ConvertFrom-EnvText "COMPOSE_PATH_SEPARATOR=;`n# note`nBIND_ADDRESS=127.0.0.1 # loopback`nCOMPOSE_FILE=`n"
        $table = Get-EnvTable $document
        $table['COMPOSE_PATH_SEPARATOR'] | Should -BeExactly ';'
        $table['BIND_ADDRESS'] | Should -BeExactly '127.0.0.1'
        $table['COMPOSE_FILE'] | Should -BeExactly ''
        $table = Get-EnvTable (ConvertFrom-EnvText $script:ExampleText)
        $table['COMPOSE_PATH_SEPARATOR'] | Should -BeExactly ';'
        $table['COMPOSE_FILE'] | Should -BeExactly ''
    }

    # Docker Compose 5.x values (docker compose config, checked on 5.6.1 and 5.7.0), so the scripts and Compose read the same .env.
    It 'reads unquoted values like Docker Compose: <Line>' -TestCases @(
        @{ Line = 'A=   # c1'; Expected = '# c1' }
        @{ Line = 'B=val # c2'; Expected = 'val' }
        @{ Line = 'C=val# c3'; Expected = 'val# c3' }
        @{ Line = 'D=#c4'; Expected = '#c4' }
        @{ Line = 'E="q v" # c5'; Expected = 'q v' }
        @{ Line = 'F='; Expected = '' }
        @{ Line = 'G=  spaced  '; Expected = 'spaced' }
        @{ Line = "H=val`t# tab"; Expected = "val`t# tab" }
        @{ Line = 'I=   #x #y'; Expected = '#x' }
        @{ Line = 'J=# a # b'; Expected = '# a' }
        @{ Line = 'K=#a #b #c'; Expected = '#a' }
        @{ Line = 'L=val # a # b'; Expected = 'val' }
        @{ Line = "M=val`t #c"; Expected = 'val' }
        @{ Line = "N=#a`t#b"; Expected = "#a`t#b" }
    ) {
        $document = ConvertFrom-EnvText "$Line`n"
        (Get-EnvTable $document).Values | Select-Object -First 1 | Should -BeExactly $Expected
        ConvertTo-EnvText $document | Should -BeExactly "$Line`n"
    }

    It 'reads quoted values and the export prefix' {
        $document = ConvertFrom-EnvText "export A='x # y' # c`nB=`"p q`"`nC=  spaced  `n"
        (Get-EnvValue $document 'A') | Should -BeExactly 'x # y'
        (Get-EnvValue $document 'B') | Should -BeExactly 'p q'
        (Get-EnvValue $document 'C') | Should -BeExactly 'spaced'
        ConvertTo-EnvText $document | Should -BeExactly "export A='x # y' # c`nB=`"p q`"`nC=  spaced  `n"
    }

    It 'returns the default only for an absent key' {
        $document = ConvertFrom-EnvText "A=`n"
        (Get-EnvValue $document 'A' 'fallback') | Should -BeExactly ''
        (Get-EnvValue $document 'B' 'fallback') | Should -BeExactly 'fallback'
        (Get-EnvValue $document 'B') | Should -BeNullOrEmpty
    }

    It 'Set-EnvValue moves an inline comment onto its own line above the key' {
        $document = ConvertFrom-EnvText "A=1`nB=old   # why it is here`nC=3`n"
        Set-EnvValue $document 'B' 'new'
        ConvertTo-EnvText $document | Should -BeExactly "A=1`n# why it is here`nB=new`nC=3`n"
        (Get-EnvValue $document 'B') | Should -BeExactly 'new'
    }

    It 'Set-EnvValue moves the comment of an empty quoted value too' {
        $document = ConvertFrom-EnvText "B=`"`" # why`n"
        Set-EnvValue $document 'B' 'x'
        ConvertTo-EnvText $document | Should -BeExactly "# why`nB=x`n"
    }

    It 'Set-EnvValue on a quoted value rewrites it unquoted and moves the comment' {
        $document = ConvertFrom-EnvText "A='old' # note`n"
        Set-EnvValue $document 'A' 'new'
        ConvertTo-EnvText $document | Should -BeExactly "# note`nA=new`n"
    }

    It 'Set-EnvValue leaves every other line byte for byte' {
        $document = ConvertFrom-EnvText $script:ExampleText
        Set-EnvValue $document 'BIND_ADDRESS' '0.0.0.0'
        $expected = $script:ExampleText -replace '(?m)^BIND_ADDRESS=127\.0\.0\.1$', 'BIND_ADDRESS=0.0.0.0'
        $expected | Should -Not -BeExactly $script:ExampleText
        ConvertTo-EnvText $document | Should -BeExactly $expected
    }

    It '.env.example has no inline comments (Compose reads "KEY=   # c" as the value "# c")' {
        ($script:ExampleText -split "`n") | Where-Object { $_ -match '^[A-Za-z_][A-Za-z0-9_]*=.*\s#' } | Should -BeNullOrEmpty
    }

    It 'Set-EnvValue appends a missing key as the last line' {
        $document = Read-EnvFile -Path (Join-Path $script:FixtureFolder 'layout1-postgres.env')
        Set-EnvValue $document 'NEW_KEY' 'v1'
        $text = ConvertTo-EnvText $document
        $text | Should -BeExactly ((Get-Content -LiteralPath (Join-Path $script:FixtureFolder 'layout1-postgres.env') -Raw) + "NEW_KEY=v1`n")
    }

    It 'Set-EnvValue appends to a file without a final newline' {
        $document = ConvertFrom-EnvText 'A=1'
        Set-EnvValue $document 'B' '2'
        ConvertTo-EnvText $document | Should -BeExactly "A=1`nB=2"
    }

    It 'Set-EnvValue rejects values it cannot round-trip (<Label>)' -TestCases @(
        @{ Label = 'dollar'; Value = 'a$b' }
        @{ Label = 'hash'; Value = 'a #b' }
        @{ Label = 'double quote'; Value = '"q"' }
        @{ Label = 'single quote'; Value = "a'b" }
        @{ Label = 'newline'; Value = "a`nb" }
    ) {
        $document = ConvertFrom-EnvText "DB_PASSWORD=old`n"
        { Set-EnvValue $document 'DB_PASSWORD' $Value } |
            Should -Throw -ExceptionType ([System.ArgumentException]) -ExpectedMessage '*DB_PASSWORD*'
        (Get-EnvValue $document 'DB_PASSWORD') | Should -BeExactly 'old'
    }

    It 'Remove-EnvKey removes every occurrence and reports whether it did' {
        $document = ConvertFrom-EnvText "A=1`nB=2`nA=3`n"
        Remove-EnvKey $document 'A' | Should -BeTrue
        Remove-EnvKey $document 'A' | Should -BeFalse
        ConvertTo-EnvText $document | Should -BeExactly "B=2`n"
    }

    It 'Add-MissingEnvKeys -ExcludeKeys adds no excluded key and reports only the others' {
        $template = ConvertFrom-EnvText "A=1`nB=2`nC=3`nD=4`n"
        $document = ConvertFrom-EnvText "A=x`n"

        $added = Add-MissingEnvKeys $document $template -ExcludeKeys 'B', 'C'

        $added | Should -Be @('D')
        ConvertTo-EnvText $document | Should -BeExactly "A=x`nD=4`n"
    }

    It 'Add-MissingEnvKeys -ExcludeKeys puts a key that follows an excluded one after the last present key, not on top' {
        # D follows the excluded C, which is absent: C must not be D's anchor, or D would land above A.
        $template = ConvertFrom-EnvText "A=1`nB=2`nC=3`nD=4`n"
        $document = ConvertFrom-EnvText "A=x`nB=y`n"

        $added = Add-MissingEnvKeys $document $template -ExcludeKeys 'C'

        $added | Should -Be @('D')
        ConvertTo-EnvText $document | Should -BeExactly "A=x`nB=y`nD=4`n"
    }

    It 'Add-MissingEnvKeys -ExcludeKeys leaves an excluded key the document holds as it is' {
        $template = ConvertFrom-EnvText "A=1`nB=2`n"
        $document = ConvertFrom-EnvText "B=mine`n"

        $added = Add-MissingEnvKeys $document $template -ExcludeKeys 'B'

        $added | Should -Be @('A')
        ConvertTo-EnvText $document | Should -BeExactly "A=1`nB=mine`n"
    }

    It '.env.example has the shared-services keys, each with a comment on its own line' {
        foreach ($key in 'STACK_ROLE', 'SERVICES_FOLDER', 'PLATFORM_HOSTNAME', 'PEER_PLATFORMS_FROM_SOURCE', 'DB_NAME', 'SEARCH_SCOPE', 'REDIS_CHANNEL', 'REDIS_DATABASE', 'EXTRA_CA_CERTS') {
            $lines = $script:ExampleText -split "\r?\n"
            $index = [array]::FindIndex($lines, [Predicate[string]] { param($line) $line -ceq "$key=" })
            $index | Should -BeGreaterThan 0 -Because "$key= is a line of .env.example"
            $lines[$index - 1] | Should -Match '^# \S' -Because "$key has a comment on the line above"
        }
    }

    It '.env.example does not hold the two keys the services start writes (P5)' {
        $script:ExampleText | Should -Not -Match '(?m)^SERVICES_(NETWORK_NAME|CERTS_VOLUME)='
    }

    Context 'the arrangement of .env' {
        BeforeAll {
            $script:Example = ConvertFrom-EnvText $script:ExampleText

            # The keys of a text in order, with '#' before the title of a group.
            function script:Get-EnvOutline {
                param([string]$Text)
                foreach ($line in $Text -split "\r?\n") {
                    if ($line -match '^# --- (.+) ---$') { "#$($Matches[1])" } elseif ($line -match '^([A-Z_]+)=') { $Matches[1] }
                }
            }
        }

        It 'every group of .env.example has the parts in the order of COMPOSE_FILE' {
            # The part a key belongs to; a key of no part (BIND_ADDRESS, RELEASE_CHANNEL) comes in no fixed place.
            $order = '^(DB_|PGSQL_|MYSQL_|MSSQL_)', '^(PLATFORM_(SOURCE|PORT)|ADMIN_|EXTRA_CA)', '^(ES_|ELASTIC_|SEARCH_|STACK_VERSION)', '^KIBANA_', '^REDIS_', '^MAILPIT_', '^FRONTEND_'
            $previous = -1
            foreach ($item in Get-EnvOutline $script:ExampleText) {
                if ($item[0] -eq '#') { $previous = -1; continue }
                $part = 0..($order.Count - 1) | Where-Object { $item -cmatch $order[$_] }
                if ($null -eq $part) { continue }
                $part | Should -BeGreaterOrEqual $previous -Because "$item is out of order in its group"
                $previous = $part
            }
        }

        It 'every key of .env.example is in a group' {
            (Get-EnvOutline $script:ExampleText)[0] | Should -BeLike '#*'
        }

        It 'Format-EnvDocument gives a 1.x file the groups and comments of the template, and keeps its values' {
            $document = Read-EnvFile -Path (Join-Path $script:FixtureFolder 'layout1-postgres.env')
            $before = Get-EnvTable $document

            Format-EnvDocument $document $script:Example

            $text = ConvertTo-EnvText $document
            $outline = @(Get-EnvOutline $text)
            # DB_PROVIDER is no key of the template: it goes to the user's keys at the end.
            @($outline | Where-Object { $_ -notin '#Your own keys', 'DB_PROVIDER' -and $_ -notlike 'ES_CLUSTER_NAME' -and $_ -notlike 'ES_LICENSE' }) | Should -Be @(Get-EnvOutline $script:ExampleText)
            $after = Get-EnvTable $document
            foreach ($key in $before.Keys) { $after[$key] | Should -BeExactly $before[$key] -Because $key }
            $text | Should -Match '# the database name; empty: VirtoCommerce3'
            $text | Should -Not -Match '(?m)^# (PostgreSQL|MySQL|SQL Server|Shared)$'
        }

        It 'keeps the user''s keys, comments and lines as written, a comment with the key below it' {
            $document = ConvertFrom-EnvText "# mine: the port of the office proxy`nexport ES_PORT='9201'`nFOO=1 # why`n`n# a note about nothing`n`n# for foo`nBAR=`"x y`"`n"

            Format-EnvDocument $document $script:Example

            $text = ConvertTo-EnvText $document
            $text | Should -Match "(?m)^# mine: the port of the office proxy\nexport ES_PORT='9201'\nKIBANA_PORT="
            $text | Should -Match "(?s)# --- Your own keys ---\nFOO=1 # why\n# for foo\nBAR=`"x y`"\n\n# a note about nothing\n$"
        }

        It 'changes nothing the second time' {
            $document = ConvertFrom-EnvText "# mine`nES_PORT=9201`nFOO=1`n# a note`n`n# for bar`nBAR=2`n"
            Format-EnvDocument $document $script:Example
            $once = ConvertTo-EnvText $document

            $again = ConvertFrom-EnvText $once
            Format-EnvDocument $again $script:Example

            ConvertTo-EnvText $again | Should -BeExactly $once
            $untouched = ConvertFrom-EnvText $script:ExampleText
            Format-EnvDocument $untouched $script:Example
            ConvertTo-EnvText $untouched | Should -BeExactly $script:ExampleText
        }

        It 'leaves out the excluded keys with their comments, and a group that has none left' {
            $document = ConvertFrom-EnvText "STACK_ROLE=platform`n"

            Format-EnvDocument $document $script:Example -ExcludeKeys 'DB_PASSWORD', 'ELASTIC_PASSWORD', 'KIBANA_PASSWORD', 'REDIS_PASSWORD', 'STACK_VERSION'

            $text = ConvertTo-EnvText $document
            $text | Should -Not -Match 'Service passwords'
            $text | Should -Not -Match 'PASSWORD=.*\n(?=[^#]*_PASSWORD)'
            $text | Should -Not -Match '(?m)^# Elasticsearch and Kibana$'
        }

        It 'keeps the order of a file whose values refer to keys above them, when the arrangement would change a value or make it unreadable (<Reference>)' -ForEach @(
            @{ Reference = '$MY_PORT' }, @{ Reference = '${MY_PORT:?set MY_PORT}' }
        ) {
            # MY_PORT is no key of the template, so it would go to the last group, below PLATFORM_PORT, and be empty there.
            $document = ConvertFrom-EnvText "MY_PORT=8100`nPLATFORM_PORT=$Reference`n"

            Format-EnvDocument $document $script:Example

            (Get-EnvValue $document 'PLATFORM_PORT') | Should -BeExactly '8100'
            (Get-EnvValue $document 'ES_PORT') | Should -BeExactly '9200' -Because 'the missing keys are added all the same'
        }

        # Compose tells them apart, and a compose file of the user's own may read either.
        It 'keeps keys that differ only in case, each with its value' {
            $document = ConvertFrom-EnvText "sl_url=http://a`nSL_URL=http://b`nLOWER=`$sl_url`n"

            Format-EnvDocument $document $script:Example

            (Get-EnvValue $document 'sl_url') | Should -BeExactly 'http://a'
            (Get-EnvValue $document 'SL_URL') | Should -BeExactly 'http://b'
            (Get-EnvValue $document 'LOWER') | Should -BeExactly 'http://a'
            Set-EnvValue $document 'SL_URL' 'http://c'
            (Get-EnvValue $document 'sl_url') | Should -BeExactly 'http://a'
            Remove-EnvKey $document 'SL_URL' | Should -BeTrue
            (Get-EnvValue $document 'sl_url') | Should -BeExactly 'http://a'

            $document = ConvertFrom-EnvText "es_port=1`n"
            $null = Add-MissingEnvKeys $document $script:Example
            (Get-EnvValue $document 'ES_PORT') | Should -BeExactly '9200' -Because 'the user''s es_port is another key'
            (Get-EnvValue $document 'es_port') | Should -BeExactly '1'
        }

        # PowerShell reads $table.Count as the entry of that name.
        It 'takes a key with the name of a dictionary property: <Key>' -ForEach @(@{ Key = 'Count' }, @{ Key = 'Keys' }, @{ Key = 'Values' }, @{ Key = 'COUNT' }) {
            $document = ConvertFrom-EnvText "$Key=5`nES_PORT=9201`n"

            Format-EnvDocument $document $script:Example

            ConvertTo-EnvText $document | Should -Match "(?s)# --- Your own keys ---\n$Key=5\n$"
            (Get-EnvValue $document 'ES_PORT') | Should -BeExactly '9201'
        }

        It 'keeps a title of the user''s own as a comment, and the comments above the first of two lines with one key' {
            $document = ConvertFrom-EnvText "# --- My ports ---`nMY_PORT=1`n# mine: office proxy`nES_PORT=9201`nES_PORT=9202`n"

            Format-EnvDocument $document $script:Example

            $text = ConvertTo-EnvText $document
            $text | Should -Match '(?m)^# mine: office proxy\nES_PORT=9202$'
            $text | Should -Not -Match 'ES_PORT=9201'
            $text | Should -Match '(?m)^# --- Your own keys ---\n# --- My ports ---\nMY_PORT=1$'
        }

        It 'keeps CRLF line ends' {
            $document = ConvertFrom-EnvText "FOO=1`r`n"
            Format-EnvDocument $document $script:Example
            (ConvertTo-EnvText $document) -replace "`r`n", '' | Should -Not -Match "`n"
        }

        It 'puts a key that only the scripts write beside its neighbour, not at the end: <Key>' -ForEach @(
            @{ Key = 'COMPOSE_PROJECT_NAME'; After = 'VOLUME_PREFIX' }
            @{ Key = 'SERVICES_NETWORK_NAME'; After = 'SERVICES_FOLDER' }
        ) {
            $document = ConvertFrom-EnvText ($script:ExampleText + "FOO=1`n")

            Set-EnvValue $document $Key 'x'
            $keys = @((Get-EnvTable $document).Keys)
            $keys.IndexOf($Key) | Should -Be ($keys.IndexOf($After) + 1)

            Format-EnvDocument $document $script:Example
            $keys = @((Get-EnvTable $document).Keys)
            $keys.IndexOf($Key) | Should -Be ($keys.IndexOf($After) + 1)
        }
    }

    It 'Add-MissingEnvKeys adds only absent keys after their template neighbour' {
        $document = Read-EnvFile -Path (Join-Path $script:FixtureFolder 'layout1-postgres.env')
        $template = ConvertFrom-EnvText $script:ExampleText
        $added = Add-MissingEnvKeys $document $template
        $added | Should -Contain 'START_LOCAL_LAYOUT'
        $added | Should -Contain 'BIND_ADDRESS'
        $added | Should -Not -Contain 'DB_PASSWORD'
        (Get-EnvValue $document 'DB_PASSWORD') | Should -BeExactly 'pgPass1'
        (Get-EnvValue $document 'PLATFORM_PORT') | Should -BeExactly '8090'
        $keys = @((Get-EnvTable $document).Keys)
        $keys.IndexOf('SEARCH_PROVIDER') | Should -Be ($keys.IndexOf('EXTRA_CA_CERTS') + 1)
        $keys.IndexOf('BIND_ADDRESS') | Should -Be ($keys.IndexOf('SKIP_PLATFORM') + 1)
        (Add-MissingEnvKeys $document $template) | Should -BeNullOrEmpty
        $addedLines = (ConvertTo-EnvText $document) -split "`r?`n" | Where-Object { $_ -match '^([A-Za-z_][A-Za-z0-9_]*)=' -and $added -contains $Matches[1] }
        $addedLines | Should -HaveCount $added.Count
        ($addedLines | Where-Object { $_ -match '^[A-Za-z_][A-Za-z0-9_]*=\s*#' }) | Should -BeNullOrEmpty
    }

    It 'Update-EnvSecrets fills empty secrets and never rotates' {
        $document = ConvertFrom-EnvText $script:ExampleText
        $script:Counter = 0
        $generator = { 'secret' + (++$script:Counter) }
        $first = Update-EnvSecrets $document $script:SecretKeys $generator
        $first | Should -HaveCount 4
        $before = ConvertTo-EnvText $document
        $second = Update-EnvSecrets $document $script:SecretKeys $generator
        $second | Should -HaveCount 0
        ConvertTo-EnvText $document | Should -BeExactly $before
        (Get-EnvValue $document 'DB_PASSWORD') | Should -BeExactly 'secret1'
    }

    It 'Update-EnvSecrets adds a secret key the file lacks' {
        $document = ConvertFrom-EnvText "DB_PASSWORD=keep`n"
        Update-EnvSecrets $document @('DB_PASSWORD', 'REDIS_PASSWORD') { 'gen' } | Should -Be @('REDIS_PASSWORD')
        (Get-EnvValue $document 'DB_PASSWORD') | Should -BeExactly 'keep'
        (Get-EnvValue $document 'REDIS_PASSWORD') | Should -BeExactly 'gen'
    }

    It 'New-RandomPassword returns 16 alphanumerics' {
        New-RandomPassword | Should -Match '^[A-Za-z0-9]{16}$'
    }

    It 'New-RandomPassword always has a lowercase letter, an uppercase letter and a digit' {
        # The platform requires upper and lower case; SQL Server requires 3 of 4 character classes.
        # Without the guarantee about 6% of 16-character draws miss a class, so 2000 draws catch a regression.
        $weak = 1..2000 | ForEach-Object { New-RandomPassword } |
            Where-Object { $_ -cnotmatch '[a-z]' -or $_ -cnotmatch '[A-Z]' -or $_ -notmatch '[0-9]' }
        $weak | Should -BeNullOrEmpty
    }
}
