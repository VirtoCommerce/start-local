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

function Invoke-NativeWithin {
    # Runs a native command in the current folder and returns [pscustomobject]@{ ExitCode; Output; ErrorOutput } (the lines
    # of each stream). Returns $null when it has not ended after -TimeoutSeconds, and is then stopped, or cannot be started:
    # for a question whose answer the caller can do without. Docker can stop answering while a container restarts
    # (VCST-7414).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)][string]$Command,
        [Parameter(Mandatory, Position = 1)][string[]]$Arguments,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 20
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($Command)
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
        return $null
    }
    try {
        # Read while it runs: a full pipe would block the command.
        $output = $process.StandardOutput.ReadToEndAsync()
        $errorOutput = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill($true)
            return $null
        }
        $toLines = { param($text) , [string[]]@($text -split '\r?\n' | Where-Object { $_ }) }
        [pscustomobject]@{
            ExitCode    = $process.ExitCode
            Output      = & $toLines $output.GetAwaiter().GetResult()
            ErrorOutput = & $toLines $errorOutput.GetAwaiter().GetResult()
        }
    }
    finally {
        $process.Dispose()
    }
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
