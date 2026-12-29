# setup-sampledata.ps1 runs directly, offline, with recorded platform replies. It follows the import until it ends:
# exit 0 it is done, 1 it failed, 2 it may still be running. The replies are in $global:SampleData* (mock bodies run in the scope
# of the script under test, where this file's $script: variables are unset).
BeforeAll {
    . "$PSScriptRoot/../../scripts/_init.ps1"
    $script:SampleDataScript = Join-Path $PSScriptRoot '../../scripts/setup-sampledata.ps1'

    function script:New-ImportReply {
        # A recorded POST /api/platform/pushnotifications reply (PushNotificationSearchResult): notifyEvents is a list.
        param([string]$Description = 'Importing', [int]$Processed, [string[]]$ImportErrors = @(), [string]$Finished, [string]$Id = 'n1')
        $notification = [ordered]@{
            id = $Id; notifyType = 'SampleDataImportPushNotification'; jobId = '7'; description = $Description; totalCount = 9; processedCount = $Processed
            errorCount = $ImportErrors.Count; errors = $ImportErrors; finished = $(if ($Finished) { $Finished }); progressLog = @()
        }
        ConvertTo-Json -InputObject ([ordered]@{ totalCount = 1; newCount = 1; notifyEvents = @($notification) }) -Depth 5
    }

    function script:Invoke-SampleData {
        param([hashtable]$Arguments = @{})
        $output = & $script:SampleDataScript -ApiUrl 'https://localhost:8090' -Token 'token' @Arguments 6>&1 | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
}

AfterAll {
    Remove-Variable -Name SampleDataState, SampleDataPolls -Scope Global -ErrorAction Ignore
}

Describe 'setup-sampledata.ps1' -Tag 'Unit' {
    BeforeEach {
        Mock Start-Sleep { }
        $global:LASTEXITCODE = 0
        $global:SampleDataState = 'Undefined'
        # The replies to the polls, in order; the last one is repeated.
        $global:SampleDataPolls = [System.Collections.Generic.Queue[string]]::new()
        Mock Get-SampleDataState { $global:SampleDataState }
        Mock Invoke-PlatformApi { [pscustomobject]@{ id = 'n1' } } -ParameterFilter { $Uri -like '*/sampledata/*' }
        Mock Invoke-PlatformApi {
            $(if ($global:SampleDataPolls.Count -gt 1) { $global:SampleDataPolls.Dequeue() } else { $global:SampleDataPolls.Peek() }) | ConvertFrom-Json
        } -ParameterFilter { $Uri -like '*/pushnotifications' }
    }

    It 'finishes at once, without polling, when the platform has no sample data to install (an empty reply)' {
        # The backup-restore module answers autoinstall with an empty 200 when there is nothing to install.
        Mock Invoke-PlatformApi { } -ParameterFilter { $Uri -like '*/sampledata/autoinstall' }

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'nothing to install'
        Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { $Uri -like '*/pushnotifications' }
    }

    It 'imports from the given source URL instead of autoinstall' {
        Mock Invoke-PlatformApi { } -ParameterFilter { $Uri -like '*/sampledata/*' }

        (Invoke-SampleData @{ SampleDataSrc = 'https://example.test/sample.zip' }).ExitCode | Should -Be 0

        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter { $Uri -ceq 'https://localhost:8090/api/platform/sampledata/import?url=https://example.test/sample.zip' }
    }

    It 'starts the import once and follows it until the platform says it finished, however long that takes' {
        foreach ($step in 1..400) { $global:SampleDataPolls.Enqueue((New-ImportReply -Processed $step)) }
        $global:SampleDataPolls.Enqueue((New-ImportReply -Processed 400 -Finished '2026-11-19T10:00:00Z'))

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'Sample data installation complete'
        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter { $Uri -like '*/sampledata/autoinstall' -and -not $MaximumRetryCount }
        Should -Invoke Invoke-PlatformApi -Times 401 -Exactly -ParameterFilter { $Uri -like '*/pushnotifications' -and ($Body | ConvertFrom-Json).Ids[0] -ceq 'n1' }
    }

    It 'waits for the end of an import that has errors already, then exits 1 with them: it goes on after an error' {
        $global:SampleDataPolls.Enqueue((New-ImportReply -Processed 1 -ImportErrors 'Catalog: a broken product'))
        $global:SampleDataPolls.Enqueue((New-ImportReply -Processed 9 -ImportErrors 'Catalog: a broken product', 'Orders: a broken order' -Finished '2026-11-19T10:00:00Z'))

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'Sample data installation failed'
        $run.Output | Should -Match 'a broken product'
        $run.Output | Should -Match 'a broken order'
        Should -Invoke Invoke-PlatformApi -Times 2 -Exactly -ParameterFilter { $Uri -like '*/pushnotifications' }
    }

    It 'joins an import that already runs instead of reporting that there is nothing to install' {
        $global:SampleDataState = 'Processing'
        $global:SampleDataPolls.Enqueue((New-ImportReply -Id 'running'))
        $global:SampleDataPolls.Enqueue((New-ImportReply -Id 'running' -Finished '2026-11-19T10:00:00Z'))

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'already running'
        Should -Invoke Invoke-PlatformApi -Times 0 -ParameterFilter { $Uri -like '*/sampledata/autoinstall' }
        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter { $Uri -like '*/pushnotifications' -and ($Body | ConvertFrom-Json).Ids -ccontains 'running' }
    }

    It 'follows the import by its state when the platform has no notification of it (they are lost when it restarts)' {
        $global:SampleDataState = 'Processing'
        Mock Invoke-PlatformApi { [pscustomobject]@{ notifyEvents = @() } } -ParameterFilter { $Uri -like '*/pushnotifications' }
        Mock Start-Sleep { $global:SampleDataState = 'Completed' }

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'has ended.*errors'
    }

    # The platform shows an import only to the user who started it, so nothing to see does not mean that it ended.
    # An exit code of its own: the platform answers, so start may go on where its password is in force already.
    It 'exits 3 for a running import it cannot see: it may still be running, and how to go on when it was cut off' {
        $global:SampleDataState = 'Processing'
        Mock Invoke-PlatformApi { [pscustomobject]@{ notifyEvents = @() } } -ParameterFilter { $Uri -like '*/pushnotifications' }

        $run = Invoke-SampleData @{ Monitor = (New-PlatformMonitor -ApiUrl 'https://localhost:8090' -GiveUpSeconds 5) }

        $run.ExitCode | Should -Be 3
        $run.Output | Should -Match 'may still be running'
        $run.Output | Should -Match 'stop\.ps1.*start\.ps1'
        Should -Invoke Start-Sleep -Times 5 -Exactly
    }

    It 'reports its own import as cut off when the platform no longer knows it' {
        Mock Get-SampleDataState { $(if ($global:SampleDataPolls.Count -gt 0) { 'Undefined' } else { 'Processing' }) }
        Mock Invoke-PlatformApi { [pscustomobject]@{ notifyEvents = @() } } -ParameterFilter { $Uri -like '*/pushnotifications' }
        Mock Invoke-PlatformApi { $global:SampleDataPolls.Clear(); [pscustomobject]@{ id = 'n1' } } -ParameterFilter { $Uri -like '*/sampledata/autoinstall' }
        $global:SampleDataPolls.Enqueue('not started yet')

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'was interrupted'
    }

    It 'follows an import whose notification is missing now and then' {
        $global:SampleDataState = 'Processing'
        $none = '{ "notifyEvents": [] }'
        foreach ($reply in $none, $none, $none, $none, (New-ImportReply -Processed 1), $none, $none, $none, $none, (New-ImportReply -Finished '2026-11-19T10:00:00Z')) {
            $global:SampleDataPolls.Enqueue($reply)
        }

        (Invoke-SampleData).ExitCode | Should -Be 0
    }

    It 'reports an import that a restart of the platform cut off, when this start has just started it: jobs and notifications are in its memory' {
        $global:SampleDataState = 'Processing'
        Mock Invoke-PlatformApi { [pscustomobject]@{ notifyEvents = @() } } -ParameterFilter { $Uri -like '*/pushnotifications' }

        # Only a loop that does not end by itself reaches the backstop.
        $run = Invoke-SampleData @{ IsPlatformNew = $true; Monitor = (New-PlatformMonitor -ApiUrl 'https://localhost:8090' -GiveUpSeconds 5) }

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'was interrupted'
        $run.Output | Should -Not -Match 'may still be running'
        Should -Invoke Start-Sleep -Times 5 -Exactly
    }

    It 'reports the errors of a running import that ended before the first poll' {
        $global:SampleDataState = 'Processing'
        $global:SampleDataPolls.Enqueue((New-ImportReply -ImportErrors 'Catalog: a broken product' -Finished '2026-11-19T10:00:00Z'))

        $run = Invoke-SampleData @{ Monitor = (New-PlatformMonitor -ApiUrl 'https://localhost:8090' -GiveUpSeconds 5) }

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'a broken product'
    }

    It 'follows an import that started between the question and the request, which the platform then ignores' {
        $global:SampleDataStates = [System.Collections.Generic.Queue[string]]::new([string[]]@('Undefined', 'Processing'))
        Mock Get-SampleDataState { $global:SampleDataStates.Dequeue() }
        Mock Invoke-PlatformApi { } -ParameterFilter { $Uri -like '*/sampledata/autoinstall' }
        $global:SampleDataPolls.Enqueue((New-ImportReply -Finished '2026-11-19T10:00:00Z'))

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 0
        $run.Output | Should -Match 'already running'
        $run.Output | Should -Not -Match 'nothing to install'
        Remove-Variable -Name SampleDataStates -Scope Global
    }

    It 'exits 2 when the new sign-in <Case>: the import may still be running' -ForEach @(
        @{ Case = 'gets no answer'; GetToken = { throw [System.InvalidOperationException]::new('The platform gave no answer to POST /connect/token: x') }; Expected = 'no answer to POST /connect/token' }
        @{ Case = 'is refused'; GetToken = { $null }; Expected = 'refused the new sign-in' }
    ) {
        Mock Invoke-PlatformApi { throw [System.Net.Http.HttpRequestException]::new('401', $null, [System.Net.HttpStatusCode]::Unauthorized) } -ParameterFilter { $Uri -like '*/pushnotifications' }

        $run = Invoke-SampleData @{ GetToken = $GetToken }

        $run.ExitCode | Should -Be 2
        $run.Output | Should -Match $Expected
        $run.Output | Should -Match 'may still be running'
    }

    It 'exits 2 when the import shows no progress for the backstop: it may still be running' {
        $global:SampleDataPolls.Enqueue((New-ImportReply -Processed 3))

        $run = Invoke-SampleData @{ Monitor = (New-PlatformMonitor -ApiUrl 'https://localhost:8090' -GiveUpSeconds 1) }

        $run.ExitCode | Should -Be 2
        $run.Output | Should -Match 'no progress'
        $run.Output | Should -Match 'may still be running'
    }

    It 'exits 2 when the platform gives no answer to <What>: the import may be running' -ForEach @(
        @{ What = 'the call that starts it'; Path = '*/sampledata/autoinstall' }
        @{ What = 'a poll'; Path = '*/pushnotifications' }
    ) {
        $global:SampleDataFailingPath = $Path
        Mock Invoke-PlatformApi { throw [System.InvalidOperationException]::new('The platform gave no answer to POST /x: its container restarted') } -ParameterFilter { $Uri -like $global:SampleDataFailingPath }

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 2
        $run.Output | Should -Match 'its container restarted'
        $run.Output | Should -Match 'may still be running'
        Remove-Variable -Name SampleDataFailingPath -Scope Global
    }

    It 'exits 1 when the platform refuses to start the import' {
        Mock Invoke-PlatformApi { throw [System.Net.Http.HttpRequestException]::new('The platform answered with status 403 (Forbidden).', $null, [System.Net.HttpStatusCode]::Forbidden) } -ParameterFilter { $Uri -like '*/sampledata/*' }

        $run = Invoke-SampleData

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'Failed to start sample data installation at https://localhost:8090/api/platform/sampledata/autoinstall'
        $run.Output | Should -Match '403'
    }

    It 'signs in again when the token expires during a long import' {
        $global:SampleDataPolls.Enqueue((New-ImportReply -Finished '2026-11-19T10:00:00Z'))
        Mock Invoke-PlatformApi { throw [System.Net.Http.HttpRequestException]::new('401', $null, [System.Net.HttpStatusCode]::Unauthorized) } -ParameterFilter { $Uri -like '*/pushnotifications' -and $Headers.Authorization -ceq 'Bearer token' }

        $run = Invoke-SampleData @{ GetToken = { 'renewed' } }

        $run.ExitCode | Should -Be 0
        Should -Invoke Invoke-PlatformApi -Times 1 -Exactly -ParameterFilter { $Uri -like '*/pushnotifications' -and $Headers.Authorization -ceq 'Bearer renewed' }
    }
}
