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
    if ($dataset.Caps.Shapes -ne 100)
    {
        throw "Unexpected $scale persisted Shape-version cap."
    }
    $definitionCounts = @($dataset.Tenants | ForEach-Object { $_.TenantAttributeDefinitions } |
        Sort-Object -Unique)
    if (($definitionCounts -join ",") -ne "0,1,2")
    {
        throw "$scale dataset does not cover zero, one, and two tenant attribute definitions."
    }
    if (@($dataset.ShapeCatalog | Where-Object { [string]::IsNullOrWhiteSpace($_.AttributePointer) }).Count -ne 0)
    {
        throw "$scale Shape catalog has a missing inferred-attribute pointer."
    }
    if (@($dataset.ShapeShares | Where-Object { $_.Contains("Status") -and $_.Status -eq "ENABLED" }).Count -eq 0 -or
        @($dataset.ShapeShares | Where-Object { $_.Contains("Status") -and $_.Status -eq "DISABLED" }).Count -eq 0 -or
        @($dataset.ShapeShares | Where-Object { $_.Contains("ExpectedConflict") -and $_.ExpectedConflict }).Count -ne 1)
    {
        throw "$scale dataset does not cover enabled, disabled, and rejected self Shape shares."
    }
    if (@($dataset.Tenants | Where-Object { $_.Sends -gt 0 -and $_.Shapes -eq 0 }).Count -ne 0)
    {
        throw "$scale dataset has a positive sender without an owned exact Shape version."
    }
    $attributeOps = @($dataset.PovCatalog | ForEach-Object { $_.AttributeOp } |
        Sort-Object -Unique)
    if (($attributeOps -join ",") -ne "eq,exists,in,is_missing,is_null" -or
        @($dataset.PovCatalog | Where-Object {
            $_.Contains("ShapePrefix") -or $_.Contains("SubjectPresent")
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
}

$entryPointText = Get-Content -LiteralPath $entryPoint -Raw -Encoding UTF8
foreach ($required in @(
    "ARRAY(SELECT generate_series(1, 59))",
    "credential_expires_at",
    "ck__identity__credential_expiry_shape",
    "timestamp with time zone",
    "tenant_attribute_definition",
    "shape_version_id",
    "shape_share"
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
$script:shapeLineageSequence = 0
$script:shapeVersionSequence = 0
$script:shapeRoutes = @{}
$script:shapeRequests = New-Object System.Collections.ArrayList
$script:shapeShareSequence = 0
$script:shapeShareStates = @{}
$script:shapeShareRequests = New-Object System.Collections.ArrayList
$script:povSequence = 0
$script:povRequests = New-Object System.Collections.ArrayList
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
function Get-MockedShapeSnapshot
{
    param($Tenant, $Body)
    $snapshot = New-Object System.Collections.ArrayList
    foreach ($binding in @($Body.tenant_attribute_bindings))
    {
        $definition = @($Tenant.AttributeDefinitions | Where-Object { $_.Key -eq $binding.key })[0]
        [void] $snapshot.Add([pscustomobject]@{
            key = $definition.Key; kind = $definition.Kind; enum_values = $definition.EnumValues
            required = $definition.Required; nullable = $definition.Nullable
            source = $binding.source; pointer = $null
        })
    }
    foreach ($attribute in @($Body.attributes)) { [void] $snapshot.Add([pscustomobject] $attribute) }
    return $snapshot.ToArray()
}
function Invoke-SeedTenantApi
{
    param($Tenant, [string] $Context, [string] $Method, [string] $Route, $Body,
        [hashtable] $Header, [int[]] $AllowStatus, [int] $MaxAttempts = 4, [int] $TimeoutSec = 60)
    if ($Method -eq "POST" -and $Route -eq "/attribute-definitions/")
    {
        $script:attributeDefinitionSequence++
        return [pscustomobject]@{
            Ok = $true; Status = 201; ETag = ('"attribute-version-{0}"' -f $script:attributeDefinitionSequence)
            Json = [pscustomobject]@{
                stable_id = "attribute-stable-$($script:attributeDefinitionSequence)"
                version_id = "attribute-version-$($script:attributeDefinitionSequence)"
                key = $Body.key; kind = $Body.kind; enum_values = $Body.enum_values
                required = $Body.required; nullable = $Body.nullable
            }
        }
    }
    if ($Route -eq "/shapes/" -and $Method -eq "POST")
    {
        $script:shapeLineageSequence++
        $script:shapeVersionSequence++
        $stableId = "shape-stable-$($script:shapeLineageSequence)"
        $versionId = "shape-version-$($script:shapeVersionSequence)"
        $script:shapeRoutes[$versionId] = [pscustomobject]@{ StableId = $stableId; Version = 1 }
        [void] $script:shapeRequests.Add([pscustomobject]@{ Method = $Method; Route = $Route; Body = $Body })
        return [pscustomobject]@{
            Ok = $true; Status = 201; ETag = ('"{0}"' -f $versionId)
            Json = [pscustomobject]@{
                id = $stableId; version_id = $versionId; version = 1
                normalized_name = $Body.name.ToLowerInvariant()
                attributes = @(Get-MockedShapeSnapshot -Tenant $Tenant -Body $Body)
            }
        }
    }
    if ($Method -eq "PUT" -and $Route -match '^/shapes/[^/]+$')
    {
        $priorVersionId = $Route.Substring("/shapes/".Length)
        if (-not $script:shapeRoutes.ContainsKey($priorVersionId))
        {
            throw "Unexpected mocked Shape revision base '$priorVersionId'."
        }
        $prior = $script:shapeRoutes[$priorVersionId]
        $script:shapeVersionSequence++
        $versionId = "shape-version-$($script:shapeVersionSequence)"
        $version = [int] $prior.Version + 1
        $script:shapeRoutes[$versionId] = [pscustomobject]@{ StableId = $prior.StableId; Version = $version }
        [void] $script:shapeRequests.Add([pscustomobject]@{ Method = $Method; Route = $Route; Body = $Body })
        return [pscustomobject]@{
            Ok = $true; Status = 200; ETag = ('"{0}"' -f $versionId)
            Json = [pscustomobject]@{
                id = $prior.StableId; version_id = $versionId; version = $version
                normalized_name = $Body.name.ToLowerInvariant()
                attributes = @(Get-MockedShapeSnapshot -Tenant $Tenant -Body $Body)
            }
        }
    }
    if ($Method -eq "PUT" -and $Route -match '^/shapes/([^/]+)/shares/([^/]+)$')
    {
        $shapeVersionId = $Matches[1]
        $granteeTenantId = $Matches[2]
        [void] $script:shapeShareRequests.Add([pscustomobject]@{
            Method = $Method; Route = $Route; Header = $Header; Body = $Body
        })
        if ($granteeTenantId -eq [string] $Tenant.TenantId)
        {
            return [pscustomobject]@{ Ok = $false; Status = 409; ETag = $null; Json = $null }
        }
        if ($null -eq $Header -or $Header["If-None-Match"] -ne "*")
        {
            throw "Shape-share create omitted literal If-None-Match *."
        }
        $script:shapeShareSequence++
        $etag = '"shape-share-version-{0}"' -f $script:shapeShareSequence
        $state = [pscustomobject]@{
            ShapeVersionId = $shapeVersionId; GranteeTenantId = $granteeTenantId
            Status = "ENABLED"; ETag = $etag
        }
        $script:shapeShareStates[$Route] = $state
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = $etag; Json = $state }
    }
    if ($Method -eq "PATCH" -and $Route -match '^(/shapes/[^/]+/shares/[^/]+)/status$')
    {
        $resourceRoute = $Matches[1]
        [void] $script:shapeShareRequests.Add([pscustomobject]@{
            Method = $Method; Route = $Route; Header = $Header; Body = $Body
        })
        if (-not $script:shapeShareStates.ContainsKey($resourceRoute))
        {
            throw "Shape-share status patch has no created resource."
        }
        $prior = $script:shapeShareStates[$resourceRoute]
        if ($null -eq $Header -or $Header["If-Match"] -ne $prior.ETag)
        {
            throw "Shape-share status patch did not use the exact create ETag."
        }
        $script:shapeShareSequence++
        $etag = '"shape-share-version-{0}"' -f $script:shapeShareSequence
        $state = [pscustomobject]@{
            ShapeVersionId = $prior.ShapeVersionId; GranteeTenantId = $prior.GranteeTenantId
            Status = $Body.status; ETag = $etag
        }
        $script:shapeShareStates[$resourceRoute] = $state
        return [pscustomobject]@{ Ok = $true; Status = 200; ETag = $etag; Json = $state }
    }
    if ($Method -eq "POST" -and $Route -eq "/povs/")
    {
        $script:povSequence++
        [void] $script:povRequests.Add([pscustomobject]@{ Method = $Method; Route = $Route; Body = $Body })
        return [pscustomobject]@{
            Ok = $true; Status = 201
            Json = [pscustomobject]@{ id = "pov-$($script:povSequence)" }
        }
    }
    if ($Method -eq "PUT" -and $Route -match '^/identities/[^/]+/povs/[^/]+$')
    {
        return [pscustomobject]@{ Ok = $true; Status = 200; Json = [pscustomobject]@{} }
    }
    if ($Method -eq "GET" -and $Route -match '^/documents/\?pov=([^&]+)&advance_cursor=false$')
    {
        $povId = [Uri]::UnescapeDataString($Matches[1])
        [void] $script:queueReadRequests.Add($Route)
        return [pscustomobject]@{
            Ok = $true; Status = 200
            Json = [pscustomobject]@{ pov_id = $povId; has_more = $false }
        }
    }
    if ($Method -eq "GET" -and $Route -match '^/documents/\?advance_cursor=(true|false)$')
    {
        [void] $script:queueReadRequests.Add($Route)
        return [pscustomobject]@{
            Ok = $true; Status = 200
            Json = [pscustomobject]@{ pov_id = $Tenant.DefaultPovId; has_more = $false }
        }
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
function Invoke-SeedDocumentHttp
{
    param($Client, $Tenant, $Body, [string] $IdempotencyKey)
    if ([string]::IsNullOrWhiteSpace($IdempotencyKey)) { throw "Document mock received no idempotency key." }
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
        [int] $ShapeVersionCount,
        [string] $TenantId = "$Key-tenant"
    )
    return [ordered]@{
        Key = $Key
        DisplayName = "$Key tenant"
        TenantId = $TenantId
        Email = "$Key@example.test"
        AdminIdentityId = "$Key-admin"
        DocsRoleId = "$Key-docs-role"
        DefaultPovId = "$Key-default-pov"
        Definition = [ordered]@{
            TenantAttributeDefinitions = $DefinitionCount
            Shapes = $ShapeVersionCount
            Povs = 1
        }
        AttributeDefinitions = New-Object System.Collections.ArrayList
        Povs = New-Object System.Collections.ArrayList
        Roles = New-Object System.Collections.ArrayList
        Identities = New-Object System.Collections.ArrayList
        Shapes = New-Object System.Collections.ArrayList
        ShapeVersions = New-Object System.Collections.ArrayList
        ShapeShares = New-Object System.Collections.ArrayList
        CapHits = New-Object System.Collections.ArrayList
    }
}

$featureTenant = New-FeatureSeedTenant -Key "feature" -DefinitionCount 2 -ShapeVersionCount 6
Add-SeedTenantAttributeDefinitions -Tenant $featureTenant
Add-SeedShapes -Tenant $featureTenant -Random (New-SeedRandom 101)
if ($featureTenant.AttributeDefinitions.Count -ne 2 -or
    $featureTenant.Shapes.Count -ne 2 -or
    $featureTenant.ShapeVersions.Count -ne 6 -or
    @($featureTenant.Shapes | Where-Object { $_.Versions.Count -ne 3 }).Count -ne 0)
{
    throw "Tenant definitions or persisted Shape-version accounting is not exact."
}

$featureShapeRequests = @($script:shapeRequests)
if ($featureShapeRequests.Count -ne 6 -or
    @($featureShapeRequests | Where-Object { $_.Method -eq "POST" }).Count -ne 2 -or
    @($featureShapeRequests | Where-Object { $_.Method -eq "PUT" }).Count -ne 4)
{
    throw "Expected two Shape creates plus four immutable revisions."
}
foreach ($request in $featureShapeRequests)
{
    if (($request.Body.Keys -join ",") -ne
        "name,description,schema,tenant_attribute_bindings,attributes" -or
        @($request.Body.tenant_attribute_bindings).Count -ne 2 -or
        @($request.Body.attributes).Count -ne 3)
    {
        throw "Shape request is not the exact full snapshot representation."
    }
    $attributeKeys = @($request.Body.attributes | ForEach-Object { $_.key })
    if (($attributeKeys -join ",") -ne "document_no,purpose,comment")
    {
        throw "Shape-local attribute order is not canonical."
    }
    $documentNumber = @($request.Body.attributes | Where-Object { $_.key -eq "document_no" })[0]
    $purpose = @($request.Body.attributes | Where-Object { $_.key -eq "purpose" })[0]
    $comment = @($request.Body.attributes | Where-Object { $_.key -eq "comment" })[0]
    if ($documentNumber.source -ne "JSON_POINTER" -or
        [string]::IsNullOrWhiteSpace($documentNumber.pointer) -or
        -not $documentNumber.required -or
        $purpose.source -ne "MANUAL" -or -not $purpose.required -or
        $comment.source -ne "MANUAL" -or -not $comment.nullable)
    {
        throw "Shape snapshot does not cover inferred, required manual, and nullable manual attributes."
    }
}
if (@($featureShapeRequests | Where-Object { $_.Method -eq "PUT" } |
        Where-Object { @($_.Body.attributes[1].enum_values).Count -ne 4 }).Count -ne 0)
{
    throw "Shape revisions did not receive a distinct immutable attribute snapshot."
}

$zeroCatalogTenant = New-FeatureSeedTenant -Key "zero" -DefinitionCount 0 -ShapeVersionCount 1
$beforeZeroShape = $script:shapeRequests.Count
Add-SeedTenantAttributeDefinitions -Tenant $zeroCatalogTenant
Add-SeedShapes -Tenant $zeroCatalogTenant -Random (New-SeedRandom 102)
$zeroRequest = $script:shapeRequests[$beforeZeroShape]
if ($zeroCatalogTenant.AttributeDefinitions.Count -ne 0 -or
    @($zeroRequest.Body.tenant_attribute_bindings).Count -ne 0)
{
    throw "Zero-definition tenant did not emit an exact empty binding list."
}

$capTenant = New-FeatureSeedTenant -Key "cap" -DefinitionCount 2 -ShapeVersionCount 100
Add-SeedTenantAttributeDefinitions -Tenant $capTenant
Add-SeedShapes -Tenant $capTenant -Random (New-SeedRandom 103)
if ($capTenant.ShapeVersions.Count -ne 100 -or $capTenant.Shapes.Count -ne 94)
{
    throw "Persisted Shape-version cap fixture is not exactly 100 versions across 94 lineages."
}

$shapeShareTenants = [ordered]@{
    feature = $featureTenant
    zero = $zeroCatalogTenant
    cap = $capTenant
}
$shapeShareDataset = [ordered]@{
    ShapeShares = @(
        @{ Owner = "feature"; Grantee = "zero"; VersionOrdinal = 0; Status = "ENABLED" },
        @{ Owner = "feature"; Grantee = "cap"; VersionOrdinal = -1; Status = "DISABLED" },
        @{ Owner = "feature"; Grantee = "feature"; VersionOrdinal = 0; ExpectedConflict = $true }
    )
}
$shapeShareRecords = @(Add-SeedShapeShares -Tenants $shapeShareTenants -Dataset $shapeShareDataset)
if ($shapeShareRecords.Count -ne 3 -or $featureTenant.ShapeShares.Count -ne 2 -or
    @($shapeShareRecords | Where-Object { $_.Status -eq "ENABLED" }).Count -ne 1 -or
    @($shapeShareRecords | Where-Object { $_.Status -eq "DISABLED" }).Count -ne 1 -or
    @($shapeShareRecords | Where-Object { $_.Status -eq "REJECTED_SELF_SHARE" }).Count -ne 1)
{
    throw "Shape-share fixtures did not retain enabled, disabled, and rejected-self outcomes."
}
if ($script:shapeShareRequests.Count -ne 4 -or
    @($script:shapeShareRequests | Where-Object { $_.Method -eq "PUT" }).Count -ne 3 -or
    @($script:shapeShareRequests | Where-Object { $_.Method -eq "PATCH" }).Count -ne 1)
{
    throw "Shape-share API intent count is not three creates plus one exact status patch."
}
$disabledSharePatch = @($script:shapeShareRequests | Where-Object { $_.Method -eq "PATCH" })[0]
if ($disabledSharePatch.Body.status -ne "DISABLED" -or
    [string]::IsNullOrWhiteSpace($disabledSharePatch.Header["If-Match"]))
{
    throw "Disabled Shape share omitted its exact conditional status mutation."
}
$expectedExactIds = @($featureTenant.ShapeVersions[0].Id, $featureTenant.ShapeVersions[-1].Id)
$persistedExactIds = @($shapeShareRecords | Where-Object { -not $_.ExpectedConflict } |
    ForEach-Object { $_.ShapeVersionId })
if (($persistedExactIds -join ",") -ne ($expectedExactIds -join ","))
{
    throw "Shape shares did not use the retained exact Shape-version UUIDs."
}

$featureTenant["AccessToken"] = "offline-token"
$recipientTenant = [ordered]@{
    Key = "receiver"; CanonicalAlias = "receiver:canonical"; TenantId = "receiver-tenant"
}
$documentTenants = [ordered]@{ feature = $featureTenant; receiver = $recipientTenant }
$documentDataset = [ordered]@{ TrafficWeights = @{ feature = @{ receiver = 1 } } }
$documentResult = Invoke-SeedDocumentChunk -Tenant $featureTenant -Tenants $documentTenants `
    -Dataset $documentDataset -Seed 104 -StartOrdinal 0 -Count 12
if ($documentResult.Sent -ne 12 -or $script:documentBodies.Count -ne 12)
{
    throw "Offline exact-Shape Document chunk did not persist all 12 mocked sends."
}
$ownedExactIds = @($featureTenant.ShapeVersions | ForEach-Object { $_.Id })
$currentExactIds = @($featureTenant.Shapes | ForEach-Object { $_.Id })
$sentExactIds = New-Object System.Collections.ArrayList
$explicitNullSeen = $false
$missingOptionalSeen = $false
$manualStringSeen = $false
foreach ($body in $script:documentBodies)
{
    if (($body.Keys -join ",") -ne
        "recipients,cc,shape_version_id,attributes,data,delivery_guarantee" -or
        $body.Contains("subject") -or $body.Contains("shape") -or $body.Contains("sender") -or
        $body.shape_version_id -notin $ownedExactIds)
    {
        throw "Document body is not the exact owner-controlled subject-free envelope."
    }
    [void] $sentExactIds.Add($body.shape_version_id)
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

    $shapeVersion = @($featureTenant.ShapeVersions |
        Where-Object { $_.Id -eq $body.shape_version_id })[0]
    $template = @($script:SeedShapeCatalog |
        Where-Object { $_.Name -eq $shapeVersion.TemplateName })[0]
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
Add-SeedPovs -Tenant $featureTenant -Random (New-SeedRandom 105)
if ($featureTenant.Povs.Count -ne $script:SeedPovCatalog.Count -or
    $script:povRequests.Count -ne $script:SeedPovCatalog.Count)
{
    throw "POV seed did not create every V2 filter template."
}
$seenAttributeOps = New-Object System.Collections.ArrayList
$exactShapeLeafCount = 0
foreach ($request in $script:povRequests)
{
    $filter = $request.Body.filter
    foreach ($leaf in @($filter.and))
    {
        if ($leaf.Contains("field"))
        {
            if ($leaf.field -ne "doc_shape_version_id" -or $leaf.op -ne "eq" -or
                $leaf.value -notin $ownedExactIds)
            {
                throw "POV exact Shape leaf is not an owned external ROW UUID equality."
            }
            $exactShapeLeafCount++
            continue
        }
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
if ((@($seenAttributeOps | Sort-Object -Unique) -join ",") -ne ($expectedOps -join ",") -or
    $exactShapeLeafCount -ne @($script:SeedPovCatalog | Where-Object {
        $_.Contains("UseExactShape") -and $_.UseExactShape
    }).Count)
{
    throw "POV seed did not cover all five attribute operators and every declared exact Shape leaf."
}
$povJson = ConvertTo-SeedJson @($script:povRequests | ForEach-Object { $_.Body.filter })
if ($povJson -match '"field":"(doc_shape|doc_subject)"' -or $povJson -match '"subject"')
{
    throw "POV seed retained a text Shape or document-subject field."
}

$script:queueReadRequests.Clear()
Invoke-SeedPhaseReads -Tenants ([ordered]@{ feature = $featureTenant }) `
    -Password "local-test-password" -MaxPagesPerPov 1
$customQueueProbes = @($script:queueReadRequests | Where-Object { $_ -like "*/?pov=*" })
if ($customQueueProbes.Count -ne $featureTenant.Povs.Count -or
    $script:queueReadRequests.Count -ne ($featureTenant.Povs.Count + 1))
{
    throw "Queue phase did not evaluate every custom V2 POV plus the default assignment."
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
    Aliases = @(); Roles = @(); Povs = @(); Groups = @(); CapHits = @()
    Shapes = @($featureTenant.Shapes[0])
    ShapeVersions = @($featureTenant.ShapeVersions[0])
    ShapeShares = @($featureTenant.ShapeShares[0])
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
    Export-SeedManifest -Tenants $tenants -ShareRecords $shapeShareRecords -Password "local-test-password" `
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
    if ($manifest.tenants[0].shape_versions[0].id -ne $featureTenant.ShapeVersions[0].Id -or
        $manifest.tenants[0].attribute_definitions[0].stable_id -ne
            $featureTenant.AttributeDefinitions[0].StableId -or
        $manifest.tenants[0].counts.shapes -ne 1 -or
        $manifest.tenants[0].counts.shape_lineages -ne 1 -or
        @($manifest.shares | Where-Object { $_.Kind -eq "SHAPE" }).Count -ne 3)
    {
        throw "Manifest omitted exact Shape versions, tenant definitions, or Shape-share outcomes."
    }
}
finally
{
    if (Test-Path -LiteralPath $temporaryManifest)
    {
        Remove-Item -LiteralPath $temporaryManifest -Force
    }
}

Write-Host "Seed contract tests passed: syntax, exact V059 schema guard, zero-to-two tenant definitions, immutable Shape snapshots, exact 100-version accounting, enabled/disabled/self-rejected exact Shape shares, exact subject-free Document sends, exact Shape/eq/in/exists/is_missing/is_null POV V2 filters with queue probes, manifest ids, Fast/Full credential mix, AK/O2 rotation/history assertions, password-null expiry, and secret safety."
