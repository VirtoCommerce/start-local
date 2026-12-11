# Console output shared by the entry scripts.

function Write-ScriptError {
    # Prints "Error: <message>" in red. An unexpected error (not one the scripts raise on purpose: InvalidOperation,
    # Argument or Format) also gets the file and line it happened at, so a bug report can say where.
    [CmdletBinding(DefaultParameterSetName = 'Message')]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Message')][string]$Message,
        [Parameter(Mandatory, ParameterSetName = 'Record')][System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    Clear-OutputProgress
    if ($PSCmdlet.ParameterSetName -eq 'Message') {
        Write-Host "Error: $Message" -ForegroundColor Red
        return
    }
    $exception = $ErrorRecord.Exception
    Write-Host "Error: $($exception.Message)" -ForegroundColor Red
    $expected = $exception -is [System.InvalidOperationException] -or $exception -is [System.ArgumentException] -or $exception -is [System.FormatException]
    if (-not $expected -and $ErrorRecord.InvocationInfo) {
        Write-Host ("At {0}:{1}" -f $ErrorRecord.InvocationInfo.ScriptName, $ErrorRecord.InvocationInfo.ScriptLineNumber) -ForegroundColor Red
        Write-Host $ErrorRecord.ScriptStackTrace -ForegroundColor DarkGray
    }
}

# The Yarn 4 look of start.ps1 and the scripts it runs, after Yarn's StreamReport (measured on Yarn 4.12.0):
# - every line starts with ➤, bright blue (yellow on a warning line, red on an error line);
# - a group opens with "┌ <title>", puts "│ " before its lines and closes with "└ Completed in <time>", or "└ Completed"
#   when it took 200 ms or less;
# - the run ends with "· Done in <time>", the only green line ("· Done with warnings" yellow, "· Failed with errors" red);
# - in a terminal, progress redraws one line with a spinner; otherwise each update is a plain line, or nothing for
#   -Transient progress (Docker's own output).
# Colour comes from Write-Host -ForegroundColor, and only in a terminal. The state is a global, $global:StartLocalOutput:
# a script that start.ps1 runs with & has a script scope of its own, where a $script: variable of this file is unset.

function Test-InteractiveOutput {
    # True when the output is a terminal that can redraw a line: not redirected, not CI (CI=true), TERM not dumb.
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    -not [Console]::IsOutputRedirected -and "$env:CI".Trim() -ne 'true' -and $env:TERM -ne 'dumb'
}

function Format-OutputDuration {
    # A duration as Yarn prints it: "0s 949ms", "12s", and past a minute "1m 2s" (seconds rounded up) or "2m".
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory, Position = 0)][timespan]$Duration)

    $milliseconds = [long][Math]::Floor($Duration.TotalMilliseconds)
    if ($milliseconds -gt 60000) {
        $minutes = [long][Math]::Floor($milliseconds / 60000)
        $seconds = [long][Math]::Ceiling(($milliseconds - $minutes * 60000) / 1000)
        # Yarn prints "1m 60s" here.
        if ($seconds -eq 60) {
            $minutes++
            $seconds = 0
        }
        if ($seconds -eq 0) { return "${minutes}m" }
        return "${minutes}m ${seconds}s"
    }
    $seconds = [long][Math]::Floor($milliseconds / 1000)
    $rest = $milliseconds - $seconds * 1000
    if ($rest -eq 0) { "${seconds}s" } else { "${seconds}s ${rest}ms" }
}

function Start-OutputReport {
    # Starts a run's output: Stop-OutputReport measures the run from here.
    [CmdletBinding()]
    [OutputType([void])]
    param()

    $global:StartLocalOutput = [pscustomobject]@{
        Started  = Get-Date
        Groups   = [System.Collections.Generic.Stack[pscustomobject]]::new()
        # A progress line is on screen (a terminal only), and the spinner frame it shows.
        Progress = $false
        Frame    = 0
    }
}

function Get-OutputState {
    # The run's output state, started on first use when no Start-OutputReport did (another entry script, a test).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    if ($null -eq $global:StartLocalOutput) {
        Start-OutputReport
    }
    $global:StartLocalOutput
}

function Write-OutputLine {
    # One line: the ➤ prefix, "│ " for each open group, then the text in the colour of its -Style.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Text,
        [Parameter(Position = 1)][ValidateSet('Plain', 'Dim', 'Warning', 'Error', 'Success')][string]$Style = 'Plain'
    )

    Clear-OutputProgress
    $indent = '│ ' * (Get-OutputState).Groups.Count
    if (-not (Test-InteractiveOutput)) {
        Write-Host "➤ $indent$Text"
        return
    }
    $prefixColor = switch ($Style) { 'Warning' { 'Yellow' } 'Error' { 'Red' } default { 'Blue' } }
    Write-Host '➤ ' -ForegroundColor $prefixColor -NoNewline
    if ($indent) {
        Write-Host $indent -NoNewline
    }
    $textColor = switch ($Style) { 'Dim' { 'DarkGray' } 'Warning' { 'Yellow' } 'Error' { 'Red' } 'Success' { 'Green' } default { $null } }
    if ($textColor) {
        Write-Host $Text -ForegroundColor $textColor
    }
    else {
        Write-Host $Text
    }
}

function Write-OutputStep {
    # A step of the run, in the current group; each line of a multi-line text gets its own prefix. -Style: Plain, Dim,
    # Warning (yellow) or Error (red). Green belongs to the closing line (Stop-OutputReport).
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Text,
        [ValidateSet('Plain', 'Dim', 'Warning', 'Error')][string]$Style = 'Plain'
    )

    foreach ($line in $Text -split '\r?\n') {
        Write-OutputLine $line $Style
    }
}

function Open-OutputGroup {
    # Opens a group: "┌ <Title>", and the lines until Close-OutputGroup get "│ " before them.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory, Position = 0)][string]$Title)

    Write-OutputLine "┌ $Title"
    (Get-OutputState).Groups.Push([pscustomobject]@{ Title = $Title; Started = Get-Date })
}

function Close-OutputGroup {
    # Closes the innermost group: "└ Completed in <time>", "└ Completed" in 200 ms or less, "└ Failed ..." with -Failed.
    # Throws InvalidOperationException when no group is open.
    [CmdletBinding()]
    [OutputType([void])]
    param([switch]$Failed)

    $groups = (Get-OutputState).Groups
    if ($groups.Count -eq 0) {
        throw [System.InvalidOperationException]::new('Close-OutputGroup: no output group is open.')
    }
    $elapsed = (Get-Date) - $groups.Pop().Started
    $verb = if ($Failed) { 'Failed' } else { 'Completed' }
    if ($elapsed.TotalMilliseconds -gt 200) {
        Write-OutputLine "└ $verb in $(Format-OutputDuration $elapsed)"
    }
    else {
        Write-OutputLine "└ $verb"
    }
}

function Stop-OutputReport {
    # Ends the run's output: closes the groups still open (as failed on a Failed run), prints the closing line, and forgets
    # the run.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory, Position = 0)][ValidateSet('Done', 'Warnings', 'Failed')][string]$Result)

    $state = Get-OutputState
    while ($state.Groups.Count -gt 0) {
        Close-OutputGroup -Failed:($Result -eq 'Failed')
    }
    $time = Format-OutputDuration ((Get-Date) - $state.Started)
    switch ($Result) {
        'Done' { Write-OutputLine "· Done in $time" Success }
        'Warnings' { Write-OutputLine "· Done with warnings in $time" Warning }
        'Failed' { Write-OutputLine "· Failed with errors in $time" Error }
    }
    $global:StartLocalOutput = $null
}

function Get-OutputWidth {
    # The terminal's width in columns; 80 when it has none.
    [CmdletBinding()]
    [OutputType([int])]
    param()

    try {
        $width = [Console]::WindowWidth
    }
    catch [System.IO.IOException] {
        $width = 0
    }
    if ($width -gt 0) { $width } else { 80 }
}

function Write-OutputProgress {
    # The progress of a long step. In a terminal: one line with a spinner, redrawn in place, which the next line of output
    # replaces. Otherwise a plain step line, or nothing with -Transient (lines that only show activity, such as Docker's).
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory, Position = 0)][AllowEmptyString()][string]$Text,
        [switch]$Transient
    )

    if (-not (Test-InteractiveOutput)) {
        if (-not $Transient) {
            Write-OutputStep $Text -Style Dim
        }
        return
    }
    $state = Get-OutputState
    $frames = '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'
    $state.Frame = ($state.Frame + 1) % $frames.Count
    $line = "$('│ ' * $state.Groups.Count)$($frames[$state.Frame]) $Text"
    # A line that wraps can't be redrawn: cut it to the terminal, after the "➤ " prefix.
    $room = (Get-OutputWidth) - 3
    if ($line.Length -gt $room) {
        $line = $line.Substring(0, [Math]::Max(0, $room - 1)) + '…'
    }
    Write-Host "`r`e[2K" -NoNewline
    Write-Host '➤ ' -ForegroundColor Blue -NoNewline
    Write-Host $line -NoNewline
    $state.Progress = $true
}

function Clear-OutputProgress {
    # Removes the progress line from the screen, if one is there.
    [CmdletBinding()]
    [OutputType([void])]
    param()

    $state = $global:StartLocalOutput
    if ($state -and $state.Progress) {
        Write-Host "`r`e[2K" -NoNewline
        $state.Progress = $false
    }
}

function Wait-OutputProgress {
    # Waits -Seconds. In a terminal the progress line (-Text) spins meanwhile, in 80 ms frames.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][int]$Seconds,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text
    )

    if ($Seconds -le 0) {
        return
    }
    if (-not (Test-InteractiveOutput)) {
        Start-Sleep -Seconds $Seconds
        return
    }
    # Frames, not a clock: a test that mocks Start-Sleep must not spin for real seconds.
    $frameCount = [int][Math]::Ceiling($Seconds * 1000 / 80)
    for ($frame = 0; $frame -lt $frameCount; $frame++) {
        Write-OutputProgress $Text
        Start-Sleep -Milliseconds 80
    }
}

function Invoke-NativeQuietly {
    # Runs -Command (a script block that runs a native command) with its stdout and stderr held back: in a terminal each
    # line passes on the progress line, otherwise nothing is printed. Returns the lines, for the caller to show when the
    # command failed. $LASTEXITCODE stays the command's.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory, Position = 0)][scriptblock]$Command)

    $quietLines = [System.Collections.Generic.List[string]]::new()
    & $Command 2>&1 | ForEach-Object {
        $quietLine = "$_".Trim()
        if ($quietLine) {
            $quietLines.Add($quietLine)
            Write-OutputProgress $quietLine -Transient
        }
    }
    Clear-OutputProgress
    , [string[]]$quietLines.ToArray()
}

function Write-NativeOutput {
    # Shows the output Invoke-NativeQuietly held back, dim, before the error of the command that failed.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory, Position = 0)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)

    foreach ($line in @($Lines | Where-Object { $_ })) {
        Write-OutputStep $line -Style Dim
    }
}
