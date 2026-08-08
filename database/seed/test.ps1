$ErrorActionPreference = "Stop"
Set-StrictMode -Version 2.0

$seedRoot = $PSScriptRoot
$entryPoint = Join-Path (Split-Path -Parent $seedRoot) "seed-ui.ps1"
$files = @(
    $entryPoint,
    (Join-Path $seedRoot "Seed-Common.ps1"),
    (Join-Path $seedRoot "Seed-Dataset.ps1"),
    (Join-Path $seedRoot "Seed-Phases.ps1")
)

foreach ($file in $files)
{
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $file, [ref] $tokens, [ref] $errors) | Out-Null
    if ($errors.Count -ne 0)
    {
        throw ("PowerShell parse failed for {0}: {1}" -f $file, ($errors.Message -join "; "))
    }
}

. (Join-Path $seedRoot "Seed-Phases.ps1")

foreach ($scale in @("Fast", "Full"))
{
    $dataset = Get-SeedDataset -Scale $scale
    if ($dataset.CredentialLifetimes.API_KEY.CreateSeconds -ne 7776000 -or
        $dataset.CredentialLifetimes.API_KEY.RotateSeconds -ne 2592000 -or
        $dataset.CredentialLifetimes.OAUTH2.CreateSeconds -ne 5184000 -or
        $dataset.CredentialLifetimes.OAUTH2.RotateSeconds -ne 3600)
    {
        throw "Unexpected $scale credential lifetime catalog."
    }

    $methods = New-Object System.Collections.ArrayList
    foreach ($tenant in $dataset.Tenants)
    {
        $target = $tenant.Identities - 1
        if ($target -le 0) { continue }
        $humanCount = [Math]::Max(0, $target - [Math]::Min(6, [int][Math]::Floor($target / 4)))
        $serviceCount = $target - $humanCount
        for ($i = 0; $i -lt $serviceCount; $i++)
        {
            [void] $methods.Add($(if ($i % 2 -eq 0) { "API_KEY" } else { "OAUTH2" }))
        }
    }
    if ($methods -notcontains "API_KEY" -or $methods -notcontains "OAUTH2")
    {
        throw "$scale dataset does not produce both service credential methods."
    }
}

$entryPointText = Get-Content -LiteralPath $entryPoint -Raw -Encoding UTF8
foreach ($required in @(
    "ARRAY(SELECT generate_series(1, 53))",
    "credential_expires_at",
    "ck__identity__credential_expiry_shape",
    "timestamp with time zone"
))
{
    if (-not $entryPointText.Contains($required))
    {
        throw "Schema drift guard omitted '$required'."
    }
}

$script:apiKeyProofs = 0
$script:oauth2Proofs = 0
$script:oauth2Rejections = 0
function Assert-SeedApiKeyCredential
{
    param($Tenant, [string] $ApiKey, [string] $Context)
    if ($ApiKey -ne "transient-api-key") { throw "Unexpected API-key proof input." }
    $script:apiKeyProofs++
}
function Assert-SeedOauth2ClientCredential
{
    param([string] $ClientId, [string] $ClientSecret, [string] $Context)
    if ($ClientId -ne "00000000-0000-0000-0000-000000000001" -or
        $ClientSecret -ne "transient-client-secret")
    {
        throw "Unexpected OAuth2 proof input."
    }
    $script:oauth2Proofs++
}
function Assert-SeedOauth2ClientCredentialRejected
{
    param([string] $ClientId, [string] $ClientSecret, [string] $Context)
    if ($ClientId -ne "00000000-0000-0000-0000-000000000001" -or
        $ClientSecret -ne "transient-client-secret")
    {
        throw "Unexpected disabled OAuth2 proof input."
    }
    $script:oauth2Rejections++
}
function Invoke-SeedTenantApi
{
    param($Tenant, [string] $Context, [string] $Method, [string] $Route, $Body,
        [hashtable] $Header, [int[]] $AllowStatus, [int] $MaxAttempts = 4, [int] $TimeoutSec = 60)
    if ($Route -like "*:setCredentials")
    {
        return [pscustomobject]@{ Ok = $true; Json = [pscustomobject]@{} }
    }
    if ($Route -like "*:rotateApiKey")
    {
        return [pscustomobject]@{ Json = [pscustomobject]@{
            expires_at = "2027-03-01T00:00:00Z"; api_key = "transient-api-key"
        } }
    }
    if ($Route -like "*:rotateOauth2ClientSecret")
    {
        return [pscustomobject]@{ Json = [pscustomobject]@{
            client_secret_expires_at = "2027-04-01T00:00:00Z"
            client_id = "00000000-0000-0000-0000-000000000001"
            client_secret = "transient-client-secret"
        } }
    }
    if ($Route -like "*/history")
    {
        if ($Route -like "*ak-id*")
        {
            return [pscustomobject]@{ Json = [pscustomobject]@{ items = @(
                [pscustomobject]@{ credential_expires_at = "2027-03-01T00:00:00Z" },
                [pscustomobject]@{ credential_expires_at = "2027-01-01T00:00:00Z" }
            ) } }
        }
        return [pscustomobject]@{ Json = [pscustomobject]@{ items = @(
            [pscustomobject]@{ credential_expires_at = "2027-04-01T00:00:00Z" },
            [pscustomobject]@{ credential_expires_at = "2027-02-01T00:00:00Z" }
        ) } }
    }
    if ($Method -eq "GET" -and $Route -like "*/identities/*")
    {
        if ($Route -like "*human-id*")
        {
            return [pscustomobject]@{ Json = [pscustomobject]@{
                credential_expires_at = $null; status = "ENABLED"
            } }
        }
        if ($Route -like "*ak-id*")
        {
            return [pscustomobject]@{ Json = [pscustomobject]@{
                credential_expires_at = "2027-03-01T00:00:00Z"; status = "ENABLED"
            } }
        }
        return [pscustomobject]@{ Json = [pscustomobject]@{
            credential_expires_at = "2027-04-01T00:00:00Z"; status = "DISABLED"
        } }
    }
    throw "Unexpected mocked seed request: $Method $Route ($Context)."
}

$rotationTenant = [ordered]@{
    Key = "rotation"; Credentialed = New-Object System.Collections.ArrayList
    Definition = [ordered]@{ Credentialed = 1 }
    Identities = @(
        [pscustomobject]@{
            Id = "human-id"; Type = "PERSON"; Status = "ENABLED"; DisplayName = "Human"
            Email = "human@example.test"
        },
        [pscustomobject]@{
            Id = "ak-id"; Type = "SERVICE_ACCOUNT"; Status = "ENABLED"; AuthMethod = "API_KEY"
            CredentialExpiresAt = "2027-01-01T00:00:00Z"
        },
        [pscustomobject]@{
            Id = "o2-id"; Type = "SERVICE_ACCOUNT"; Status = "DISABLED"; AuthMethod = "OAUTH2"
            CredentialExpiresAt = "2027-02-01T00:00:00Z"
        }
    )
}
Add-SeedCredentials -Tenant $rotationTenant -Dataset (Get-SeedDataset -Scale Fast) `
    -Password "local-test-password"
if ($rotationTenant.Identities[1].CredentialExpiresAt -ne "2027-03-01T00:00:00Z" -or
    $rotationTenant.Identities[2].CredentialExpiresAt -ne "2027-04-01T00:00:00Z" -or
    $script:apiKeyProofs -ne 1 -or $script:oauth2Proofs -ne 0 -or
    $script:oauth2Rejections -ne 1)
{
    throw "Credential rotation assertions did not retain exact non-secret metadata."
}

$tenant = [ordered]@{
    Key = "fixture"; DisplayName = "Fixture"; Type = "COMPANY"; TenantId = 1
    Email = "fixture@example.test"
    Definition = [ordered]@{ Note = "fixture" }
    CanonicalAlias = "fixture"; DefaultPovId = "pov"; AdminRoleId = "role"
    Aliases = @(); Roles = @(); Povs = @(); Shapes = @(); Groups = @(); CapHits = @()
    PublishedAddresses = @(); Credentialed = @();
    Identities = @(
        [pscustomobject]@{
            Id = "ak-id"; Type = "SERVICE_ACCOUNT"; AuthMethod = "API_KEY"
            CredentialExpiresAt = "2027-01-01T00:00:00Z"
        },
        [pscustomobject]@{
            Id = "o2-id"; Type = "SERVICE_ACCOUNT"; AuthMethod = "OAUTH2"
            CredentialExpiresAt = "2027-02-01T00:00:00Z"
        }
    )
}
$tenants = [ordered]@{ fixture = $tenant }
$temporaryManifest = Join-Path ([IO.Path]::GetTempPath()) ("seed-contract-{0}.json" -f [Guid]::NewGuid())
try
{
    Export-SeedManifest -Tenants $tenants -ShareRecords @() -Password "local-test-password" `
        -Path $temporaryManifest -BaseUrl "http://localhost:8080/api" | Out-Null
    $manifestText = Get-Content -LiteralPath $temporaryManifest -Raw -Encoding UTF8
    $manifest = $manifestText | ConvertFrom-Json
    $accounts = @($manifest.tenants[0].service_accounts)
    if ($accounts.Count -ne 2 -or $accounts[0].method -ne "API_KEY" -or
        $accounts[1].method -ne "OAUTH2" -or
        $accounts[0].credential_expires_at -ne "2027-01-01T00:00:00Z")
    {
        throw "Manifest service-account projection is not exact."
    }
    if ($manifestText -match '"(api_key|client_secret)"\s*:')
    {
        throw "Manifest contains a raw machine-credential field."
    }
}
finally
{
    if (Test-Path -LiteralPath $temporaryManifest)
    {
        Remove-Item -LiteralPath $temporaryManifest -Force
    }
}

Write-Host "Seed contract tests passed: syntax, exact schema guard, Fast/Full method mix, lifetimes, AK/O2 rotation/history assertions, password-null expiry, and secret-safe manifest."
