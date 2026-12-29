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

Initialize-SeedHttp -BaseUrl "http://localhost:8080/api" -BrowserOrigin "http://localhost:4200"
$documentUriFixtureTenant = [ordered]@{ CanonicalAlias = "fixture:canonical" }
$documentUriFixture = Get-SeedDocumentUri -Tenant $documentUriFixtureTenant
if (([Uri] $script:SeedBaseUrl).Host -ne "127.0.0.1" -or
    ([Uri] $documentUriFixture).Host -ne "127.0.0.1")
{
    throw "Seed HTTP did not pin a localhost-only QA listener to IPv4 loopback."
}
Remove-Variable SeedBaseUrl -Scope Script
Remove-Variable SeedBrowserOrigin -Scope Script

$headerFixture = @{ ETag = @('"identity-version"'); Location = @("/v1/example") }
if ((Get-SeedHeaderValue -Headers $headerFixture -Name "ETag") -ne '"identity-version"' -or
    (Get-SeedHeaderValue -Headers $headerFixture -Name "Location") -ne "/v1/example" -or
    $null -ne (Get-SeedHeaderValue -Headers $headerFixture -Name "Missing"))
{
    throw "PowerShell 7 response-header arrays are not normalized to one wire value."
}

$errorRecordFixture = New-Object System.Management.Automation.ErrorRecord(
    (New-Object System.Exception("HTTP failure")), "seed-http-fixture",
    [System.Management.Automation.ErrorCategory]::InvalidResult, $null)
$errorRecordFixture.ErrorDetails = New-Object System.Management.Automation.ErrorDetails(
    '{"error":"invalid_client"}')
if ((Read-SeedErrorBody $errorRecordFixture) -ne '{"error":"invalid_client"}')
{
    throw "PowerShell 7 ErrorDetails problem bodies are not preserved for contract assertions."
}

$savedInvokeSeedApi = (Get-Item Function:Invoke-SeedApi).ScriptBlock
$savedGetSeedAccessToken = (Get-Item Function:Get-SeedAccessToken).ScriptBlock
$script:authReplayCalls = 0
function Invoke-SeedApi
{
    param($Context, $Method, $Path, $Body, $Token, $BasicCredential, $Header,
        [int[]] $AllowStatus, [int] $MaxAttempts = 4, [int] $TimeoutSec = 60)
    $script:authReplayCalls++
    if ($script:authReplayCalls -eq 1)
    {
        if ($AllowStatus -notcontains 401 -or $Token -ne "expired-token")
        {
            throw "Tenant API expiry probe did not use the current token and a captured 401."
        }
        return [pscustomobject]@{
            Status = 401; Ok = $false
            Json = [pscustomobject]@{
                properties = [pscustomobject]@{ code = "AUTH_TOKEN_EXPIRED" }
            }
        }
    }
    if ($Token -ne "refreshed-token" -or $AllowStatus -contains 401)
    {
        throw "Tenant API replay did not use the refreshed token and original status policy."
    }
    return [pscustomobject]@{ Status = 200; Ok = $true; Json = [pscustomobject]@{ id = "ok" } }
}
function Get-SeedAccessToken
{
    param([string] $Email, [string] $Password)
    if ($Email -ne "fixture@example.test" -or $Password -ne "local-test-password")
    {
        throw "Tenant API replay used the wrong in-memory login."
    }
    return "refreshed-token"
}
$script:SeedTenantLoginPasswords = @{ fixture = "local-test-password" }
$authReplayTenant = [ordered]@{
    Key = "fixture"; Email = "fixture@example.test"; CanonicalAlias = "fixture"
    AccessToken = "expired-token"
}
$authReplayResult = Invoke-SeedTenantApi -Tenant $authReplayTenant -Context "auth replay" `
    -Method GET -Route "/probe"
if (-not $authReplayResult.Ok -or $script:authReplayCalls -ne 2 -or
    $authReplayTenant.AccessToken -ne "refreshed-token")
{
    throw "Tenant API did not reauthenticate and replay exactly once on AUTH_TOKEN_EXPIRED."
}
Set-Item Function:Invoke-SeedApi -Value $savedInvokeSeedApi
Set-Item Function:Get-SeedAccessToken -Value $savedGetSeedAccessToken
$script:SeedTenantLoginPasswords = @{}

foreach ($scale in @("Fast", "Full"))
{
    $dataset = Get-SeedDataset -Scale $scale
    if ($dataset.Caps.Contracts -ne 100)
    {
        throw "Unexpected $scale Contract cap."
    }
    $definitionCounts = @($dataset.Tenants | ForEach-Object { $_.TenantAttributeDefinitions } |
        Sort-Object -Unique)
    if (($definitionCounts -join ",") -ne "0,1,2")
    {
        throw "$scale dataset does not cover zero, one, and two tenant attribute definitions."
    }
    if (@($dataset.ContractCatalog | Where-Object { [string]::IsNullOrWhiteSpace($_.AttributePointer) }).Count -ne 0)
    {
        throw "$scale Contract catalog has a missing inferred-attribute pointer."
    }
    if (@($dataset.ContractShares | Where-Object { $_.Contains("Status") -and $_.Status -eq "ENABLED" }).Count -eq 0 -or
        @($dataset.ContractShares | Where-Object { $_.Contains("Status") -and $_.Status -eq "DISABLED" }).Count -eq 0 -or
        @($dataset.ContractShares | Where-Object { $_.Contains("ExpectedConflict") -and $_.ExpectedConflict }).Count -ne 1)
    {
        throw "$scale dataset does not cover enabled, disabled, and rejected self Contract shares."
    }
    if (@($dataset.Tenants | Where-Object { $_.Sends -gt 0 -and $_.Contracts -eq 0 }).Count -ne 0)
    {
        throw "$scale dataset has a positive sender without an owned exact Contract version."
    }
    $attributeOps = @($dataset.PovCatalog | ForEach-Object { $_.AttributeOp } |
        Sort-Object -Unique)
    if (($attributeOps -join ",") -ne "eq,exists,in,is_missing,is_null" -or
        @($dataset.PovCatalog | Where-Object {
            $_.Contains("ContractPrefix") -or $_.Contains("SubjectPresent")
        }).Count -ne 0)
    {
        throw "$scale POV catalog does not freeze all five V2 attribute operators without legacy fields."
    }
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

    $domainFixtures = @($dataset.Tenants | ForEach-Object {
        if ($_.Contains("DomainAliases")) { $_.DomainAliases }
    })
    $domainStates = @($domainFixtures | ForEach-Object { $_.State } | Sort-Object)
    if ($domainFixtures.Count -ne 3 -or
        ($domainStates -join '|') -ne "EXPIRED|PUBLISHED|REQUESTED")
    {
        throw "$scale dataset does not preserve the exact published/requested/expired DOMAIN fixtures."
    }
}

$entryPointText = Get-Content -LiteralPath $entryPoint -Raw -Encoding UTF8
foreach ($required in @(
    'ARRAY[$expectedMigrations]::INT[]',
    "credential_expires_at",
    "ck__identity__credential_expiry_shape",
    "timestamp with time zone",
    "tenant_attribute_definition",
    "contract_version_id",
    "contract_share",
    "alias_domain_challenge",
    "fn_alias_domain_challenge_create",
    "fn_alias_domain_verify_publish",
    "fn_alias_vat_review",
    "outbox_document",
    "route_turn",
    "contract_sid",
    "Wait-SeedRouting"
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
$script:attributeDefinitionSequence = 0
$script:attributeDefinitionRequests = New-Object System.Collections.ArrayList
$script:contractSequence = 0
$script:contractVersionSequence = 0
$script:contractETags = @{}
$script:contractRequests = New-Object System.Collections.ArrayList
$script:contractShareSequence = 0
$script:contractShareStates = @{}
$script:contractShareRequests = New-Object System.Collections.ArrayList
$script:mappingRequests = New-Object System.Collections.ArrayList
$script:povSequence = 0
$script:povGrants = New-Object System.Collections.ArrayList
$script:povDefaults = New-Object System.Collections.ArrayList
$script:povRequests = New-Object System.Collections.ArrayList
$script:streamGrants = New-Object System.Collections.ArrayList
$script:streamPatches = New-Object System.Collections.ArrayList
$script:queueReadRequests = New-Object System.Collections.ArrayList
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
function Get-MockedContractSnapshot
{
    param($Tenant, $Body)
    $snapshot = New-Object System.Collections.ArrayList
    foreach ($binding in @($Body.tenant_attribute_bindings))
    {
        $definition = @($Tenant.AttributeDefinitions | Where-Object { $_.Key -eq $binding.key })[0]
        [void] $snapshot.Add([pscustomobject][ordered]@{
            scope = "TENANT"; key = $definition.Key; description = $definition.Description
            kind = $definition.Kind; enum_values = $definition.EnumValues
            required = $definition.Required; nullable = $definition.Nullable
            source = $binding.source; pointer = $null
        })
    }
    foreach ($attribute in @($Body.attributes))
    {
        $pointer = $null
        if ($attribute.PSObject.Properties.Name -contains "pointer")
        {
            $pointer = $attribute.pointer
        }
        [void] $snapshot.Add([pscustomobject][ordered]@{
            scope = "CONTRACT"; key = $attribute.key; description = $attribute.description
            kind = $attribute.kind; enum_values = $attribute.enum_values
            required = $attribute.required; nullable = $attribute.nullable
            source = $attribute.source; pointer = $pointer
        })
    }
    return $snapshot.ToArray()
}
function New-MockedContractResponse
{
    param($Tenant, $Body, [string] $ContractId, [string] $Method, [string] $Route, [int] $Status)
    $versionId = "contract-version-$($script:contractVersionSequence)"
    $script:contractETags[$ContractId] = '"{0}"' -f $versionId
    [void] $script:contractRequests.Add([pscustomobject]@{ Method = $Method; Route = $Route; Body = $Body })
    return [pscustomobject]@{
        Ok = $true; Status = $Status; ETag = $script:contractETags[$ContractId]
        Json = [pscustomobject]@{
            id = $ContractId; version_id = $versionId; public_version = $Body.public_version
            normalized_name = $Body.name.ToLowerInvariant()
            attributes = @(Get-MockedContractSnapshot -Tenant $Tenant -Body $Body)
        }
    }
}
function Invoke-SeedTenantApi
{
    param($Tenant, [string] $Context, [string] $Method, [string] $Route, $Body,
        [hashtable] $Header, [int[]] $AllowStatus, [int] $MaxAttempts = 4, [int] $TimeoutSec = 60)
    if ($Method -eq "POST" -and $Route -eq "/aliases/" -and $Body.type -eq "DOMAIN")
    {
        if ($Context -eq "claimed DOMAIN proof")
        {
            return [pscustomobject]@{ Ok = $false; Status = 409; Json = [pscustomobject]@{
                properties = [pscustomobject]@{ code = "ALIAS_ALREADY_CLAIMED" }
                detail = "This alias is already verified for a tenant. If you believe it was verified incorrectly, contact support."
            } }
        }
        return [pscustomobject]@{ Ok = $true; Status = 201; Json = [pscustomobject]@{
            id = "domain-id"; type = "DOMAIN"; value = $Body.value; status = "REQUESTED"
            verification = [pscustomobject]@{
                record_type = "TXT"
                record_name = "_schemalane-challenge.$($Body.value)"
                record_value = "schemalane-domain-verification=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
                expires_at = "2027-05-01T00:00:00Z"
            }
        } }
    }
    if ($Method -eq "POST" -and $Route -eq "/attribute-definitions/")
    {
        $script:attributeDefinitionSequence++
        [void] $script:attributeDefinitionRequests.Add($Body)
        return [pscustomobject]@{
            Ok = $true; Status = 201; ETag = ('"attribute-version-{0}"' -f $script:attributeDefinitionSequence)
            Json = [pscustomobject]@{
                stable_id = "attribute-stable-$($script:attributeDefinitionSequence)"
                version_id = "attribute-version-$($script:attributeDefinitionSequence)"
                key = $Body.key; description = $Body.description
                kind = $Body.kind; enum_values = $Body.enum_values
                required = $Body.required; nullable = $Body.nullable
            }
        }
    }
    if ($Route -eq "/contracts/" -and $Method -eq "POST")
    {
        $script:contractSequence++
        $script:contractVersionSequence++
        $contractId = "contract-stable-$($script:contractSequence)"
        return New-MockedContractResponse -Tenant $Tenant -Body $Body -ContractId $contractId -Method $Method -Route $Route -Status 201
    }
    if ($Method -eq "PATCH" -and $Route -match '^/contracts/([^/]+)$')
    {
        $contractId = $Matches[1]
        if (-not $script:contractETags.ContainsKey($contractId) -or $Header["If-Match"] -ne $script:contractETags[$contractId])
        {
            throw "Contract edit of '$contractId' did not use the id and the last ETag."
        }
        $script:contractVersionSequence++
        return New-MockedContractResponse -Tenant $Tenant -Body $Body -ContractId $contractId -Method $Method -Route $Route -Status 200
    }
    if ($Method -eq "POST" -and $Route -eq "/mappings/")
    {
        [void] $script:mappingRequests.Add([pscustomobject]@{ Tenant = $Tenant.Key; Body = $Body })
        return [pscustomobject]@{
            Ok = $true; Status = 201; ETag = '"mapping-version"'
            Json = [pscustomobject]@{
                id = "mapping-$($script:mappingRequests.Count)"
                can_raise = (ConvertTo-Json $Body -Depth 20).Contains('"RAISE"')
            }
        }
    }
    if ($Method -eq "PUT" -and $Route -match '^/contracts/([^/]+)/shares/([^/]+)$')
    {
        $contractId = $Matches[1]
        $granteeTenantId = $Matches[2]
        [void] $script:contractShareRequests.Add([pscustomobject]@{
            Method = $Method; Route = $Route; Header = $Header; Body = $Body
        })
        if ($granteeTenantId -eq [string] $Tenant.TenantId)
        {
            return [pscustomobject]@{ Ok = $false; Status = 409; ETag = $null; Json = $null }
        }
        if ($null -eq $Header -or $Header["If-None-Match"] -ne "*")
        {
            throw "Contract-share create omitted literal If-None-Match *."
        }
        $script:contractShareSequence++
        $etag = '"contract-share-version-{0}"' -f $script:contractShareSequence
        $state = [pscustomobject]@{
            ContractId = $contractId; GranteeTenantId = $granteeTenantId
            Status = "ENABLED"; ETag = $etag
        }
        $script:contractShareStates[$Route] = $state
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = $etag; Json = $state }
    }
    if ($Method -eq "PATCH" -and $Route -match '^(/contracts/[^/]+/shares/[^/]+)/status$')
    {
        $resourceRoute = $Matches[1]
        [void] $script:contractShareRequests.Add([pscustomobject]@{
            Method = $Method; Route = $Route; Header = $Header; Body = $Body
        })
        if (-not $script:contractShareStates.ContainsKey($resourceRoute))
        {
            throw "Contract-share status patch has no created resource."
        }
        $prior = $script:contractShareStates[$resourceRoute]
        if ($null -eq $Header -or $Header["If-Match"] -ne $prior.ETag)
        {
            throw "Contract-share status patch did not use the exact create ETag."
        }
        $script:contractShareSequence++
        $etag = '"contract-share-version-{0}"' -f $script:contractShareSequence
        $state = [pscustomobject]@{
            ContractId = $prior.ContractId; GranteeTenantId = $prior.GranteeTenantId
            Status = $Body.status; ETag = $etag
        }
        $script:contractShareStates[$resourceRoute] = $state
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = $etag; Json = $state }
    }
    if ($Method -eq "GET" -and $Route -eq "/queue-partitions/") {
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{
            items = @("default", "system/errors", "sent", "received", "cc") | ForEach-Object { [pscustomobject]@{ path = $_; id = "partition-$_" } }
        } }
    }
    if ($Method -eq "POST" -and $Route -eq "/povs/")
    {
        if (-not $Body.contract_id) { throw "POV seed must name its document type" }
        if (-not $Body.partition_id -or $Body.ContainsKey("tenant_role")) { throw "POV seed must subscribe to its resolved partition" }
        $script:povSequence++
        [void] $script:povRequests.Add([pscustomobject]@{ Method = $Method; Route = $Route; Body = $Body })
        return [pscustomobject]@{
            Ok = $true; Status = 201
            Json = [pscustomobject]@{ id = "pov-$($script:povSequence)" }
        }
    }
    if ($Method -eq "PUT" -and $Route -match '^/identities/([^/]+)/povs/([^/]+)$')
    {
        [void] $script:povGrants.Add("$($Matches[1])|$($Matches[2])")
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = '"grant"'; Json = [pscustomobject]@{} }
    }
    if ($Method -eq "PATCH" -and $Route -match '^/identities/([^/]+)/povs/([^/]+)/default$')
    {
        if (-not $Body.is_default -or $Header["If-Match"] -ne '"grant"') { throw "POV default must use the grant ETag" }
        [void] $script:povDefaults.Add("$($Matches[1])|$($Matches[2])")
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{} }
    }
    if ($Method -eq "GET" -and $Route -match '^/documents/pov\?id=([^&]+)&advance_cursor=false$')
    {
        $povId = [Uri]::UnescapeDataString($Matches[1])
        [void] $script:queueReadRequests.Add($Route)
        return [pscustomobject]@{
            Ok = $true; Status = 200
            Json = [pscustomobject]@{ pov_id = $povId; has_more = $false }
        }
    }
    if ($Method -eq "GET" -and $Route -match '^/documents/pov\?advance_cursor=(true|false)$')
    {
        [void] $script:queueReadRequests.Add($Route)
        return [pscustomobject]@{
            Ok = $true; Status = 200
            Json = [pscustomobject]@{ pov_id = $Tenant.DefaultPovId; has_more = $false }
        }
    }
    if ($Method -eq "GET" -and $Route -eq "/streams/")
    {
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{
            items = @("Copied to you", "Inbox", "Sent") | ForEach-Object { [pscustomobject]@{ id = "stream-$_" } }
        } }
    }
    if ($Method -eq "GET" -and $Route -match '^/streams/stream-(.+)$')
    {
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = '"stream"'; Json = [pscustomobject]@{
            id = "stream-$($Matches[1])"; display_name = $Matches[1]; description = "fixture"
            to_datetime = "9999-01-01T00:00:00Z"; partition_id = "partition-$($Matches[1])"
        } }
    }
    if ($Method -eq "PATCH" -and $Route -match '^/streams/(stream-.+)$')
    {
        if ($Header["If-Match"] -ne '"stream"' -or -not $Body.partition_id -or $null -eq $Body.starts)
        {
            throw "Stream PATCH must use the current ETag, keep the partition and send starts"
        }
        [void] $script:streamPatches.Add($Matches[1])
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{} }
    }
    if ($Method -eq "PUT" -and $Route -match '^/identities/([^/]+)/streams/([^/]+)$')
    {
        [void] $script:streamGrants.Add("$($Matches[1])|$($Matches[2])")
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = '"grant"'; Json = [pscustomobject]@{} }
    }
    if ($Method -eq "GET" -and $Route -match '^/documents/stream\?(?:id=([^&]+)&)?advance_cursor=(?:true|false)$')
    {
        $streamId = if ($Matches[1]) { [Uri]::UnescapeDataString($Matches[1]) } else { $Tenant.DefaultStreamId }
        [void] $script:queueReadRequests.Add($Route)
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{ stream_id = $streamId; has_more = $false } }
    }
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

$script:documentBodies = New-Object System.Collections.ArrayList
$script:documentExpiryFixture = $false
$script:documentExpiryCalls = 0
$script:documentExpiryKeys = New-Object System.Collections.ArrayList
$script:documentRejectFixture = $false
function Invoke-SeedDocumentHttp
{
    param($Client, $Tenant, $Body, [string] $IdempotencyKey)
    if ([string]::IsNullOrWhiteSpace($IdempotencyKey)) { throw "Document mock received no idempotency key." }
    if ($script:documentRejectFixture)
    {
        return [pscustomobject]@{
            Ok = $false; Status = 422; ErrorCode = "DOCUMENT_FIXTURE_REJECTED"
            ErrorBody = '{"properties":{"code":"DOCUMENT_FIXTURE_REJECTED"}}'
        }
    }
    if ($script:documentExpiryFixture)
    {
        $script:documentExpiryCalls++
        [void] $script:documentExpiryKeys.Add($IdempotencyKey)
        if ($script:documentExpiryCalls -eq 1)
        {
            if ($Tenant.AccessToken -ne "expired-document-token")
            {
                throw "Document expiry fixture did not use the current token."
            }
            return [pscustomobject]@{
                Ok = $false; Status = 401; ErrorCode = "AUTH_TOKEN_EXPIRED"
            }
        }
        if ($Tenant.AccessToken -ne "offline-access-token")
        {
            throw "Document expiry replay did not use the refreshed token."
        }
    }
    [void] $script:documentBodies.Add($Body)
    return [pscustomobject]@{ Ok = $true; Status = 201; Json = [pscustomobject]@{} }
}
function Get-SeedAccessToken
{
    param([string] $Email, [string] $Password)
    if ([string]::IsNullOrWhiteSpace($Email) -or [string]::IsNullOrWhiteSpace($Password))
    {
        throw "Offline login mock received an empty credential."
    }
    return "offline-access-token"
}

function New-FeatureSeedTenant
{
    param(
        [string] $Key,
        [int] $DefinitionCount,
        [int] $ContractVersionCount,
        [string] $TenantId = "$Key-tenant"
    )
    return [ordered]@{
        Key = $Key
        DisplayName = "$Key tenant"
        TenantId = $TenantId
        Email = "$Key@example.test"
        AdminIdentityId = "$Key-admin"
        DocsRoleId = "$Key-docs-role"
        CanonicalAlias = "$Key`:canonical"
        DefaultPovId = $null
        DefaultStreamId = $null
        ReceivedTypes = @{ RECIPIENT = @{}; CC = @{} }
        Definition = [ordered]@{
            TenantAttributeDefinitions = $DefinitionCount
            Contracts = $ContractVersionCount
            Povs = 0
        }
        AttributeDefinitions = New-Object System.Collections.ArrayList
        Povs = New-Object System.Collections.ArrayList
        Streams = New-Object System.Collections.ArrayList
        Roles = New-Object System.Collections.ArrayList
        Identities = New-Object System.Collections.ArrayList
        Contracts = New-Object System.Collections.ArrayList
        ContractVersions = New-Object System.Collections.ArrayList
        ContractShares = New-Object System.Collections.ArrayList
        Mappings = New-Object System.Collections.ArrayList
        CapHits = New-Object System.Collections.ArrayList
    }
}

$featureTenant = New-FeatureSeedTenant -Key "feature" -DefinitionCount 2 -ContractVersionCount 6
Add-SeedTenantAttributeDefinitions -Tenant $featureTenant
Add-SeedContracts -Tenant $featureTenant -Random (New-SeedRandom 101)
foreach ($request in @($script:attributeDefinitionRequests))
{
    if (($request.Keys -join ",") -ne "key,description,kind,enum_values,required,nullable" -or
        [string]::IsNullOrWhiteSpace([string] $request.description))
    {
        throw "Tenant attribute definition request does not contain the exact described contract."
    }
}
if ($featureTenant.AttributeDefinitions.Count -ne 2 -or
    $featureTenant.Contracts.Count -ne 2 -or
    $featureTenant.ContractVersions.Count -ne 6 -or
    @($featureTenant.Contracts | Where-Object { $_.Versions.Count -ne 3 }).Count -ne 0)
{
    throw "Tenant definitions or Contract accounting is not exact."
}

$featureContractRequests = @($script:contractRequests)
if ($featureContractRequests.Count -ne 7 -or
    (@($featureContractRequests | Where-Object { $_.Method -eq "POST" } |
        ForEach-Object { $_.Body.public_version }) -join ",") -ne "1,2,3,1,2,3" -or
    @($featureContractRequests | Where-Object { $_.Method -eq "PATCH" -and $_.Body.status -eq "ENABLED" }).Count -ne 1)
{
    throw "Expected three public versions of two names plus one edit."
}
foreach ($request in $featureContractRequests)
{
    $expectedKeys = "name,public_version,description,schema,tenant_attribute_bindings,attributes"
    if ($request.Method -eq "PATCH") { $expectedKeys += ",status" }
    if (($request.Body.Keys -join ",") -ne $expectedKeys -or
        @($request.Body.tenant_attribute_bindings).Count -ne 2 -or
        @($request.Body.attributes).Count -ne 3)
    {
        throw "Contract request is not the exact full snapshot representation."
    }
    $attributeKeys = @($request.Body.attributes | ForEach-Object { $_.key })
    if (($attributeKeys -join ",") -ne "document_no,purpose,comment")
    {
        throw "Contract-local attribute order is not canonical."
    }
    $documentNumber = @($request.Body.attributes | Where-Object { $_.key -eq "document_no" })[0]
    $purpose = @($request.Body.attributes | Where-Object { $_.key -eq "purpose" })[0]
    $comment = @($request.Body.attributes | Where-Object { $_.key -eq "comment" })[0]
    if (@($request.Body.attributes | Where-Object {
            [string]::IsNullOrWhiteSpace([string] $_.description)
        }).Count -ne 0 -or
        $documentNumber.source -ne "JSON_POINTER" -or
        [string]::IsNullOrWhiteSpace($documentNumber.pointer) -or
        -not $documentNumber.required -or
        $purpose.source -ne "MANUAL" -or -not $purpose.required -or
        $comment.source -ne "MANUAL" -or -not $comment.nullable)
    {
        throw "Contract snapshot does not cover inferred, required manual, and nullable manual attributes."
    }
}
if (@($featureContractRequests | Where-Object { $_.Body.public_version -gt 1 } |
        Where-Object { @($_.Body.attributes[1].enum_values).Count -ne 4 }).Count -ne 0)
{
    throw "A new public version did not receive its own attributes."
}

$zeroCatalogTenant = New-FeatureSeedTenant -Key "zero" -DefinitionCount 0 -ContractVersionCount 1
$beforeZeroContract = $script:contractRequests.Count
Add-SeedTenantAttributeDefinitions -Tenant $zeroCatalogTenant
Add-SeedContracts -Tenant $zeroCatalogTenant -Random (New-SeedRandom 102)
$zeroRequest = $script:contractRequests[$beforeZeroContract]
if ($zeroCatalogTenant.AttributeDefinitions.Count -ne 0 -or
    @($zeroRequest.Body.tenant_attribute_bindings).Count -ne 0)
{
    throw "Zero-definition tenant did not emit an exact empty binding list."
}

$capTenant = New-FeatureSeedTenant -Key "cap" -DefinitionCount 2 -ContractVersionCount 100
Add-SeedTenantAttributeDefinitions -Tenant $capTenant
Add-SeedContracts -Tenant $capTenant -Random (New-SeedRandom 103)
if ($capTenant.ContractVersions.Count -ne 100 -or $capTenant.Contracts.Count -ne 94)
{
    throw "Contract cap fixture is not exactly 100 Contracts across 94 names."
}

$contractShareTenants = [ordered]@{
    feature = $featureTenant
    zero = $zeroCatalogTenant
    cap = $capTenant
}
$contractShareDataset = [ordered]@{
    ContractShares = @(
        @{ Owner = "feature"; Grantee = "zero"; VersionOrdinal = 0; Status = "ENABLED" },
        @{ Owner = "feature"; Grantee = "cap"; VersionOrdinal = -1; Status = "DISABLED" },
        @{ Owner = "feature"; Grantee = "feature"; VersionOrdinal = 0; ExpectedConflict = $true }
    )
}
$contractShareRecords = @(Add-SeedContractShares -Tenants $contractShareTenants -Dataset $contractShareDataset)
if ($contractShareRecords.Count -ne 3 -or $featureTenant.ContractShares.Count -ne 2 -or
    @($contractShareRecords | Where-Object { $_.Status -eq "ENABLED" }).Count -ne 1 -or
    @($contractShareRecords | Where-Object { $_.Status -eq "DISABLED" }).Count -ne 1 -or
    @($contractShareRecords | Where-Object { $_.Status -eq "REJECTED_SELF_SHARE" }).Count -ne 1)
{
    throw "Contract-share fixtures did not retain enabled, disabled, and rejected-self outcomes."
}
if ($script:contractShareRequests.Count -ne 4 -or
    @($script:contractShareRequests | Where-Object { $_.Method -eq "PUT" }).Count -ne 3 -or
    @($script:contractShareRequests | Where-Object { $_.Method -eq "PATCH" }).Count -ne 1)
{
    throw "Contract-share API intent count is not three creates plus one exact status patch."
}
$disabledSharePatch = @($script:contractShareRequests | Where-Object { $_.Method -eq "PATCH" })[0]
if ($disabledSharePatch.Body.status -ne "DISABLED" -or
    [string]::IsNullOrWhiteSpace($disabledSharePatch.Header["If-Match"]))
{
    throw "Disabled Contract share omitted its exact conditional status mutation."
}
$expectedExactIds = @($featureTenant.ContractVersions[0].Id, $featureTenant.ContractVersions[-1].Id)
$persistedExactIds = @($contractShareRecords | Where-Object { -not $_.ExpectedConflict } |
    ForEach-Object { $_.ContractId })
if (($persistedExactIds -join ",") -ne ($expectedExactIds -join ","))
{
    throw "Contract shares did not use the Contract ids."
}

Add-SeedMappings -Tenants $contractShareTenants -ShareRecords $contractShareRecords
$fromPartner = @($script:mappingRequests | Where-Object { $_.Tenant -eq "zero" })
$raising = @($script:mappingRequests | Where-Object { $_.Body.on_raise })
if ($featureTenant.Mappings.Count -ne 2 -or $capTenant.Mappings.Count -ne 4 -or
    $fromPartner.Count -ne 1 -or
    $fromPartner[0].Body.source_contract_id -ne $featureTenant.ContractVersions[0].Id -or
    $fromPartner[0].Body.target_contract_id -ne $zeroCatalogTenant.ContractVersions[0].Id -or
    $fromPartner[0].Body.attributes.Contains("region") -or
    $raising.Count -ne 1 -or $raising[0].Body.on_raise -ne "REPORT")
{
    throw "Mappings do not cover a version upgrade, one that can raise and the Contract of a partner."
}

$featureTenant["AccessToken"] = "offline-token"
$recipientTenant = [ordered]@{
    Key = "receiver"; CanonicalAlias = "receiver:canonical"; TenantId = "receiver-tenant"
    ReceivedTypes = @{ RECIPIENT = @{}; CC = @{} }
}
$documentTenants = [ordered]@{ feature = $featureTenant; receiver = $recipientTenant }
$documentDataset = [ordered]@{ TrafficWeights = @{ feature = @{ receiver = 1 } } }
$documentResult = Invoke-SeedDocumentChunk -Tenant $featureTenant -Tenants $documentTenants `
    -Dataset $documentDataset -Seed 104 -StartOrdinal 0 -Count 12
if ($documentResult.Sent -ne 12 -or $script:documentBodies.Count -ne 12)
{
    throw "Offline exact-Contract Document chunk did not persist all 12 mocked sends."
}
$script:documentExpiryFixture = $true
$featureTenant.AccessToken = "expired-document-token"
$expiryResult = Invoke-SeedDocumentChunk -Tenant $featureTenant -Tenants $documentTenants `
    -Dataset $documentDataset -Seed 105 -StartOrdinal 12 -Count 1 -Password "local-test-password"
if ($expiryResult.Sent -ne 1 -or $script:documentExpiryCalls -ne 2 -or
    $script:documentExpiryKeys[0] -ne $script:documentExpiryKeys[1] -or
    $featureTenant.AccessToken -ne "offline-access-token")
{
    throw "Document chunk did not refresh and idempotently replay exactly once on AUTH_TOKEN_EXPIRED."
}
$script:documentExpiryFixture = $false
$script:documentRejectFixture = $true
$documentRejectCaught = $false
try
{
    [void] (Invoke-SeedDocumentChunk -Tenant $featureTenant -Tenants $documentTenants `
        -Dataset $documentDataset -Seed 106 -StartOrdinal 13 -Count 1 -Password "local-test-password")
}
catch
{
    $documentRejectCaught = $_.Exception.Message -match "DOCUMENT_FIXTURE_REJECTED"
}
if (-not $documentRejectCaught)
{
    throw "Document chunk silently accepted a rejected configured volume send."
}
$script:documentRejectFixture = $false
if ((($recipientTenant.ReceivedTypes.RECIPIENT.Values | Measure-Object -Sum).Sum) -ne 13)
{
    throw "Document chunk did not record the received type of every accepted send."
}
$ownedExactIds = @($featureTenant.ContractVersions | ForEach-Object { $_.Id })
$currentExactIds = @($featureTenant.Contracts | ForEach-Object { $_.Versions[-1].Id })
$sentExactIds = New-Object System.Collections.ArrayList
$explicitNullSeen = $false
$missingOptionalSeen = $false
$manualStringSeen = $false
foreach ($body in $script:documentBodies)
{
    if (($body.Keys -join ",") -ne
        "recipients,cc,contract_id,attributes,data,delivery_guarantee" -or
        $body.Contains("subject") -or $body.Contains("contract") -or $body.Contains("sender") -or
        $body.contract_id -notin $ownedExactIds)
    {
        throw "Document body is not the exact owner-controlled subject-free envelope."
    }
    $inferredValue = @(
        "numero", "numero_ordine", "numero_ddt", "cmr", "mrn", "lotto", "protocollo", "ordine_riferimento"
    ) | ForEach-Object {
        if ($body.data.ContainsKey($_)) { [string] $body.data[$_] }
    } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($inferredValue) -or
        $inferredValue -notmatch '^(?! )(?!.* $)[-A-Za-z0-9._~ ]{1,50}$')
    {
        throw "Generated document_no does not satisfy the published attribute-value grammar."
    }
    [void] $sentExactIds.Add($body.contract_id)
    if (-not $body.attributes.Contains("purpose") -or
        $body.attributes.purpose -notin @("STANDARD", "EXPRESS", "AUDIT") -or
        $body.attributes.Contains("document_no"))
    {
        throw "Document manual map omitted required enum purpose or overrode inferred document_no."
    }

    if ($body.attributes.Contains("comment"))
    {
        if ($null -eq $body.attributes.comment) { $explicitNullSeen = $true }
        else { $manualStringSeen = $true }
    }
    else { $missingOptionalSeen = $true }

    $contractVersion = @($featureTenant.ContractVersions |
        Where-Object { $_.Id -eq $body.contract_id })[0]
    $template = @($script:SeedContractCatalog |
        Where-Object { $_.Name -eq $contractVersion.TemplateName })[0]
    $pointerField = $template.AttributePointer.Substring(1)
    if (-not $body.data.ContainsKey($pointerField))
    {
        throw "Document payload cannot infer required document_no through '$($template.AttributePointer)'."
    }
}
if (-not $explicitNullSeen -or -not $missingOptionalSeen -or -not $manualStringSeen -or
    @($sentExactIds | Where-Object { $_ -notin $currentExactIds }).Count -eq 0)
{
    throw "Document chunk missed nullable, missing-optional, manual-string, or old-version coverage."
}

$featureTenant.Definition["Povs"] = $script:SeedPovCatalog.Count + 1
$featureTenant.ReceivedTypes.RECIPIENT["rare-received-type"] = 1
$featureTenant.ReceivedTypes.RECIPIENT["busy-received-type"] = 9
$shareRecord = [pscustomobject]@{
    Kind = "IDENTITY"; IdentityId = "foreign-identity"; GranteeKey = "feature"; Grant = $true; Pov = $null; Stream = $null
}
Invoke-SeedPhasePovs -Tenants ([ordered]@{ feature = $featureTenant }) -ShareRecords @($shareRecord)
$firstPov = $featureTenant.Povs[0].Id
if (($script:povDefaults -join ",") -ne "feature-admin|$firstPov" -or $featureTenant.DefaultPovId -ne $firstPov -or
    @($script:povGrants | Where-Object { $_ -like "feature-admin|*" }).Count -ne $featureTenant.Povs.Count -or
    $script:povGrants -notcontains "foreign-identity|$firstPov" -or $shareRecord.Pov -ne $featureTenant.Povs[0].Name)
{
    throw "POV phase did not grant every POV, set one default, and grant the shared identity."
}
if ($featureTenant.DefaultStreamId -ne "stream-Inbox" -or $script:streamPatches.Count -ne 3 -or
    $script:streamGrants -notcontains "foreign-identity|stream-Inbox" -or $shareRecord.Stream -ne "Inbox" -or
    $script:streamGrants.Count -ne ([Math]::Min(5, $featureTenant.Identities.Count) + 1))
{
    throw "Stream phase did not open the three starting Streams and grant the Inbox to own and shared identities."
}
$emptyTenant = New-FeatureSeedTenant -Key "empty" -DefinitionCount 0 -ContractVersionCount 0
Add-SeedPovs -Tenant $emptyTenant
Add-SeedPovGrants -Tenant $emptyTenant
if ($emptyTenant.Povs.Count -ne 0 -or $null -ne $emptyTenant.DefaultPovId)
{
    throw "A tenant without configured POVs must stay empty."
}
$derivedPovs = @($script:povRequests | Where-Object { $_.Body.include_mappable })
$typedPovs = @($script:povRequests | Where-Object { -not $_.Body.include_mappable })
if ($derivedPovs.Count -ne 1 -or -not $derivedPovs[0].Body.convert_to_target -or
    @($featureTenant.Mappings | Where-Object { $_.target_contract_id -eq $derivedPovs[0].Body.contract_id }).Count -eq 0)
{
    throw "POV seed did not create one converting POV on a Contract that has mappings."
}
if ($featureTenant.Povs.Count -ne $featureTenant.Definition["Povs"] -or
    $typedPovs.Count -ne $script:SeedPovCatalog.Count)
{
    throw "POV seed did not create every V2 filter template."
}
$seenAttributeOps = New-Object System.Collections.ArrayList
$partitionTypes = @{ "partition-received" = @("busy-received-type", "rare-received-type"); "partition-sent" = $ownedExactIds; "partition-cc" = $ownedExactIds }
if ($script:povRequests[0].Body.contract_id -ne "busy-received-type")
{
    throw "The first received POV does not read the busiest received type."
}
foreach ($request in $typedPovs)
{
    if ($request.Body.convert_to_target -ne $false) { throw "A typed POV must not convert." }
    if ($request.Body.contract_id -notin $partitionTypes[$request.Body.partition_id])
    {
        throw "POV type is neither owned nor received by the tenant."
    }
    $filter = $request.Body.filter
    foreach ($leaf in @($filter.and))
    {
        if (-not $leaf.Contains("attribute") -or
            $leaf.attribute -notin @("purpose", "comment") -or
            $leaf.op -notin @("eq", "in", "exists", "is_missing", "is_null"))
        {
            throw "POV attribute leaf is outside the exact V2 seed contract."
        }
        [void] $seenAttributeOps.Add($leaf.op)
        if ($leaf.op -in @("eq", "in"))
        {
            if (-not $leaf.Contains("value")) { throw "POV comparison leaf omitted its value." }
        }
        elseif ($leaf.Contains("value"))
        {
            throw "POV unary attribute leaf unexpectedly contains a value."
        }
    }
}
$expectedOps = @("eq", "exists", "in", "is_missing", "is_null")
if ((@($seenAttributeOps | Sort-Object -Unique) -join ",") -ne ($expectedOps -join ","))
{
    throw "POV seed did not cover all five attribute operators."
}
$povJson = ConvertTo-SeedJson @($script:povRequests | ForEach-Object { $_.Body.filter })
if ($povJson -match '"field":"(doc_contract|doc_subject)"' -or $povJson -match '"subject"')
{
    throw "POV seed retained a text Contract or document-subject field."
}

$script:queueReadRequests.Clear()
Invoke-SeedPhaseReads -Tenants ([ordered]@{ feature = $featureTenant }) `
    -Password "local-test-password" -MaxPagesPerPov 1
$customQueueProbes = @($script:queueReadRequests | Where-Object { $_ -like "*/pov?id=*" })
if ($customQueueProbes.Count -ne $featureTenant.Povs.Count -or
    @($script:queueReadRequests | Where-Object { $_ -like "*/stream?id=*" }).Count -ne 3 -or
    $script:queueReadRequests.Count -ne ($featureTenant.Povs.Count + 3 + 2))
{
    throw "Queue phase did not evaluate every custom V2 POV and Stream plus both default assignments."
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

$domainTenant = [ordered]@{
    Key = "domain"; TenantId = 41; Aliases = New-Object System.Collections.ArrayList
    PublishedAddresses = New-Object System.Collections.ArrayList
    CapHits = New-Object System.Collections.ArrayList
    Definition = [ordered]@{
        Aliases = 2
        DomainAliases = @(@{ Value = "requested.example.test"; State = "REQUESTED" })
        EmailAliases = @()
        VatId = $null
    }
}
Add-SeedAliases -Tenant $domainTenant -Random (New-SeedRandom 1)
$storedDomain = @($domainTenant.Aliases)[0]
if ($domainTenant.Aliases.Count -ne 1 -or $storedDomain.Type -ne "DOMAIN" -or
    $storedDomain.State -ne "REQUESTED" -or
    $storedDomain.RecordName -ne "_schemalane-challenge.requested.example.test" -or
    $storedDomain.PSObject.Properties["record_value"])
{
    throw "DOMAIN create parsing retained the wrong metadata or leaked its one-time record value."
}

$script:claimCountCalls = 0
function Invoke-SeedSql
{
    param([string] $Sql, [switch] $Quiet)
    if ($Sql -like "*fn_alias_registry_resolve*") { return "99" }
    if ($Sql -notlike "*alias_domain_challenge*") { throw "Unexpected DOMAIN SQL proof." }
    $script:claimCountCalls++
    return "0|0"
}
$claimant = [ordered]@{ Key = "claimant"; TenantId = 99; CanonicalAlias = "claimant" }
Assert-SeedClaimedDomainRejected -Claimant $claimant -Domain "verified.example.test"
if ($script:claimCountCalls -ne 2)
{
    throw "Claimed DOMAIN proof did not close-loop both before and after row counts."
}

$phaseText = Get-Content -LiteralPath (Join-Path $seedRoot "Seed-Phases.ps1") -Raw -Encoding UTF8
foreach ($required in @(
    "ARRAY[(SELECT challenge.challenge_hash",
    "ALTER TABLE de_schema.alias_domain_challenge NO FORCE ROW LEVEL SECURITY",
    "ALTER TABLE de_schema.alias_domain_challenge FORCE ROW LEVEL SECURITY",
    "challenge.expires_at <= NOW()",
    "ALIAS_ALREADY_CLAIMED",
    "Remove-Variable -Name oneTimeRecordValue"
))
{
    if (-not $phaseText.Contains($required)) { throw "DOMAIN seed contract omitted '$required'." }
}

$tenant = [ordered]@{
    Key = "fixture"; DisplayName = "Fixture"; Type = "COMPANY"; TenantId = 1
    Email = "fixture@example.test"
    Definition = [ordered]@{ Note = "fixture" }
    CanonicalAlias = "fixture"; DefaultPovId = "pov"; DefaultStreamId = "stream"; AdminRoleId = "role"
    Aliases = @([pscustomobject]@{
        Id = "domain-id"; Type = "DOMAIN"; Value = "requested.example.test"
        State = "REQUESTED"; RecordName = "_schemalane-challenge.requested.example.test"
        ChallengeExpiresAt = "2027-05-01T00:00:00Z"
    }); Roles = @(); Povs = @(); Streams = @(); Groups = @(); CapHits = @()
    Contracts = @($featureTenant.Contracts[0])
    ContractVersions = @($featureTenant.ContractVersions[0])
    ContractShares = @($featureTenant.ContractShares[0])
    Mappings = @($featureTenant.Mappings[0])
    AttributeDefinitions = @($featureTenant.AttributeDefinitions[0])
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
    Export-SeedManifest -Tenants $tenants -ShareRecords $contractShareRecords -Password "local-test-password" `
        -Path $temporaryManifest -BaseUrl "http://localhost:8080/api" | Out-Null
    $manifestText = Get-Content -LiteralPath $temporaryManifest -Raw -Encoding UTF8
    $manifest = $manifestText | ConvertFrom-Json
    $accounts = @($manifest.tenants[0].service_accounts)
    if ($accounts.Count -ne 2 -or $accounts[0].method -ne "API_KEY" -or
        $accounts[1].method -ne "OAUTH2" -or
        ([DateTimeOffset] $accounts[0].credential_expires_at).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss'Z'") -ne
            "2027-01-01T00:00:00Z")
    {
        throw "Manifest service-account projection is not exact."
    }
    if ($manifestText -match '"(api_key|client_secret)"\s*:')
    {
        throw "Manifest contains a raw machine-credential field."
    }
    $domainProjection = @($manifest.tenants[0].domain_aliases)
    if ($domainProjection.Count -ne 1 -or $domainProjection[0].state -ne "REQUESTED" -or
        $domainProjection[0].record_name -ne "_schemalane-challenge.requested.example.test" -or
        $manifestText -match '"record_value"\s*:' -or
        $manifestText.Contains("schemalane-domain-verification="))
    {
        throw "Manifest DOMAIN projection is incomplete or contains one-time verification material."
    }
    if ($manifest.tenants[0].contract_versions[0].id -ne $featureTenant.ContractVersions[0].Id -or
        $manifest.tenants[0].attribute_definitions[0].stable_id -ne
            $featureTenant.AttributeDefinitions[0].StableId -or
        $manifest.tenants[0].counts.contracts -ne 1 -or
        $manifest.tenants[0].counts.contract_lineages -ne 1 -or
        $manifest.tenants[0].counts.mappings -ne 1 -or
        $manifest.tenants[0].mappings[0].source_contract_id -ne $featureTenant.ContractVersions[0].Id -or
        @($manifest.shares | Where-Object { $_.Kind -eq "CONTRACT" }).Count -ne 3)
    {
        throw "Manifest omitted exact Contract versions, tenant definitions, or Contract-share outcomes."
    }
}
finally
{
    if (Test-Path -LiteralPath $temporaryManifest)
    {
        Remove-Item -LiteralPath $temporaryManifest -Force
    }
}

Write-Host "Seed contract tests passed: syntax, IPv4 loopback routing, exact migration inventory and DOMAIN guards, zero-to-two tenant definitions, public Contract versions and one edit, exact 100-Contract accounting, enabled/disabled/self-rejected exact Contract shares, three kinds of mappings, grammar-valid subject-free Document sends with rejected-send failure and expiry replay, typed POVs with received and owned types, eq/in/exists/is_missing/is_null POV V2 filters with queue probes, manifest ids, DOMAIN lifecycle/create/claimed/no-secret proofs, Fast/Full credential mix, AK/O2 rotation/history assertions, password-null expiry, and secret safety."
