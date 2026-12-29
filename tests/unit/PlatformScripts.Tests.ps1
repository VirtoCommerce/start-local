# check-installed-modules.ps1 runs directly, offline, with recorded platform replies. It takes the admin token start.ps1
# signed in with: one sign-in per run, as Identity locks admin after 5 failed ones. It ends with `exit`, so each test reads
# $LASTEXITCODE and the host output (6>&1).
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    $script:CheckModulesScript = Join-Path $PSScriptRoot '../../scripts/check-installed-modules.ps1'

    function script:ConvertTo-SystemInfoReply {
        # A recorded GET /api/platform/diagnostics/systeminfo reply: the installed modules, as the platform serializes them.
        param([string[]]$ModuleIds)
        $entries = foreach ($moduleId in $ModuleIds) { [ordered]@{ id = $moduleId; version = '3.800.0'; isInstalled = $true; validationErrors = [string[]]@() } }
        ConvertTo-Json -InputObject ([ordered]@{ platformVersion = '3.1076.13'; installedModules = @($entries) }) -Depth 4
    }

    function script:ConvertTo-ErrorsReply {
        # A recorded GET /api/platform/diagnostics/errors reply: the installed modules that failed to load.
        param([hashtable[]]$Failed)
        $entries = foreach ($module in $Failed) { [ordered]@{ id = $module.Id; version = '3.800.0'; isInstalled = $true; validationErrors = [string[]]@($module.Errors) } }
        ConvertTo-Json -InputObject @($entries) -Depth 4
    }
}

# The check reads the platform's diagnostics, which list only what is installed: the modules list (/api/platform/modules)
# also loads the external modules catalog, so it fails offline or behind a TLS-intercepting proxy.
Describe 'check-installed-modules.ps1' -Tag 'Unit' {
    # Globals: the mock bodies run in the scope of the script under test, where this file's $script: variables are unset.
    AfterAll {
        Remove-Variable -Name CheckModulesSystemInfo, CheckModulesErrors, CheckModulesFailingEndpoint -Scope Global -ErrorAction Ignore
    }

    BeforeEach {
        Mock Watch-Url-Up { $true }
        Mock Start-Sleep { }
        $global:CheckModulesSystemInfo = ConvertTo-SystemInfoReply 'VirtoCommerce.Core', 'VirtoCommerce.Catalog'
        $global:CheckModulesErrors = ConvertTo-ErrorsReply @()
        Mock Invoke-PlatformApi { $global:CheckModulesSystemInfo | ConvertFrom-Json } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/systeminfo' }
        Mock Invoke-PlatformApi { , ($global:CheckModulesErrors | ConvertFrom-Json) } -ParameterFilter { "$Uri" -like '*/api/platform/diagnostics/errors' }
        $global:LASTEXITCODE = 0
    }

    It 'exits 1 naming the URL when a diagnostics request fails (<Endpoint>)' -ForEach @(
        @{ Endpoint = 'systeminfo' }, @{ Endpoint = 'errors' }
    ) {
        $global:CheckModulesFailingEndpoint = $Endpoint
        Mock Invoke-PlatformApi { throw 'Response status code does not indicate success: 500 (Internal Server Error).' } -ParameterFilter { "$Uri" -like "*/api/platform/diagnostics/$global:CheckModulesFailingEndpoint" }

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match "Failed to check modules status at https://localhost:8090/api/platform/diagnostics/$Endpoint"
        $output | Should -Match '500'
    }

    It 'repeats a call that got an error status (the platform has just started), and watches the platform meanwhile' {
        $monitor = New-PlatformMonitor -ApiUrl 'https://localhost:8090'

        $null = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -Monitor $monitor 6>&1

        $LASTEXITCODE | Should -Be 0
        Should -Invoke Invoke-PlatformApi -Times 2 -Exactly -ParameterFilter { $MaximumRetryCount -eq 5 -and $Monitor -eq $monitor }
    }

    It 'exits 1 when no module is installed' {
        $global:CheckModulesSystemInfo = ConvertTo-SystemInfoReply @()

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'No installed modules'
    }

    It 'exits 1 and prints the errors of every module that failed to load' {
        $global:CheckModulesErrors = ConvertTo-ErrorsReply @(
            @{ Id = 'VirtoCommerce.Catalog'; Errors = @('Module dependency VirtoCommerce.Core 3.900.0 is incompatible with installed 3.800.0') }
            @{ Id = 'VirtoCommerce.Search'; Errors = @("Module skipped because its dependency 'VirtoCommerce.Catalog' has errors") }
        )

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'Module VirtoCommerce.Catalog has errors'
        $output | Should -Match 'is incompatible with installed 3.800.0'
        $output | Should -Match 'Module VirtoCommerce.Search has errors'
    }

    # The expected modules are the ones the build put into the image, or the folders start links: a module that never
    # loaded is missing from systeminfo, and the errors list names only the modules the platform found.
    It 'exits 1 naming every expected module that is not installed, matching ids in any case' {
        $global:CheckModulesSystemInfo = ConvertTo-SystemInfoReply 'VirtoCommerce.Core', 'VirtoCommerce.Catalog', 'Custom.FromUi'

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -ExpectedModuleIds 'virtocommerce.core', 'VirtoCommerce.Catalog', 'VirtoCommerce.Orders', 'VirtoCommerce.Cart' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'not installed: VirtoCommerce.Cart, VirtoCommerce.Orders'
        $output | Should -Not -Match 'Custom.FromUi.*not installed'
    }

    It 'reports an expected module that the admin UI uninstalled, and does not count or miss it' {
        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -PackageSource 'my.json (CUSTOM_PACKAGES_JSON)' `
            -ExpectedModuleIds 'VirtoCommerce.Core', 'VirtoCommerce.Catalog', 'VirtoCommerce.Cart' -UninstalledModuleIds 'virtocommerce.cart', 'Not.Expected' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 0 -Because $output
        # The two causes look the same on the volume: the platform removes the old version before it installs the new one.
        $output | Should -Match 'VirtoCommerce.Cart.*uninstalled in the admin UI, or an update there failed'
        $output | Should -BeLike '*remove it from my.json (CUSTOM_PACKAGES_JSON) and run ./build.ps1*'
        $output | Should -Match 'Modules installed: 2 \(2 expected\)'
        $output | Should -Not -Match 'Not.Expected'
    }

    It 'still fails on a module that is missing for another reason beside an uninstalled one, with the advice of the mode' {
        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -PackageSource 'vc-package.json' -MissingAdvice 'Do this.' `
            -ExpectedModuleIds 'VirtoCommerce.Core', 'VirtoCommerce.Cart', 'VirtoCommerce.Orders' -UninstalledModuleIds 'VirtoCommerce.Cart' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match 'expected but not installed: VirtoCommerce.Orders\. Do this\.'
    }

    It 'names the uninstalled modules before the errors of the modules that needed them' {
        $global:CheckModulesErrors = ConvertTo-ErrorsReply @(, @{ Id = 'VirtoCommerce.Catalog'; Errors = @("Module dependency 'VirtoCommerce.Search' is missing") })

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -PackageSource 'vc-package.json' `
            -ExpectedModuleIds 'VirtoCommerce.Core', 'VirtoCommerce.Search' -UninstalledModuleIds 'VirtoCommerce.Search' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 1
        $output | Should -Match '(?s)Not in the platform: VirtoCommerce.Search.*Module VirtoCommerce.Catalog has errors'
    }

    It 'passes when every expected module is installed, and counts them' {
        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -ExpectedModuleIds 'VirtoCommerce.Core', 'VirtoCommerce.Catalog' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'Modules installed: 2 \(2 expected\)'
    }

    It 'names the modules installed beside the expected ones in the one summary line' {
        $global:CheckModulesSystemInfo = ConvertTo-SystemInfoReply 'VirtoCommerce.Core', 'VirtoCommerce.Catalog', 'Custom.FromUi', 'Another.Extra'

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' -ExpectedModuleIds 'virtocommerce.core', 'VirtoCommerce.Catalog' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 0
        $output.Trim() | Should -BeExactly '➤ Modules installed: 4 (2 expected; also installed: Another.Extra, Custom.FromUi)'
    }

    It 'passes with a single installed module: there is no minimum count' {
        $global:CheckModulesSystemInfo = ConvertTo-SystemInfoReply 'VirtoCommerce.Core'

        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'Modules installed: 1'
    }

    It 'prints one summary line, not a line per module; reads systeminfo with the bearer token and errors anonymously, and never the modules catalog' {
        $output = & $script:CheckModulesScript -ApiUrl 'https://localhost:8090' -Token 'token' 6>&1 | Out-String

        $LASTEXITCODE | Should -Be 0
        $output.Trim() | Should -BeExactly '➤ Modules installed: 2'
        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter {
            "$Uri" -ceq 'https://localhost:8090/api/platform/diagnostics/systeminfo' -and $Headers.Authorization -ceq 'Bearer token'
        }
        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter {
            "$Uri" -ceq 'https://localhost:8090/api/platform/diagnostics/errors'
        }
        Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { "$Uri" -like '*/api/platform/modules*' }
    }
}
