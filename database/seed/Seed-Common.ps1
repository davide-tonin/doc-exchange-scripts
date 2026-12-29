# Shared runtime for the UI volume seed: HTTP, retries, rate-limit backoff, psql, logging.
# Dot-sourced by Seed-Phases.ps1 and database\seed-ui.ps1. Windows PowerShell 5.1 compatible.

Set-StrictMode -Version 2.0

# Invoke-WebRequest emits a full-screen progress record for every JSON response in PowerShell 7.
# Besides making the long Full seed unreadable, the repeated host redraws can dwarf the actual
# request output. The seeder has its own phase/step logging, so suppress only PowerShell progress.
$ProgressPreference = "SilentlyContinue"

$script:SeedStats = [ordered]@{
    Requests     = 0
    Retries      = 0
    RateLimited  = 0
    Failures     = 0
}
$script:SeedTenantLoginPasswords = @{}
$script:SeedApiHttpClient = $null
$script:SeedApiHttpHandler = $null

function Write-SeedPhase
{
    param([string] $Message)
    Write-Host ""
    Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $Message) -ForegroundColor Cyan
}

function Write-SeedStep
{
    param([string] $Message)
    Write-Host ("    {0}" -f $Message) -ForegroundColor DarkGray
}

function Write-SeedWarn
{
    param([string] $Message)
    Write-Host ("    ! {0}" -f $Message) -ForegroundColor Yellow
}

function ConvertTo-SeedJson
{
    param([Parameter(Mandatory = $true)] $Value)
    # Depth 30: contract schemas and DSL filters nest deeply; ConvertTo-Json truncates silently at 2.
    # -InputObject rather than the pipeline: piping unrolls a top-level array and would turn a
    # one-element array body into a bare scalar.
    return (ConvertTo-Json -InputObject $Value -Depth 30 -Compress)
}

function Read-SeedErrorBody
{
    param($ErrorValue)
    try
    {
        $exception = $ErrorValue
        if ($ErrorValue -is [System.Management.Automation.ErrorRecord])
        {
            # PowerShell 7 consumes HttpResponseMessage.Content before throwing and preserves
            # the problem body on the ErrorRecord instead. Read that first; the response stream
            # is normally empty by the time catch executes.
            $details = [string] $ErrorValue.ErrorDetails.Message
            if (-not [string]::IsNullOrWhiteSpace($details)) { return $details }
            $exception = $ErrorValue.Exception
        }

        $response = $exception.Response
        if ($null -eq $response) { return "" }
        # PowerShell 7 surfaces failed Invoke-WebRequest responses as HttpResponseMessage;
        # Windows PowerShell 5.1 uses HttpWebResponse. Support both so API contract drift
        # always includes the server's problem body in the seed failure.
        if ($response.PSObject.Properties["Content"] -and $null -ne $response.Content -and
            $response.Content.PSObject.Methods["ReadAsStringAsync"])
        {
            return $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        }
        $stream = $response.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($stream)
        $text = $reader.ReadToEnd()
        $reader.Close()
        return $text
    }
    catch
    {
        return ""
    }
}

function Get-SeedHeaderValue
{
    param(
        $Headers,
        [Parameter(Mandatory = $true)] [string] $Name
    )

    if ($null -eq $Headers) { return $null }

    $value = $null
    try { $value = $Headers[$Name] } catch { return $null }
    if ($null -eq $value) { return $null }
    if ($value -is [string]) { return $value }

    # Windows PowerShell exposes a scalar string here, while PowerShell 7's
    # HttpResponseHeaders indexer exposes string[]. Always return one wire value so a later
    # If-Match/Location use cannot turn into the literal invalid header "System.String[]".
    $values = @($value)
    if ($values.Count -eq 0 -or $null -eq $values[0]) { return $null }
    return $values[0].ToString()
}

function Invoke-SeedRawHttp
{
    param(
        [Parameter(Mandatory = $true)] [string] $Uri,
        [Parameter(Mandatory = $true)] [string] $Method,
        [Parameter(Mandatory = $true)] [hashtable] $Headers,
        [byte[]] $BodyBytes,
        [string] $ContentType,
        [int] $TimeoutSec = 60
    )

    if ($null -eq $script:SeedApiHttpClient)
    {
        throw "Seed HTTP is not initialized. Call Initialize-SeedHttp first."
    }
    $httpMethod = New-Object System.Net.Http.HttpMethod -ArgumentList $Method
    $request = New-Object System.Net.Http.HttpRequestMessage($httpMethod, $Uri)
    if ($null -ne $BodyBytes)
    {
        $content = New-Object System.Net.Http.ByteArrayContent -ArgumentList (, $BodyBytes)
        if (-not [string]::IsNullOrWhiteSpace($ContentType))
        {
            $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse(
                $ContentType)
        }
        $request.Content = $content
    }
    foreach ($key in $Headers.Keys)
    {
        [void] $request.Headers.TryAddWithoutValidation([string] $key, [string] $Headers[$key])
    }
    $cancellation = New-Object System.Threading.CancellationTokenSource
    $cancellation.CancelAfter([TimeSpan]::FromSeconds($TimeoutSec))
    try
    {
        $response = $script:SeedApiHttpClient.SendAsync(
            $request, $cancellation.Token).GetAwaiter().GetResult()
        try
        {
            $responseHeaders = @{}
            foreach ($item in $response.Headers)
            {
                $responseHeaders[$item.Key] = @($item.Value)
            }
            foreach ($item in $response.Content.Headers)
            {
                $responseHeaders[$item.Key] = @($item.Value)
            }
            return [pscustomobject]@{
                Status = [int] $response.StatusCode
                Body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                Headers = $responseHeaders
            }
        }
        finally
        {
            if ($null -ne $response) { $response.Dispose() }
        }
    }
    finally
    {
        $cancellation.Dispose()
        $request.Dispose()
    }
}

<#
.SYNOPSIS
One API call with rate-limit and transient-failure handling.

.DESCRIPTION
Returns a result object carrying Status, Json (parsed body or $null), ETag and Location.
Non-success statuses listed in -AllowStatus are returned rather than thrown, which is how
the deliberate cap-exceeded and conflict fixtures are recorded instead of aborting the run.

429 is always retried after Retry-After (or a 2s floor); the seeder deliberately never
falls back to the /internal plane, whose ADMIN bucket is an order of magnitude tighter.
#>
function Invoke-SeedApi
{
    param(
        [Parameter(Mandatory = $true)] [string] $Context,
        [Parameter(Mandatory = $true)] [ValidateSet("GET", "POST", "PUT", "PATCH", "DELETE")] [string] $Method,
        [Parameter(Mandatory = $true)] [string] $Path,
        $Body,
        [string] $Token,
        [string] $BasicCredential,
        [hashtable] $Header,
        [int[]] $AllowStatus = @(),
        [int] $MaxAttempts = 4,
        [int] $TimeoutSec = 60
    )

    $uri = "{0}{1}" -f $script:SeedBaseUrl, $Path
    $attempt = 0

    while ($true)
    {
        $attempt++
        $headers = @{ "Accept" = "application/json" }
        if ($Header) { foreach ($key in $Header.Keys) { $headers[$key] = $Header[$key] } }
        if ($Token) { $headers["Authorization"] = "Bearer $Token" }
        if ($BasicCredential) { $headers["Authorization"] = "Basic $BasicCredential" }

        $bodyBytes = $null
        $contentType = $null
        if ($null -ne $Body)
        {
            # Explicit UTF-8 bytes: PS 5.1 would otherwise send the body as Latin-1 and
            # mangle every accented display name in the dataset.
            $json = ConvertTo-SeedJson $Body
            $bodyBytes = [Text.Encoding]::UTF8.GetBytes($json)
            $contentType = "application/json; charset=utf-8"
        }

        try
        {
            $script:SeedStats.Requests++
            $response = Invoke-SeedRawHttp -Uri $uri -Method $Method -Headers $headers `
                -BodyBytes $bodyBytes -ContentType $contentType -TimeoutSec $TimeoutSec
        }
        catch
        {
            if ($attempt -lt $MaxAttempts)
            {
                $script:SeedStats.Retries++
                $backoff = [Math]::Pow(2, $attempt)
                Write-SeedWarn "$Context transport failed; retry $attempt in ${backoff}s"
                Start-Sleep -Seconds $backoff
                continue
            }
            $script:SeedStats.Failures++
            throw ("{0} -> {1} {2} transport failed: {3}" -f `
                $Context, $Method, $Path, $_.Exception.Message)
        }

        $status = [int] $response.Status
        $bodyText = [string] $response.Body
        $parsed = $null
        if (-not [string]::IsNullOrWhiteSpace($bodyText))
        {
            try { $parsed = $bodyText | ConvertFrom-Json } catch { $parsed = $null }
        }
        if ($status -ge 200 -and $status -lt 300)
        {
            return [pscustomobject]@{
                Status   = $status
                Json     = $parsed
                ETag     = Get-SeedHeaderValue -Headers $response.Headers -Name "ETag"
                Location = Get-SeedHeaderValue -Headers $response.Headers -Name "Location"
                Ok       = $true
            }
        }
        if ($status -eq 429)
        {
            $script:SeedStats.RateLimited++
            $wait = 2
            try
            {
                $retryAfter = Get-SeedHeaderValue -Headers $response.Headers -Name "Retry-After"
                if ($retryAfter) { $wait = [Math]::Max(1, [int] $retryAfter) }
            }
            catch { $wait = 2 }
            Write-SeedWarn "rate limited on $Context; waiting ${wait}s"
            Start-Sleep -Seconds $wait
            continue
        }
        if ($AllowStatus -contains $status)
        {
            return [pscustomobject]@{
                Status   = $status
                Json     = $parsed
                ETag     = Get-SeedHeaderValue -Headers $response.Headers -Name "ETag"
                Location = Get-SeedHeaderValue -Headers $response.Headers -Name "Location"
                Ok       = $false
            }
        }
        if ($status -ge 500 -and $attempt -lt $MaxAttempts)
        {
            $script:SeedStats.Retries++
            $backoff = [Math]::Pow(2, $attempt)
            Write-SeedWarn "$Context failed with status $status; retry $attempt in ${backoff}s"
            Start-Sleep -Seconds $backoff
            continue
        }
        $script:SeedStats.Failures++
        throw ("{0} -> {1} {2} failed with status {3}: {4}" -f `
            $Context, $Method, $Path, $status, $bodyText)
    }
}

function Initialize-SeedHttp
{
    param(
        [Parameter(Mandatory = $true)] [string] $BaseUrl,
        [Parameter(Mandatory = $true)] [string] $BrowserOrigin
    )
    $baseBuilder = New-Object System.UriBuilder($BaseUrl.TrimEnd("/"))
    # IntelliJ's local QA listener binds to IPv4 only. Windows resolves localhost to ::1 first,
    # and both Invoke-WebRequest and HttpClient can spend an entire connection timeout there
    # before trying 127.0.0.1. Normalize the equivalent loopback address once so every seed API
    # path, not only the document-volume client, reaches the listener immediately.
    if ($baseBuilder.Host -eq "localhost") { $baseBuilder.Host = "127.0.0.1" }
    $script:SeedBaseUrl = $baseBuilder.Uri.AbsoluteUri.TrimEnd("/")
    $script:SeedBrowserOrigin = $BrowserOrigin
    [Net.ServicePointManager]::DefaultConnectionLimit = 32
    Add-Type -AssemblyName System.Net.Http
    if ($null -ne $script:SeedApiHttpClient) { $script:SeedApiHttpClient.Dispose() }
    if ($null -ne $script:SeedApiHttpHandler) { $script:SeedApiHttpHandler.Dispose() }
    $script:SeedApiHttpHandler = New-Object System.Net.Http.HttpClientHandler
    $script:SeedApiHttpHandler.UseProxy = $false
    $script:SeedApiHttpClient = New-Object System.Net.Http.HttpClient -ArgumentList $script:SeedApiHttpHandler
    $script:SeedApiHttpClient.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
}

function Get-SeedStats
{
    return $script:SeedStats
}

<#
.SYNOPSIS
Basic login for one seeded tenant admin, returning the bearer token.
#>
function Get-SeedAccessToken
{
    param(
        [Parameter(Mandatory = $true)] [string] $Email,
        [Parameter(Mandatory = $true)] [string] $Password
    )
    $pair = "{0}:{1}" -f $Email, $Password
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))

    # Origin is mandatory on session-mutating routes (OriginValidator) and must equal the
    # origin of app.web.public-api-base-url.
    $result = Invoke-SeedApi -Context "login $Email" -Method POST -Path "/internal/auth/basic" `
        -BasicCredential $encoded -Header @{ "Origin" = $script:SeedBrowserOrigin }

    return $result.Json.access_token
}

<#
.SYNOPSIS
Proves an application-issued OAuth2 client credential without retaining its bearer token.

.DESCRIPTION
The raw client secret remains in this call frame only. Neither it nor the returned access token is
written to the seed manifest, console, environment, or caller-owned state.
#>
function Invoke-SeedOauth2TokenHttp
{
    param(
        [Parameter(Mandatory = $true)] [string] $EncodedCredential,
        [int] $TimeoutSec = 60
    )

    # Windows PowerShell 5.1 consumes an Invoke-WebRequest error response before catch runs:
    # ErrorDetails is null and HttpWebResponse.GetResponseStream() is already empty. Use the same
    # bounded HttpClient transport on both PowerShell hosts so rejection proofs can inspect the
    # authoritative OAuth2 body before the response is disposed.
    Add-Type -AssemblyName System.Net.Http
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $request = New-Object System.Net.Http.HttpRequestMessage(
        [System.Net.Http.HttpMethod]::Post, "$script:SeedBaseUrl/v1/oauth2/token")
    $bytes = [Text.Encoding]::UTF8.GetBytes("grant_type=client_credentials")
    $content = New-Object System.Net.Http.ByteArrayContent -ArgumentList (, $bytes)
    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse(
        "application/x-www-form-urlencoded")
    $request.Content = $content
    [void] $request.Headers.TryAddWithoutValidation("Accept", "application/json")
    [void] $request.Headers.TryAddWithoutValidation("Authorization", "Basic $EncodedCredential")
    $cancellation = New-Object System.Threading.CancellationTokenSource
    $cancellation.CancelAfter([TimeSpan]::FromSeconds($TimeoutSec))
    try
    {
        $response = $client.SendAsync($request, $cancellation.Token).GetAwaiter().GetResult()
        try
        {
            return [pscustomobject]@{
                Status = [int] $response.StatusCode
                Body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
        }
        finally
        {
            if ($null -ne $response) { $response.Dispose() }
        }
    }
    finally
    {
        $cancellation.Dispose()
        $request.Dispose()
        $client.Dispose()
        $handler.Dispose()
    }
}

function Assert-SeedOauth2ClientCredential
{
    param(
        [Parameter(Mandatory = $true)] [string] $ClientId,
        [Parameter(Mandatory = $true)] [string] $ClientSecret,
        [Parameter(Mandatory = $true)] [string] $Context
    )

    $pair = "{0}:{1}" -f $ClientId, $ClientSecret
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    try
    {
        $script:SeedStats.Requests++
        $response = Invoke-SeedOauth2TokenHttp -EncodedCredential $encoded
        if ($response.Status -lt 200 -or $response.Status -ge 300)
        {
            throw "OAuth2 token endpoint returned status $($response.Status)."
        }
        $body = $response.Body | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($body.access_token) -or $body.token_type -ne "Bearer")
        {
            throw "OAuth2 token response did not contain the expected access-only bearer contract."
        }
    }
    catch
    {
        $script:SeedStats.Failures++
        throw ("OAuth2 credential proof failed for {0}." -f $Context)
    }
}

<#
.SYNOPSIS
Proves a disabled OAuth2 identity cannot mint a token with its otherwise well-formed replacement.
#>
function Assert-SeedOauth2ClientCredentialRejected
{
    param(
        [Parameter(Mandatory = $true)] [string] $ClientId,
        [Parameter(Mandatory = $true)] [string] $ClientSecret,
        [Parameter(Mandatory = $true)] [string] $Context
    )

    $pair = "{0}:{1}" -f $ClientId, $ClientSecret
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pair))
    try
    {
        $script:SeedStats.Requests++
        $response = Invoke-SeedOauth2TokenHttp -EncodedCredential $encoded
    }
    catch
    {
        $script:SeedStats.Failures++
        throw ("Disabled OAuth2 credential rejection proof failed for {0}." -f $Context)
    }
    $invalidClient = $false
    try
    {
        $problem = $response.Body | ConvertFrom-Json
        $invalidClient = $problem.error -eq "invalid_client"
    }
    catch { $invalidClient = $false }
    if ($response.Status -eq 401 -and $invalidClient) { return }
    $script:SeedStats.Failures++
    throw ("Disabled OAuth2 credential rejection proof failed for {0}." -f $Context)
}

<#
.SYNOPSIS
Proves an issued public API key against the key-only alias lookup without retaining it.
#>
function Assert-SeedApiKeyCredential
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] [string] $ApiKey,
        [Parameter(Mandatory = $true)] [string] $Context
    )

    $alias = [Uri]::EscapeDataString([string] $Tenant.CanonicalAlias)
    Invoke-SeedApi -Context $Context -Method GET -Path ("/v1/aliases/{0}" -f $alias) `
        -Header @{ "X-Api-Key" = $ApiKey } | Out-Null
}

<#
.SYNOPSIS
Tenant-scoped public-plane call. The wildcard segment of /v1/tenants/*/... is the tenant's
canonical alias.
#>
function Invoke-SeedTenantApi
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] [string] $Context,
        [Parameter(Mandatory = $true)] [string] $Method,
        [Parameter(Mandatory = $true)] [string] $Route,
        $Body,
        [hashtable] $Header,
        [int[]] $AllowStatus = @(),
        [int] $MaxAttempts = 4,
        [int] $TimeoutSec = 60
    )
    $path = "/v1/tenants/{0}{1}" -f $Tenant.CanonicalAlias, $Route
    $fullContext = "{0} [{1}]" -f $Context, $Tenant.Key

    # A Full tenant graph can exceed QA's short access-token lifetime on a slower machine.
    # Capture 401 once without counting it as a failed seed request, refresh only the exact
    # AUTH_TOKEN_EXPIRED contract, then replay the same request once with the caller's original
    # status policy. Passwords stay only in script memory and never enter a tenant/manifest object.
    $probeStatuses = @($AllowStatus + @(401) | Sort-Object -Unique)
    $result = Invoke-SeedApi -Context $fullContext -Method $Method -Path $path `
        -Body $Body -Token $Tenant.AccessToken -Header $Header -AllowStatus $probeStatuses `
        -MaxAttempts $MaxAttempts -TimeoutSec $TimeoutSec
    if ($result.Status -ne 401) { return $result }

    $problemCode = $null
    if ($null -ne $result.Json -and $result.Json.PSObject.Properties["properties"] -and
        $null -ne $result.Json.properties -and $result.Json.properties.PSObject.Properties["code"])
    {
        $problemCode = $result.Json.properties.code
    }
    if ($problemCode -eq "AUTH_TOKEN_EXPIRED")
    {
        if (-not $script:SeedTenantLoginPasswords.ContainsKey([string] $Tenant.Key))
        {
            $script:SeedStats.Failures++
            throw "Session expired for tenant $($Tenant.Key), but no in-memory seed login is available."
        }
        Write-SeedWarn "session expired for $($Tenant.Key); reauthenticating and replaying once"
        $Tenant.AccessToken = Get-SeedAccessToken -Email $Tenant.Email `
            -Password $script:SeedTenantLoginPasswords[[string] $Tenant.Key]
        return Invoke-SeedApi -Context $fullContext -Method $Method -Path $path `
            -Body $Body -Token $Tenant.AccessToken -Header $Header -AllowStatus $AllowStatus `
            -MaxAttempts $MaxAttempts -TimeoutSec $TimeoutSec
    }

    if ($AllowStatus -contains 401) { return $result }
    $script:SeedStats.Failures++
    throw "$fullContext -> $Method $path failed with unexpected status 401."
}

<#
.SYNOPSIS
Low-overhead document POST for bounded parallel seed workers.

.DESCRIPTION
Windows PowerShell 5.1 Invoke-WebRequest can strand responses when several runspaces share its
legacy ServicePoint transport. Document chunks use one proxy-free HttpClient each instead. The
same idempotency key is retained across the two bounded attempts, so an ambiguous committed
response is safe to retry.
#>
function Get-SeedDocumentUri
{
    param([Parameter(Mandatory = $true)] $Tenant)

    # The local QA JVM binds explicitly to 127.0.0.1. On Windows, HttpClient can keep trying
    # localhost's ::1 address until the per-attempt cancellation fires instead of falling back
    # to IPv4. The ordinary PowerShell HTTP client does fall back, which makes this failure
    # unique to the high-volume document path. Pin only a localhost base URL to the equivalent
    # IPv4 loopback address; all other loopback addresses remain untouched.
    $baseBuilder = New-Object System.UriBuilder($script:SeedBaseUrl)
    if ($baseBuilder.Host -eq "localhost") { $baseBuilder.Host = "127.0.0.1" }
    $documentBaseUrl = $baseBuilder.Uri.AbsoluteUri.TrimEnd("/")
    return "{0}/v1/tenants/{1}/documents/" -f $documentBaseUrl, $Tenant.CanonicalAlias
}

function Invoke-SeedDocumentHttp
{
    param(
        [Parameter(Mandatory = $true)] $Client,
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] $Body,
        [Parameter(Mandatory = $true)] [string] $IdempotencyKey,
        [int] $TimeoutSec = 15,
        [int] $MaxAttempts = 2
    )

    $uri = Get-SeedDocumentUri -Tenant $Tenant
    $jsonBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-SeedJson $Body))
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++)
    {
        $request = New-Object System.Net.Http.HttpRequestMessage(
            [System.Net.Http.HttpMethod]::Post, $uri)
        $content = New-Object System.Net.Http.ByteArrayContent -ArgumentList (, $jsonBytes)
        $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse(
            "application/json; charset=utf-8")
        $request.Content = $content
        [void] $request.Headers.TryAddWithoutValidation("Accept", "application/json")
        [void] $request.Headers.TryAddWithoutValidation("Authorization", "Bearer $($Tenant.AccessToken)")
        [void] $request.Headers.TryAddWithoutValidation("Idempotency-Key", $IdempotencyKey)
        $cancellation = New-Object System.Threading.CancellationTokenSource
        $cancellation.CancelAfter([TimeSpan]::FromSeconds($TimeoutSec))
        try
        {
            $script:SeedStats.Requests++
            $response = $Client.SendAsync($request, $cancellation.Token).GetAwaiter().GetResult()
            try
            {
                $status = [int] $response.StatusCode
                $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                if ($response.IsSuccessStatusCode)
                {
                    return [pscustomobject]@{ Ok = $true; Status = $status }
                }
                if ($status -in @(400, 401, 403, 409, 422))
                {
                    $errorCode = $null
                    try
                    {
                        $problem = ConvertFrom-Json -InputObject $text
                        if ($null -ne $problem.properties)
                        {
                            $errorCode = [string] $problem.properties.code
                        }
                    }
                    catch { $errorCode = $null }
                    # The chunk owns the one-time credential refresh so it can replay with the
                    # same idempotency key. Returning 401 here also keeps an expected expiry out
                    # of the final failure counter.
                    return [pscustomobject]@{
                        Ok = $false; Status = $status; ErrorCode = $errorCode; ErrorBody = $text
                    }
                }
                if (($status -eq 429 -or $status -ge 500) -and $attempt -lt $MaxAttempts)
                {
                    $script:SeedStats.Retries++
                    if ($status -eq 429) { $script:SeedStats.RateLimited++ }
                    Start-Sleep -Seconds $attempt
                    continue
                }
                $script:SeedStats.Failures++
                throw "document send [$($Tenant.Key)] failed with status ${status}: $text"
            }
            finally
            {
                if ($null -ne $response) { $response.Dispose() }
            }
        }
        catch
        {
            if ($attempt -lt $MaxAttempts)
            {
                $script:SeedStats.Retries++
                Start-Sleep -Seconds $attempt
                continue
            }
            $script:SeedStats.Failures++
            throw "document send [$($Tenant.Key)] transport failure: $($_.Exception.Message)"
        }
        finally
        {
            $cancellation.Dispose()
            $request.Dispose()
        }
    }
}

<#
.SYNOPSIS
Runs one SQL statement against the native local QA database.

.DESCRIPTION
Used only for local fixture maintenance the API cannot express: promoting legacy verifiable
aliases, publishing/expiring selected DOMAIN fixtures without reconstructing their raw DNS
values, and backdating document/trace timestamps. Refuses to run against a non-loopback
PostgreSQL endpoint.
#>
function Initialize-SeedSql
{
    param(
        [Parameter(Mandatory = $true)] [string] $DatabaseRepository
    )

    $configPath = Join-Path (Resolve-Path -LiteralPath $DatabaseRepository).Path "flyway.conf"
    if (-not (Test-Path -LiteralPath $configPath))
    {
        throw "Flyway configuration not found: $configPath"
    }

    $properties = @{}
    Get-Content -LiteralPath $configPath | ForEach-Object {
        if ($_ -match '^\s*([^#][^=]*)=(.*)$')
        {
            $properties[$matches[1].Trim()] = $matches[2].Trim()
        }
    }

    $jdbcUrl = $properties['flyway.url']
    if ($jdbcUrl -notmatch '^jdbc:postgresql://(?<host>localhost|127\.0\.0\.1):(?<port>\d+)/(?<database>[A-Za-z0-9_-]+)$')
    {
        throw "Refusing seed SQL against non-loopback or unsupported Flyway URL: $jdbcUrl"
    }
    if ([string]::IsNullOrWhiteSpace($properties['flyway.user']) -or
        [string]::IsNullOrWhiteSpace($properties['flyway.password']))
    {
        throw "flyway.user and flyway.password are required in $configPath for seed SQL."
    }

    # Prefer the installed PostgreSQL 18 client so the seed path has no dependency
    # on the unrelated PostgreSQL 16 compose container.
    $postgres18Psql = "C:\Program Files\PostgreSQL\18\bin\psql.exe"
    if (Test-Path -LiteralPath $postgres18Psql)
    {
        $psqlSource = $postgres18Psql
    }
    else
    {
        $psql = Get-Command psql -ErrorAction SilentlyContinue
        if ($null -eq $psql)
        {
            throw "PostgreSQL psql is not available on PATH or at $postgres18Psql."
        }
        $psqlSource = $psql.Source
    }

    $script:SeedSqlConnection = [PSCustomObject]@{
        Psql = $psqlSource
        Host = $matches['host']
        Port = [int] $matches['port']
        Database = $matches['database']
        User = $properties['flyway.user']
        Password = $properties['flyway.password']
    }
}

function Invoke-SeedSql
{
    param(
        [Parameter(Mandatory = $true)] [string] $Sql,
        [switch] $Quiet
    )
    if ($null -eq $script:SeedSqlConnection)
    {
        throw "Seed SQL is not initialized. Call Initialize-SeedSql first."
    }
    $connection = $script:SeedSqlConnection
    $arguments = @(
        "-h", $connection.Host, "-p", $connection.Port,
        "-U", $connection.User, "-d", $connection.Database,
        "-v", "ON_ERROR_STOP=1", "-X", "-q", "-t", "-A",
        "-c", $Sql
    )
    $previousPgPassword = [Environment]::GetEnvironmentVariable("PGPASSWORD", "Process")
    $previousErrorActionPreference = $ErrorActionPreference
    try
    {
        $env:PGPASSWORD = $connection.Password
        $ErrorActionPreference = "Continue"
        $output = & $connection.Psql @arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally
    {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($null -eq $previousPgPassword)
        {
            Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
        }
        else
        {
            $env:PGPASSWORD = $previousPgPassword
        }
    }
    if ($exitCode -ne 0)
    {
        throw ("psql failed ({0}): {1}" -f $exitCode, ($output -join "`n"))
    }
    if (-not $Quiet) { return $output }
    return $null
}

function Test-SeedDatabaseReachable
{
    try
    {
        Invoke-SeedSql -Sql "SELECT 1 FROM de_schema.flyway_schema_history LIMIT 1;" -Quiet | Out-Null
        return $true
    }
    catch
    {
        return $false
    }
}
