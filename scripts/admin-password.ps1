# Admin sign-in and password helpers (DEC C1). The platform seeds admin / store.

function Get-AdminLoginCandidates {
    # The passwords to try for admin, in order: the configured one (when set), then the seeded one.
    param (
        [Parameter(Position = 0)]
        [string]$AdminPassword
    )

    $candidates = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrEmpty($AdminPassword)) {
        $candidates.Add($AdminPassword)
    }
    if ($candidates -cnotcontains 'store') {
        $candidates.Add('store')
    }
    return , [string[]]$candidates.ToArray()
}

function Get-AdminToken {
    # Signs in as admin with the first working candidate. Returns $null when the platform refuses them all. Throws
    # InvalidOperationException when it gives no answer (Get-AuthToken), before it tries another candidate.
    param (
        [Parameter(Mandatory, Position = 0)]
        [string]$ApiUrl,
        [Parameter(Position = 1)]
        [string]$AdminPassword,
        [AllowNull()]
        [pscustomobject]$Monitor
    )

    foreach ($candidate in (Get-AdminLoginCandidates -AdminPassword $AdminPassword)) {
        $token = Get-AuthToken -AppAuthUrl "$ApiUrl/connect/token" -Username 'admin' -Password $candidate -Monitor $Monitor
        if (-not [string]::IsNullOrWhiteSpace($token)) {
            return $token
        }
    }
    return $null
}

function Set-AdminPassword {
    # Sets the admin password through the API and clears the forced change on the next sign-in. True when the platform
    # confirms it. -GetToken signs in again: a token lasts 30 minutes by default, and an import before this call can take
    # longer.
    param (
        [Parameter(Mandatory, Position = 0)]
        [string]$ApiUrl,
        [Parameter(Mandatory, Position = 1)]
        [string]$Token,
        [Parameter(Mandatory, Position = 2)]
        [string]$NewPassword,
        [scriptblock]$GetToken,
        [AllowNull()]
        [pscustomobject]$Monitor
    )

    $resetUrl = "$ApiUrl/api/platform/security/users/admin/resetpassword"
    $resetBody = @{ newPassword = $NewPassword; forcePasswordChangeOnNextSignIn = $false } | ConvertTo-Json
    $reset = { param($bearer) Invoke-PlatformApi $resetUrl -Method Post -Body $resetBody -Headers @{ Authorization = "Bearer $bearer" } -Monitor $Monitor }
    try {
        try {
            $result = & $reset $Token
        }
        catch [System.Net.Http.HttpRequestException] {
            if ($_.Exception.StatusCode -ne [System.Net.HttpStatusCode]::Unauthorized -or -not $GetToken) {
                throw
            }
            $result = & $reset (& $GetToken)
        }
    }
    catch [System.InvalidOperationException] {
        Write-Warning "The platform did not confirm the admin password. $($_.Exception.Message). It may be set already; the next start makes sure."
        return $false
    }
    catch {
        Write-Warning "Failed to reset the admin password at ${resetUrl}: $($_.Exception.Message)"
        return $false
    }
    if (-not $result.succeeded) {
        Write-Warning "The platform rejected the admin password: $($result.errors | ConvertTo-Json -Compress)"
        return $false
    }
    return $true
}
