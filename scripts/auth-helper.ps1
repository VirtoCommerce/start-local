function Get-AuthToken {
    param (
        $appAuthUrl,
        $username,
        $password
    )
    Write-Host "Get-AuthToken: appAuthUrl $appAuthUrl"
    $grant_type = "password"
    $content_type = "application/x-www-form-urlencoded"

    $body = @{username = $username; password = $password; grant_type = $grant_type }
    $maxAttempts = 6
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            $response = Invoke-WebRequest -Uri $appAuthUrl -Method Post -ContentType $content_type -Body $body -SkipCertificateCheck
            break
        }
        catch {
            # Do not retry a rejected login: the platform locks the account after several failed attempts.
            if ([int]$_.Exception.Response.StatusCode -in 400, 401) {
                Write-Host "The platform rejected the login of '$username'." -ForegroundColor Yellow
                return $null
            }
            if ($attempt -eq $maxAttempts) {
                Write-Host "Error: Failed to obtain auth token from $appAuthUrl" -ForegroundColor Red
                Write-Host $_.Exception.Message -ForegroundColor Red
                exit 1
            }
            Start-Sleep -s 5
        }
    }

    try {
        $responseContent = $response.Content | ConvertFrom-Json
    }
    catch {
        Write-Host "Error: Failed to parse auth response from $appAuthUrl" -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        exit 1
    }

    if ([string]::IsNullOrWhiteSpace($responseContent.access_token)) {
        Write-Host "Error: Auth response from $appAuthUrl did not contain an access_token." -ForegroundColor Red
        exit 1
    }

    return $responseContent.access_token
}
