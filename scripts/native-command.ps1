# Helpers for running native commands (docker, dotnet, vc-build, pwsh).

function Assert-NativeSuccess {
    # Throws when the last native command exited non-zero. -Output (its output, captured with 2>&1) goes into the message.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Description,
        [Parameter(Position = 1)][AllowNull()][AllowEmptyCollection()][object[]]$Output
    )

    if ($LASTEXITCODE -ne 0) {
        $detail = ConvertTo-NativeMessage $Output ''
        $message = if ($detail) { "$Description failed with exit code ${LASTEXITCODE}: $detail" } else { "$Description failed with exit code $LASTEXITCODE." }
        throw [System.InvalidOperationException]::new($message)
    }
}

function ConvertTo-NativeMessage {
    # The output of a failed native command (captured with 2>&1) as one line, or -Fallback when it printed nothing.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Position = 0)][AllowNull()][AllowEmptyCollection()][object[]]$Output,
        [Parameter(Mandatory, Position = 1)][AllowEmptyString()][string]$Fallback
    )

    $message = (@($Output | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' ').Trim()
    if ($message) { $message } else { $Fallback }
}

filter Select-NativeStdout {
    # The stdout lines of a native command's output captured with 2>&1: drops what it wrote to stderr (warnings, errors).
    if ($_ -isnot [System.Management.Automation.ErrorRecord]) {
        $_
    }
}

filter Select-NativeStderr {
    # The stderr lines of a native command's output captured with 2>&1, as the error records PowerShell wraps them in.
    if ($_ -is [System.Management.Automation.ErrorRecord]) {
        $_
    }
}

function Invoke-WithEnvironment {
    # Runs the script block with the -Variables set in the process environment, and puts the environment back after it.
    # For a value a native command needs and no file holds yet.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)][System.Collections.IDictionary]$Variables,
        [Parameter(Mandatory, Position = 1)][scriptblock]$ScriptBlock
    )

    $previous = @{}
    foreach ($name in $Variables.Keys) {
        $previous[$name] = [System.Environment]::GetEnvironmentVariable($name)
    }
    try {
        foreach ($name in $Variables.Keys) {
            [System.Environment]::SetEnvironmentVariable($name, [string]$Variables[$name])
        }
        & $ScriptBlock
    }
    finally {
        foreach ($name in $previous.Keys) {
            # [NullString]: PowerShell passes $null as '', which would leave an empty variable behind.
            [System.Environment]::SetEnvironmentVariable($name, $previous[$name] ?? [NullString]::Value)
        }
    }
}

function Invoke-NativeWithin {
    # Runs a native command in the current folder and returns [pscustomobject]@{ ExitCode; Output; ErrorOutput; Problem }
    # (Output and ErrorOutput are the lines of each stream). When it cannot be started, or it and its output have not ended
    # after -TimeoutSeconds, Problem says so, ExitCode is $null and there are no lines. A command that still runs is then
    # stopped with its child processes; a process left behind by a command that has ended is not. For a question whose answer
    # the caller can do without: Docker can stop answering while a container restarts (VCST-7414).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Command,
        [Parameter(Mandatory, Position = 1)][string[]]$Arguments,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 20
    )

    $noAnswer = { param($problem) [pscustomobject]@{ ExitCode = $null; Output = [string[]]@(); ErrorOutput = [string[]]@(); Problem = $problem } }

    # By its full path: for a bare name, .NET runs a file from the process's current directory (where pwsh was started) before
    # one on PATH.
    $executable = Get-Command $Command -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if (-not $executable) {
        return & $noAnswer "could not be started: there is no '$Command' on PATH"
    }
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($executable.Source)
    foreach ($argument in $Arguments) {
        $startInfo.ArgumentList.Add($argument)
    }
    # The PowerShell location is not the process's current directory.
    $startInfo.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
    }
    catch [System.ComponentModel.Win32Exception] {
        return & $noAnswer "could not be started: $($_.Exception.Message)"
    }
    try {
        # Read while it runs: a full pipe would block the command.
        $output = $process.StandardOutput.ReadToEndAsync()
        $errorOutput = $process.StandardError.ReadToEndAsync()
        # One time limit for all three: the output ends only when every process that inherited it has ended, which can be
        # later than the command (Docker runs its plugins as processes of their own).
        $parts = [System.Threading.Tasks.Task[]]@($process.WaitForExitAsync(), $output, $errorOutput)
        try {
            $isComplete = [System.Threading.Tasks.Task]::WaitAll($parts, $TimeoutSeconds * 1000)
        }
        catch [System.AggregateException] {
            return & $noAnswer "gave no readable output: $($_.Exception.GetBaseException().Message)"
        }
        if (-not $isComplete) {
            try {
                $process.Kill($true)
            }
            catch [System.AggregateException], [System.ComponentModel.Win32Exception] {
                Write-Verbose "Could not stop all of '$Command': $($_.Exception.Message)"
            }
            return & $noAnswer "did not answer within $TimeoutSeconds s"
        }
        $toLines = { param($text) , [string[]]@($text -split '\r?\n' | Where-Object { $_ }) }
        [pscustomobject]@{
            ExitCode    = $process.ExitCode
            Output      = & $toLines $output.Result
            ErrorOutput = & $toLines $errorOutput.Result
            Problem     = $null
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-NativeProblem {
    # Why a result of Invoke-NativeWithin holds no answer, as "'<Description>' <reason>"; $null when the command succeeded.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Description,
        [Parameter(Mandatory, Position = 1)][pscustomobject]$Result
    )

    if ($Result.Problem) {
        return "'$Description' $($Result.Problem)"
    }
    if ($Result.ExitCode -ne 0) {
        return "'$Description' failed: $(ConvertTo-NativeMessage $Result.ErrorOutput "exit code $($Result.ExitCode)")"
    }
    $null
}

function ConvertTo-CommandLine {
    # Joins arguments into one command line by the Windows rules (CommandLineToArgvW): an argument that is empty or has
    # whitespace or a quote is quoted, " becomes \", and backslashes before a quote are doubled.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Arguments
    )

    $quoted = foreach ($argument in $Arguments) {
        if ($argument -and $argument -notmatch '[\s"]') {
            $argument
            continue
        }
        $escaped = ($argument -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
        "`"$escaped`""
    }
    @($quoted) -join ' '
}
