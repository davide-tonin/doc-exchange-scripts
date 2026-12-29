# Phase implementations for the UI volume seed.
#
# Ordering is not cosmetic. Within a tenant: aliases -> roles -> contracts -> identities ->
# credentials -> grants -> groups. POVs follow the documents, because a POV needs access to its type. Across tenants: every tenant finishes its own graph before any
# cross-tenant phase runs, because shares and party groups consume foreign ids.
#
# Every write goes through the PUBLIC /v1 plane. EndpointCategoryResolver classifies only
# /api/v1/tenants/ as CORE (300 req/10s per credential); /internal is ADMIN at 30 req/10s and
# would turn this run into a crawl.

Set-StrictMode -Version 2.0

. "$PSScriptRoot\Seed-Common.ps1"
. "$PSScriptRoot\Seed-Dataset.ps1"

function New-SeedRandom
{
    param([int] $Seed)
    return New-Object System.Random($Seed)
}

function Get-SeedIsoNow
{
    param([int] $AddDays = 0, [int] $AddMonths = 0)
    $value = (Get-Date).ToUniversalTime().AddDays($AddDays).AddMonths($AddMonths)
    return $value.ToString("yyyy-MM-ddTHH:mm:ss") + "Z"
}

function Get-SeedRequiredProperty
{
    param($Value, [string] $Name, [string] $Context)
    if ($null -eq $Value -or $null -eq $Value.PSObject.Properties[$Name])
    {
        throw ("{0} omitted required property '{1}'." -f $Context, $Name)
    }
    return $Value.PSObject.Properties[$Name].Value
}

function Assert-SeedCredentialExpiry
{
    param(
        [Parameter(Mandatory = $true)] $Expected,
        [Parameter(Mandatory = $true)] $Actual,
        [Parameter(Mandatory = $true)] [string] $Method,
        [Parameter(Mandatory = $true)] [string] $IdentityId,
        [Parameter(Mandatory = $true)] [string] $Context
    )

    try
    {
        $expectedInstant = [DateTimeOffset]::Parse([string] $Expected).ToUniversalTime()
        $actualInstant = [DateTimeOffset]::Parse([string] $Actual).ToUniversalTime()
    }
    catch
    {
        throw ("{0} returned malformed credential expiry for identity {1} ({2})." `
                -f $Context, $IdentityId, $Method)
    }
    if ($expectedInstant -ne $actualInstant)
    {
        throw ("{0} credential expiry mismatch for identity {1} ({2}): expected {3}, got {4}." `
                -f $Context, $IdentityId, $Method, $Expected, $Actual)
    }
    return [string] $Actual
}

function Assert-SeedNullCredentialExpiry
{
    param($Item, [string] $IdentityId, [string] $Context)
    $expiry = Get-SeedRequiredProperty -Value $Item -Name "credential_expires_at" -Context $Context
    if ($null -ne $expiry)
    {
        throw ("{0} expected null credential expiry for password identity {1}." -f $Context, $IdentityId)
    }
}

function Get-SeedSlug
{
    param([string] $Text)
    $lower = $Text.ToLowerInvariant()
    $clean = ($lower -replace "[^a-z0-9]+", ".").Trim(".")
    return $clean
}

<#
.SYNOPSIS
Deterministic pool of distinct, realistic human names.

.DESCRIPTION
Given/family cross-product shuffled by the run seed, with a department suffix on roughly one in
four so the UI meets long punctuated names too. One name per tenant is padded to the 64-char
NAME_MAX boundary to catch truncation bugs.
#>
function Get-SeedHumanNames
{
    param(
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [int] $Count,
        [Parameter(Mandatory = $true)] $Random
    )

    $combinations = New-Object System.Collections.ArrayList
    foreach ($given in $Dataset.GivenNames)
    {
        foreach ($family in $Dataset.FamilyNames)
        {
            [void] $combinations.Add(@{ Given = $given; Family = $family })
        }
    }

    # Fisher-Yates over the cross-product, seeded, so a rerun with the same -Seed is identical.
    for ($i = $combinations.Count - 1; $i -gt 0; $i--)
    {
        $j = $Random.Next(0, $i + 1)
        $swap = $combinations[$i]; $combinations[$i] = $combinations[$j]; $combinations[$j] = $swap
    }

    $names = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $Count; $i++)
    {
        $entry = $combinations[$i % $combinations.Count]
        $display = "{0} {1}" -f $entry.Given, $entry.Family
        if ($i % 4 -eq 1)
        {
            $department = $Dataset.Departments[$Random.Next(0, $Dataset.Departments.Count)]
            $display = "{0} - {1}" -f $display, $department
        }
        $local = ("{0}.{1}{2}" -f (Get-SeedSlug $entry.Given), (Get-SeedSlug $entry.Family), $i)
        [void] $names.Add([pscustomobject]@{
            Display = $display
            Local   = $local
        })
    }

    if ($names.Count -gt 0)
    {
        # NAME_MAX is 64; park one entry exactly on it.
        $long = "Maria Vittoria Della Rovere Pallavicini - Controllo Qualita"
        while ($long.Length -lt 64) { $long = $long + "." }
        $names[0].Display = $long.Substring(0, 64)
    }
    return $names
}

# ---------------------------------------------------------------------------------------------
# Phase 1 - tenants
# ---------------------------------------------------------------------------------------------

<#
.SYNOPSIS
Creates every tenant through the real init -> bootstrap path, with no email in the loop.

.DESCRIPTION
When the local QA seed mode is enabled, TenantInitService returns the init token in the 202 body
instead of mailing it (and sends nothing to SES). Bootstrap then runs the production
fn_tenant_bootstrap, so each tenant lands with its canonical alias, admin identity, Admin + Docs
Contributor roles, queue partitions, and tenant settings exactly as a real customer's would.
#>
function Invoke-SeedPhaseTenants
{
    param(
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [string] $Password
    )

    Write-SeedPhase "Phase 1/9 - bootstrapping $($Dataset.Tenants.Count) tenants (no email)"
    $created = [ordered]@{}

    foreach ($definition in $Dataset.Tenants)
    {
        $initBody = @{
            email        = $definition.Email
            password     = $Password
            user_type    = $definition.Type
            display_name = $definition.DisplayName
        }

        $init = Invoke-SeedApi -Context "init $($definition.Key)" -Method POST `
            -Path "/internal/tenants/init" -Body $initBody

        if ($null -eq $init.Json -or -not $init.Json.PSObject.Properties["init_token"] -or
            [string]::IsNullOrWhiteSpace($init.Json.init_token))
        {
            throw ("Tenant init returned no init_token. Verify the local QA process uses " +
                "app.deployment.stage = QA, app.tenant-init.seed-echo = true, loopback API/database " +
                "addresses, and a direct loopback connection; then restart and rerun.")
        }

        $token = [Uri]::EscapeDataString($init.Json.init_token)
        $bootstrap = Invoke-SeedApi -Context "bootstrap $($definition.Key)" -Method POST `
            -Path "/internal/tenants/bootstrap?init_token=$token"

        $body = $bootstrap.Json
        $tenant = [ordered]@{
            Key             = $definition.Key
            DisplayName     = $definition.DisplayName
            Type            = $definition.Type
            Email           = $definition.Email
            Domain          = $definition.Domain
            Definition      = $definition
            TenantId        = $body.tenant_id
            CanonicalAlias  = $body.canonical_alias
            CanonicalAliasId = $body.alias_id
            AdminIdentityId = $body.identity_id
            AdminRoleId     = $body.admin_role_id
            DocsRoleId      = $body.docs_role_id
            # Bootstrap creates no POV. Add-SeedPovGrants sets the admin default.
            DefaultPovId    = $null
            # Bootstrap creates Inbox, Sent and Copied to you, with Inbox as the admin default.
            DefaultStreamId = $null
            ReceivedTypes   = @{ RECIPIENT = @{}; CC = @{} }
            AccessToken     = $null
            Aliases         = New-Object System.Collections.ArrayList
            PublishedAddresses = New-Object System.Collections.ArrayList
            Roles           = New-Object System.Collections.ArrayList
            Povs            = New-Object System.Collections.ArrayList
            Streams         = New-Object System.Collections.ArrayList
            AttributeDefinitions = New-Object System.Collections.ArrayList
            Contracts       = New-Object System.Collections.ArrayList
            ContractVersions   = New-Object System.Collections.ArrayList
            ContractShares  = New-Object System.Collections.ArrayList
            Mappings        = New-Object System.Collections.ArrayList
            Identities      = New-Object System.Collections.ArrayList
            Groups          = New-Object System.Collections.ArrayList
            Credentialed    = New-Object System.Collections.ArrayList
            CapHits         = New-Object System.Collections.ArrayList
        }
        $script:SeedTenantLoginPasswords[[string] $definition.Key] = $Password
        $created[$definition.Key] = $tenant
        Write-SeedStep ("{0,-10} {1,-38} alias {2}" -f $definition.Key, $definition.DisplayName, $tenant.CanonicalAlias)
    }

    return $created
}

# ---------------------------------------------------------------------------------------------
# Phase 2 - login
# ---------------------------------------------------------------------------------------------

function Invoke-SeedPhaseLogin
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] [string] $Password
    )

    Write-SeedPhase "Phase 2/9 - logging in every tenant admin"
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        $tenant.AccessToken = Get-SeedAccessToken -Email $tenant.Email -Password $Password
        Write-SeedStep ("{0,-10} authenticated" -f $key)
    }
}

# ---------------------------------------------------------------------------------------------
# Phase 3 - per-tenant graph
# ---------------------------------------------------------------------------------------------

function Add-SeedAliases
{
    param($Tenant, $Random)

    $definition = $Tenant.Definition
    $target = $definition.Aliases
    # The canonical alias from bootstrap already counts against the cap of 25.
    $remaining = $target - 1
    if ($remaining -le 0) { return }

    $domainDefinitions = @()
    if ($definition.Contains("DomainAliases")) { $domainDefinitions = @($definition.DomainAliases) }
    foreach ($domainDefinition in $domainDefinitions)
    {
        if ($remaining -le 0) { break }
        $domain = ([string] $domainDefinition.Value).ToLowerInvariant()
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias DOMAIN" -Method POST `
            -Route "/aliases/" -Body @{ type = "DOMAIN"; value = $domain; valid_for_months = 12 }
        $response = $result.Json
        if ($null -eq $response -or $response.type -ne "DOMAIN" -or
            $response.value -ne $domain -or $response.status -ne "REQUESTED" -or
            $null -eq $response.verification)
        {
            throw "DOMAIN create returned an unexpected public response for $domain."
        }
        $verification = $response.verification
        $oneTimeRecordValue = [string] $verification.record_value
        if ($verification.record_type -ne "TXT" -or
            $verification.record_name -ne ("_schemalane-challenge.{0}" -f $domain) -or
            $oneTimeRecordValue -notmatch '^schemalane-domain-verification=[A-Za-z0-9_-]{43}$' -or
            [string]::IsNullOrWhiteSpace([string] $verification.expires_at))
        {
            throw "DOMAIN create returned malformed DNS verification instructions for $domain."
        }

        # The one-time value is validated and then deliberately discarded. Only non-secret
        # metadata is retained for the UI fixture and manifest.
        [void] $Tenant.Aliases.Add([pscustomobject]@{
            Id = $response.id
            Type = "DOMAIN"
            Value = $domain
            TargetState = [string] $domainDefinition.State
            State = "REQUESTED"
            RecordName = [string] $verification.record_name
            ChallengeExpiresAt = [string] $verification.expires_at
        })
        Remove-Variable -Name oneTimeRecordValue
        $response = $null
        $result = $null
        $remaining--
        Write-SeedStep ("{0,-10} domain {1} requested ({2} fixture)" -f `
            $Tenant.Key, $domain, $domainDefinition.State.ToString().ToLowerInvariant())
    }

    foreach ($address in $definition.EmailAliases)
    {
        if ($remaining -le 0) { break }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias EMAIL" -Method POST `
            -Route "/aliases/" -Body @{ type = "EMAIL"; value = $address; valid_for_months = 12 } -AllowStatus @(409, 422)
        if ($result.Ok)
        {
            [void] $Tenant.Aliases.Add([pscustomobject]@{
                Id = $result.Json.id; Type = "EMAIL"; Value = $address; Code = [string] $result.Json.verification.code })
            $remaining--
        }
        else { [void] $Tenant.CapHits.Add("alias:$address=$($result.Status)") }
    }

    if ($definition.VatId -and $remaining -gt 0)
    {
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias VAT_ID" -Method POST `
            -Route "/aliases/" -Body @{ type = "VAT_ID"; value = $definition.VatId; valid_for_months = 12 } -AllowStatus @(409, 422)
        if ($result.Ok)
        {
            [void] $Tenant.Aliases.Add([pscustomobject]@{
                Id = $result.Json.id; Type = "VAT_ID"; Value = $definition.VatId; Reference = [string] $result.Json.verification.reference })
            $remaining--
        }
        else { [void] $Tenant.CapHits.Add("alias:vat=$($result.Status)") }
    }

    # RANDOM aliases are minted server-side and are PUBLISHED immediately (non-verifiable),
    # so they are the addressing workhorse until the SQL promotion pass runs.
    for ($i = 0; $i -lt $remaining; $i++)
    {
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias RANDOM" -Method POST `
            -Route "/aliases/" -Body @{ type = "RANDOM" } -AllowStatus @(409, 422)
        if (-not $result.Ok)
        {
            [void] $Tenant.CapHits.Add("alias:random=$($result.Status)")
            break
        }
        [void] $Tenant.Aliases.Add([pscustomobject]@{ Id = $result.Json.id; Type = "RANDOM"; Value = $result.Json.value })
        [void] $Tenant.PublishedAddresses.Add(("random:{0}" -f $result.Json.value))
    }
}

function Add-SeedRoles
{
    param($Tenant, $Random)

    $definition = $Tenant.Definition
    $catalog = $script:SeedRoleCatalog
    # Bootstrap already made Admin + Docs Contributor.
    $target = $definition.Roles - 2
    for ($i = 0; $i -lt $target; $i++)
    {
        $template = $catalog[$i % $catalog.Count]
        $name = $template.Name
        if ($i -ge $catalog.Count) { $name = "{0} {1}" -f $template.Name, ([Math]::Floor($i / $catalog.Count) + 1) }
        # A few roles ship DISABLED so the "granted but dead" badge has data.
        $status = "ENABLED"
        if ($i % 13 -eq 5) { $status = "DISABLED" }

        $body = @{
            allow        = $template.Allow
            status       = $status
            display_name = $name
            description  = $template.Description
        }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "role" -Method POST `
            -Route "/roles/" -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok) { [void] $Tenant.CapHits.Add("role=$($result.Status)"); break }
        [void] $Tenant.Roles.Add([pscustomobject]@{
            Id = $result.Json.id; Name = $name; Status = $status; Allow = $template.Allow
        })
    }
}

function Add-SeedTenantAttributeDefinitions
{
    param($Tenant)

    $target = [int] $Tenant.Definition.TenantAttributeDefinitions
    if ($target -lt 0 -or $target -gt 2)
    {
        throw "Tenant '$($Tenant.Key)' requested $target attribute definitions; expected zero to two."
    }

    for ($i = 0; $i -lt $target; $i++)
    {
        $template = $script:SeedTenantAttributeDefinitionCatalog[$i]
        $enumValues = $null
        if ($null -ne $template.EnumValues) { $enumValues = @($template.EnumValues) }
        $body = [ordered]@{
            key         = $template.Key
            description = $template.Description
            kind        = $template.Kind
            enum_values = $enumValues
            required    = [bool] $template.Required
            nullable    = [bool] $template.Nullable
        }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "tenant attribute definition" `
            -Method POST -Route "/attribute-definitions/" -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok)
        {
            [void] $Tenant.CapHits.Add("attribute-definition=$($result.Status)")
            break
        }

        [void] $Tenant.AttributeDefinitions.Add([pscustomobject]@{
            StableId  = $result.Json.stable_id
            VersionId = $result.Json.version_id
            Key       = $template.Key
            Description = $template.Description
            Kind      = $template.Kind
            EnumValues = $enumValues
            Required  = [bool] $template.Required
            Nullable  = [bool] $template.Nullable
            ETag      = $result.ETag
        })
    }

    if ($Tenant.AttributeDefinitions.Count -ne $target)
    {
        throw ("Tenant '{0}' created {1}/{2} attribute definitions." -f `
            $Tenant.Key, $Tenant.AttributeDefinitions.Count, $target)
    }
}

function New-SeedContractBody
{
    param($Tenant, $Template, [string] $Name, [int] $PublicVersion = 1)

    $tenantBindings = @()
    foreach ($definition in $Tenant.AttributeDefinitions)
    {
        $tenantBindings += [ordered]@{
            key    = $definition.Key
            source = "MANUAL"
        }
    }

    $purposeValues = @("STANDARD", "EXPRESS", "AUDIT")
    if ($PublicVersion -gt 1) { $purposeValues += ("VERSION_{0}" -f $PublicVersion) }
    $localAttributes = @(
        [ordered]@{
            key         = "document_no"
            description = "Document number read from the submitted payload"
            kind        = "STRING"
            enum_values = $null
            required    = $true
            nullable    = $false
            source      = "JSON_POINTER"
            pointer     = $Template.AttributePointer
        },
        [ordered]@{
            key         = "purpose"
            description = "Business purpose assigned to this document"
            kind        = "ENUM"
            enum_values = $purposeValues
            required    = $true
            nullable    = $false
            source      = "MANUAL"
        },
        [ordered]@{
            key         = "comment"
            description = "Optional human comment attached to the document"
            kind        = "STRING"
            enum_values = $null
            required    = $false
            nullable    = $true
            source      = "MANUAL"
        }
    )

    return [ordered]@{
        name                      = $Name
        public_version            = $PublicVersion
        description               = $Template.Description
        schema                    = $Template.Schema
        tenant_attribute_bindings = $tenantBindings
        attributes                = $localAttributes
    }
}

function Add-SeedContracts
{
    param($Tenant, $Random)

    $definition = $Tenant.Definition
    $catalog = $script:SeedContractCatalog
    $targetVersionCount = [int] $definition.Contracts
    if ($targetVersionCount -eq 0) { return }

    # Up to three names exist in three public versions. Every public version is a Contract of its own, so
    # the configured volume is the number of Contracts and not the number of names.
    $nameCount = if ($targetVersionCount -ge 9)
    {
        $targetVersionCount - 6
    }
    else
    {
        [int] [Math]::Ceiling($targetVersionCount / 3.0)
    }
    $extraVersions = $targetVersionCount - $nameCount

    for ($i = 0; $i -lt $nameCount; $i++)
    {
        $template = $catalog[$i % $catalog.Count]
        $name = $template.Name
        if ($i -ge $catalog.Count) { $name = "{0} {1}" -f $template.Name, ([Math]::Floor($i / $catalog.Count) + 1) }

        $publicVersions = 1
        if ($i -lt 3) { $publicVersions += [int] [Math]::Min(2, $extraVersions) }
        $extraVersions -= $publicVersions - 1

        $versions = New-Object System.Collections.ArrayList
        for ($publicVersion = 1; $publicVersion -le $publicVersions; $publicVersion++)
        {
            $body = New-SeedContractBody -Tenant $Tenant -Template $template -Name $name -PublicVersion $publicVersion
            $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "contract" -Method POST `
                -Route "/contracts/" -Body $body -AllowStatus @(409, 422)
            if (-not $result.Ok) { throw "Contract create failed for '$name' v$publicVersion with status $($result.Status)." }

            $created = [pscustomobject]@{
                # `id` names the Contract in every route and body; `version_id` only names one edit of it.
                Id            = $result.Json.id
                VersionId     = $result.Json.version_id
                PublicVersion = $result.Json.public_version
                Name          = $name
                TemplateName  = $template.Name
                Attributes    = @($result.Json.attributes)
                ETag          = $result.ETag
            }
            [void] $versions.Add($created)
            [void] $Tenant.ContractVersions.Add($created)

            if ($i -eq 0 -and $publicVersion -eq 1) { Edit-SeedContract -Tenant $Tenant -Contract $created -Body $body }
        }
        [void] $Tenant.Contracts.Add([pscustomobject]@{
            Name = $name; TemplateName = $template.Name; Versions = $versions
        })
    }

    if ($Tenant.ContractVersions.Count -ne $targetVersionCount)
    {
        throw ("Tenant '{0}' created {1}/{2} Contracts." -f `
            $Tenant.Key, $Tenant.ContractVersions.Count, $targetVersionCount)
    }
}

function Edit-SeedContract
{
    # Gives one Contract per tenant a history. Its id stays, its version_id changes.
    param($Tenant, $Contract, $Body)

    $edit = [ordered]@{}
    foreach ($key in $Body.Keys) { $edit[$key] = $Body[$key] }
    $edit["description"] = "{0} (rivista)" -f $Body.description
    $edit["status"] = "ENABLED"
    $edited = Invoke-SeedTenantApi -Tenant $Tenant -Context "contract edit" -Method PATCH `
        -Route ("/contracts/{0}" -f $Contract.Id) -Body $edit -Header @{ "If-Match" = $Contract.ETag }
    if (-not $edited.Ok -or $edited.Json.id -ne $Contract.Id -or $edited.Json.version_id -eq $Contract.VersionId)
    {
        throw "Contract edit of '$($Contract.Name)' did not keep the id and add a version."
    }
    $Contract.VersionId = $edited.Json.version_id
    $Contract.ETag = $edited.ETag
}

function Add-SeedIdentities
{
    param($Tenant, $Dataset, $Random, [string] $Password)

    $definition = $Tenant.Definition
    # Bootstrap already made the admin identity.
    $target = $definition.Identities - 1
    if ($target -le 0) { return }

    $humanCount = [Math]::Max(0, $target - [Math]::Min(6, [int][Math]::Floor($target / 4)))
    $serviceCount = $target - $humanCount
    $names = Get-SeedHumanNames -Dataset $Dataset -Count $humanCount -Random $Random

    for ($i = 0; $i -lt $humanCount; $i++)
    {
        $name = $names[$i]
        $status = "ENABLED"
        if ($i % 23 -eq 7) { $status = "DISABLED" }

        # Credentials are provisioned inline at create time (the API writes the identity and its
        # mandatory credentials as final version 2 in one transaction). A flat top-level
        # auth_type is no longer part of the contract; it must be a nested credentials object.
        # Creation is always ENABLED: mandatory credential provisioning refuses any other status
        # (IDENTITY_CREATE_REQUIRES_ENABLED_STATUS). Disabled fixtures are produced by patching
        # the identity down after it exists, which is also how a real operator would do it.
        $body = @{
            email        = ("{0}@{1}" -f $name.Local, $Tenant.Domain)
            credentials  = @{ auth_type = "USERNAME_PASSWORD" }
            display_name = $name.Display
            status       = "ENABLED"
            type         = "PERSON"
        }
        # A handful expire soon so the expiry badge and the 24h warning have data.
        if ($i % 29 -eq 3) { $body["expires_at"] = (Get-SeedIsoNow -AddDays 45) }
        elseif ($i -eq 2) { $body["expires_at"] = (Get-SeedIsoNow -AddDays 1) }

        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity PERSON" -Method POST `
            -Route "/identities/" -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok) { [void] $Tenant.CapHits.Add("identity=$($result.Status)"); return }

        # Create returns { item, credentials } — the identity itself is under `item`.
        $identityId = $result.Json.item.id
        $etag = $result.ETag

        if ($status -eq "DISABLED")
        {
            # PATCH replaces the mutable fields, so carry expires_at through or it is cleared.
            $patch = @{ display_name = $name.Display; status = "DISABLED" }
            if ($body.ContainsKey("expires_at")) { $patch["expires_at"] = $body["expires_at"] }

            $patched = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity disable" -Method PATCH `
                -Route ("/identities/{0}" -f $identityId) -Body $patch `
                -Header @{ "If-Match" = $etag } -AllowStatus @(409, 412, 422)
            if ($patched.Ok) { $etag = $patched.ETag }
            else { $status = "ENABLED" }
        }

        [void] $Tenant.Identities.Add([pscustomobject]@{
            Id = $identityId; DisplayName = $name.Display; Email = $body.email
            Type = "PERSON"; Status = $status; ETag = $etag
        })
    }

    for ($i = 0; $i -lt $serviceCount; $i++)
    {
        $base = $Dataset.ServiceNames[$i % $Dataset.ServiceNames.Count]
        $name = $base
        if ($i -ge $Dataset.ServiceNames.Count) { $name = "{0} {1}" -f $base, ([Math]::Floor($i / $Dataset.ServiceNames.Count) + 1) }
        $method = if ($i % 2 -eq 0) { "API_KEY" } else { "OAUTH2" }
        $lifetime = $Dataset.CredentialLifetimes[$method].CreateSeconds
        # Keep the first service enabled for cross-tenant sharing. The second is a deterministic
        # disabled fixture whose credential is rotated later, proving rotation and enablement are
        # independent administrator operations.
        $status = if ($i -eq 1) { "DISABLED" } else { "ENABLED" }

        $credentials = if ($method -eq "API_KEY")
        {
            @{ auth_type = "API_KEY"; expires_in = $lifetime }
        }
        else
        {
            @{ auth_type = "OAUTH2"; grant_type = "CLIENT_CREDENTIALS"; expires_in = $lifetime }
        }
        $body = @{
            credentials  = $credentials
            display_name = $name
            status       = "ENABLED"
            type         = "SERVICE_ACCOUNT"
        }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity SERVICE_ACCOUNT" -Method POST `
            -Route "/identities/" -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok) { [void] $Tenant.CapHits.Add("identity=$($result.Status)"); return }

        $identityId = $result.Json.item.id
        $etag = $result.ETag
        $itemExpiry = Get-SeedRequiredProperty -Value $result.Json.item `
            -Name "credential_expires_at" -Context "service identity create item"
        if ($method -eq "API_KEY")
        {
            $oneTimeExpiry = Get-SeedRequiredProperty -Value $result.Json.credentials `
                -Name "expires_at" -Context "API-key create credentials"
            $credentialExpiry = Assert-SeedCredentialExpiry -Expected $oneTimeExpiry -Actual $itemExpiry `
                -Method $method -IdentityId $identityId -Context "create"
            $apiKey = Get-SeedRequiredProperty -Value $result.Json.credentials -Name "api_key" `
                -Context "API-key create credentials"
            Assert-SeedApiKeyCredential -Tenant $Tenant -ApiKey $apiKey `
                -Context ("created API-key proof [{0}]" -f $Tenant.Key)
            $result.Json.credentials.api_key = $null
            $apiKey = $null
        }
        else
        {
            $oneTimeExpiry = Get-SeedRequiredProperty -Value $result.Json.credentials `
                -Name "client_secret_expires_at" -Context "OAuth2 create credentials"
            $credentialExpiry = Assert-SeedCredentialExpiry -Expected $oneTimeExpiry -Actual $itemExpiry `
                -Method $method -IdentityId $identityId -Context "create"
            $clientId = Get-SeedRequiredProperty -Value $result.Json.credentials -Name "client_id" `
                -Context "OAuth2 create credentials"
            $clientSecret = Get-SeedRequiredProperty -Value $result.Json.credentials -Name "client_secret" `
                -Context "OAuth2 create credentials"
            Assert-SeedOauth2ClientCredential -ClientId $clientId -ClientSecret $clientSecret `
                -Context ("created OAuth2 identity {0}" -f $identityId)
            $result.Json.credentials.client_secret = $null
            $clientSecret = $null
        }

        $createdRead = Invoke-SeedTenantApi -Tenant $Tenant -Context "service identity after create" `
            -Method GET -Route ("/identities/{0}" -f $identityId)
        $readExpiry = Get-SeedRequiredProperty -Value $createdRead.Json `
            -Name "credential_expires_at" -Context "service identity GET after create"
        $credentialExpiry = Assert-SeedCredentialExpiry -Expected $credentialExpiry -Actual $readExpiry `
            -Method $method -IdentityId $identityId -Context "GET after create"
        if ($status -eq "DISABLED")
        {
            $patched = Invoke-SeedTenantApi -Tenant $Tenant -Context "service identity disable" -Method PATCH `
                -Route ("/identities/{0}" -f $identityId) `
                -Body @{ display_name = $name; status = "DISABLED" } `
                -Header @{ "If-Match" = $etag }
            $etag = $patched.ETag
            $patchedExpiry = Get-SeedRequiredProperty -Value $patched.Json `
                -Name "credential_expires_at" -Context "service identity disable"
            $credentialExpiry = Assert-SeedCredentialExpiry -Expected $credentialExpiry -Actual $patchedExpiry `
                -Method $method -IdentityId $identityId -Context "profile carry"
        }

        [void] $Tenant.Identities.Add([pscustomobject]@{
            Id = $identityId; DisplayName = $name; Email = $null
            Type = "SERVICE_ACCOUNT"; Status = $status; ETag = $etag
            AuthMethod = $method; CredentialExpiresAt = $credentialExpiry
        })
    }
}

<#
.SYNOPSIS
Gives a few humans a real password and a few services a real API key.

.DESCRIPTION
Without this the only account anyone can sign into is the tenant admin, and every
permission-limited screen goes unverified.
#>
function Add-SeedCredentials
{
    param($Tenant, $Dataset, [string] $Password)

    $definition = $Tenant.Definition
    $humans = @($Tenant.Identities | Where-Object { $_.Type -eq "PERSON" -and $_.Status -eq "ENABLED" })
    $wanted = [Math]::Min($definition.Credentialed, $humans.Count)

    for ($i = 0; $i -lt $wanted; $i++)
    {
        $identity = $humans[$i]
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "setCredentials" -Method POST `
            -Route ("/identities/{0}:setCredentials" -f $identity.Id) `
            -Body @{ new_password = $Password } -AllowStatus @(409, 422)
        if (-not $result.Ok) { continue }
        [void] $Tenant.Credentialed.Add([pscustomobject]@{
            IdentityId = $identity.Id; DisplayName = $identity.DisplayName
            Email = $identity.Email; Password = $Password
        })
        $current = Invoke-SeedTenantApi -Tenant $Tenant -Context "password identity after setCredentials" `
            -Method GET -Route ("/identities/{0}" -f $identity.Id)
        Assert-SeedNullCredentialExpiry -Item $current.Json -IdentityId $identity.Id `
            -Context "password credential GET"
    }

    $services = @($Tenant.Identities | Where-Object { $_.Type -eq "SERVICE_ACCOUNT" })
    $rotations = [Math]::Min(2, $services.Count)
    for ($i = 0; $i -lt $rotations; $i++)
    {
        $identity = $services[$i]
        $oldExpiry = $identity.CredentialExpiresAt
        $lifetime = $Dataset.CredentialLifetimes[$identity.AuthMethod].RotateSeconds
        if ($identity.AuthMethod -eq "API_KEY")
        {
            $rotated = Invoke-SeedTenantApi -Tenant $Tenant -Context "rotateApiKey" -Method POST `
                -Route ("/identities/{0}:rotateApiKey" -f $identity.Id) `
                -Body @{ expires_in = $lifetime }
            $replacementExpiry = Get-SeedRequiredProperty -Value $rotated.Json -Name "expires_at" `
                -Context "API-key rotation"
            $apiKey = Get-SeedRequiredProperty -Value $rotated.Json -Name "api_key" `
                -Context "API-key rotation"
            Assert-SeedApiKeyCredential -Tenant $Tenant -ApiKey $apiKey `
                -Context ("rotated API-key proof [{0}]" -f $Tenant.Key)
            $rotated.Json.api_key = $null
            $apiKey = $null
        }
        else
        {
            $rotated = Invoke-SeedTenantApi -Tenant $Tenant -Context "rotateOauth2ClientSecret" `
                -Method POST -Route ("/identities/{0}:rotateOauth2ClientSecret" -f $identity.Id) `
                -Body @{ expires_in = $lifetime }
            $replacementExpiry = Get-SeedRequiredProperty -Value $rotated.Json `
                -Name "client_secret_expires_at" -Context "OAuth2 rotation"
            $clientId = Get-SeedRequiredProperty -Value $rotated.Json -Name "client_id" `
                -Context "OAuth2 rotation"
            $clientSecret = Get-SeedRequiredProperty -Value $rotated.Json -Name "client_secret" `
                -Context "OAuth2 rotation"
            if ($identity.Status -eq "ENABLED")
            {
                Assert-SeedOauth2ClientCredential -ClientId $clientId -ClientSecret $clientSecret `
                    -Context ("rotated OAuth2 identity {0}" -f $identity.Id)
            }
            else
            {
                Assert-SeedOauth2ClientCredentialRejected -ClientId $clientId `
                    -ClientSecret $clientSecret `
                    -Context ("rotated disabled OAuth2 identity {0}" -f $identity.Id)
            }
            $rotated.Json.client_secret = $null
            $clientSecret = $null
        }

        $current = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity after credential rotation" -Method GET `
            -Route ("/identities/{0}" -f $identity.Id)
        if ($current.Json.status -ne $identity.Status)
        {
            throw ("Credential rotation changed lifecycle status for tenant {0}, identity {1}: expected {2}, got {3}." `
                    -f $Tenant.Key, $identity.Id, $identity.Status, $current.Json.status)
        }
        $currentExpiry = Get-SeedRequiredProperty -Value $current.Json `
            -Name "credential_expires_at" -Context "identity GET after rotation"
        $currentExpiry = Assert-SeedCredentialExpiry -Expected $replacementExpiry -Actual $currentExpiry `
            -Method $identity.AuthMethod -IdentityId $identity.Id -Context "GET after rotation"
        if ([DateTimeOffset]::Parse([string] $oldExpiry) -eq [DateTimeOffset]::Parse([string] $currentExpiry))
        {
            throw ("Credential rotation did not replace expiry for identity {0} ({1})." `
                    -f $identity.Id, $identity.AuthMethod)
        }

        $history = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity history after credential rotation" `
            -Method GET -Route ("/identities/{0}/history" -f $identity.Id)
        $historyExpiries = @($history.Json.items | ForEach-Object { $_.credential_expires_at })
        $oldFound = @($historyExpiries | Where-Object {
            $null -ne $_ -and [DateTimeOffset]::Parse([string] $_) -eq [DateTimeOffset]::Parse([string] $oldExpiry)
        }).Count -gt 0
        $newFound = @($historyExpiries | Where-Object {
            $null -ne $_ -and [DateTimeOffset]::Parse([string] $_) -eq [DateTimeOffset]::Parse([string] $currentExpiry)
        }).Count -gt 0
        if (-not $oldFound -or -not $newFound)
        {
            throw ("Credential history omitted old/new expiry for identity {0} ({1})." `
                    -f $identity.Id, $identity.AuthMethod)
        }
        $identity.CredentialExpiresAt = $currentExpiry
    }
}

function Add-SeedLocalGrants
{
    param($Tenant, $Random)

    # Disabled roles remain in the dataset for lifecycle/empty-state UI, but the real grant
    # validator deliberately does not resolve them as assignable permissions. Every tenant has
    # the bootstrap-created Docs Contributor role, so use it as a fallback for sparse/Fast
    # tenants with no custom enabled roles. This keeps the identity-role list dense without
    # inflating the configured role totals.
    $roles = @($Tenant.Roles | Where-Object { $_.Status -eq "ENABLED" })
    if ($roles.Count -eq 0)
    {
        $roles = @([pscustomobject]@{
            Id = $Tenant.DocsRoleId; Name = "Docs Contributor"; Status = "ENABLED"
        })
    }
    if ($roles.Count -eq 0) { return }

    # The bootstrap admin already has its Admin role and is not present in Tenant.Identities.
    # Keep at most 20% of the tenant's total identities role-less; integer rounding therefore
    # favours assigning a role. Shuffle deterministically so role-less fixtures are not always
    # the service accounts, which are appended after people during identity creation.
    $identities = @($Tenant.Identities)
    for ($i = $identities.Count - 1; $i -gt 0; $i--)
    {
        $swapIndex = $Random.Next(0, $i + 1)
        $temporary = $identities[$i]
        $identities[$i] = $identities[$swapIndex]
        $identities[$swapIndex] = $temporary
    }
    # The public assignment resolver deliberately rejects disabled identities. Put disabled
    # fixtures into the role-less slice first, then fill any remaining 20% from shuffled live
    # identities.
    $enabledIdentities = @($identities | Where-Object { $_.Status -eq "ENABLED" })
    $disabledIdentities = @($identities | Where-Object { $_.Status -ne "ENABLED" })
    $identities = @($enabledIdentities) + @($disabledIdentities)
    $totalIdentityCount = $identities.Count + 1
    $withoutRoleCount = [int] [Math]::Floor($totalIdentityCount * 0.20)
    $localRoleGrantCount = [Math]::Max(0, $identities.Count - $withoutRoleCount)
    if ($localRoleGrantCount -gt $enabledIdentities.Count)
    {
        throw "Tenant $($Tenant.Key) does not have enough enabled identities for the 80% role target."
    }

    $index = 0
    foreach ($identity in $identities)
    {
        if ($roles.Count -gt 0 -and $index -lt $localRoleGrantCount)
        {
            $role = $roles[$index % $roles.Count]
            $roleGrant = Invoke-SeedTenantApi -Tenant $Tenant -Context "identity role" -Method PUT `
                -Route ("/identities/{0}/role" -f $identity.Id) `
                -Body @{ role_id = $role.Id } `
                -Header @{ "If-None-Match" = "*" }
            if (-not $roleGrant.Ok)
            {
                throw "Identity role grant unexpectedly failed for tenant $($Tenant.Key), identity $($identity.Id)."
            }
        }
        $index++
    }
}

function Add-SeedGroups
{
    param($Tenant, $Random, $AllTenants)

    $definition = $Tenant.Definition
    if ($definition.Groups -le 0) { return }

    # TENANT groups are only interesting when they name other parties, and every tenant already
    # exists by the time any tenant graph is built (bootstrap is phase 1).
    $tenantPool = New-Object System.Collections.ArrayList
    foreach ($key in $AllTenants.Keys) { [void] $tenantPool.Add($AllTenants[$key].TenantId) }

    $catalog = $script:SeedGroupCatalog
    $pools = @{
        ALIAS    = @($Tenant.Aliases | ForEach-Object { $_.Id })
        IDENTITY = @($Tenant.Identities | ForEach-Object { $_.Id })
        ROLE     = @($Tenant.Roles | Where-Object { $_.Status -eq "ENABLED" } | ForEach-Object { $_.Id })
        TENANT   = @($tenantPool.ToArray())
    }

    for ($i = 0; $i -lt $definition.Groups; $i++)
    {
        $template = $catalog[$i % $catalog.Count]
        $name = $template.Name
        if ($i -ge $catalog.Count) { $name = "{0} {1}" -f $template.Name, ([Math]::Floor($i / $catalog.Count) + 1) }

        $pool = @($pools[$template.Entity])
        if ($pool.Count -eq 0) { continue }
        $size = [Math]::Min($pool.Count, $Random.Next(1, [Math]::Min(12, $pool.Count + 1)))
        $members = @($pool | Get-Random -Count $size -SetSeed $Random.Next())

        $route = "/groups/"
        $storedEntity = $template.Entity
        if ($template.Entity -eq "TENANT")
        {
            # TENANT has no stable-id representation on any public response. Homogeneous groups
            # require stable-flagged member ids, so a client cannot lawfully construct one from
            # bootstrap/auth/directory data. PARTY is the public, round-trippable tenant grouping
            # surface and accepts the canonical row tenant ids returned by bootstrap.
            $partyMembers = @($members | ForEach-Object { @{ type = "TENANT"; value = $_ } })
            $body = @{ name = $name; description = $template.Description; members = $partyMembers }
            $route = "/groups/party"
            $storedEntity = "PARTY"
        }
        else
        {
            $body = @{
                entity_type = $template.Entity
                name        = $name
                description = $template.Description
                ids         = $members
            }
        }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "group" -Method POST `
            -Route $route -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok) { [void] $Tenant.CapHits.Add("group=$($result.Status)"); break }
        [void] $Tenant.Groups.Add([pscustomobject]@{
            Id = $result.Json.id; Name = $name; Entity = $storedEntity
        })
    }
}

function Invoke-SeedPhaseTenantGraph
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [string] $Password,
        [Parameter(Mandatory = $true)] [int] $Seed
    )

    Write-SeedPhase "Phase 3/9 - per-tenant graph (aliases, roles, attributes, contracts, identities, grants, groups)"
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        $random = New-SeedRandom ($Seed + $key.GetHashCode())

        Add-SeedAliases     -Tenant $tenant -Random $random
        Add-SeedRoles       -Tenant $tenant -Random $random
        Add-SeedTenantAttributeDefinitions -Tenant $tenant
        Add-SeedContracts   -Tenant $tenant -Random $random
        Add-SeedIdentities  -Tenant $tenant -Dataset $Dataset -Random $random -Password $Password
        Add-SeedCredentials -Tenant $tenant -Dataset $Dataset -Password $Password
        Add-SeedLocalGrants -Tenant $tenant -Random $random
        Add-SeedGroups      -Tenant $tenant -Random $random -AllTenants $Tenants

        Write-SeedStep ("{0,-10} aliases {1,-3} roles {2,-4} attrs {3} contracts {4,-3} identities {5,-4} groups {6,-4} caps-hit {7}" -f `
            $key, $tenant.Aliases.Count, $tenant.Roles.Count, $tenant.AttributeDefinitions.Count, `
            $tenant.ContractVersions.Count, $tenant.Identities.Count, `
            $tenant.Groups.Count, $tenant.CapHits.Count)
    }
}

# ---------------------------------------------------------------------------------------------
# Phase 4 - alias promotion (SQL)
# ---------------------------------------------------------------------------------------------

function Get-SeedInternalTenantId
{
    param([Parameter(Mandatory = $true)] $Tenant)

    $canonicalAlias = $Tenant.CanonicalAlias.ToString().Replace("'", "''")
    $output = @(Invoke-SeedSql -Sql @"
SELECT tenant_id
FROM de_schema.fn_alias_registry_resolve(
    ARRAY['CA'::CHAR(2)], ARRAY['$canonicalAlias'])
LIMIT 1;
"@ | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })

    $tenantId = 0
    if ($output.Count -ne 1 -or -not [int]::TryParse($output[0], [ref] $tenantId))
    {
        throw "Could not resolve internal tenant id for $($Tenant.Key) through its canonical alias."
    }
    return $tenantId
}

function Publish-SeedDomainAlias
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] $Alias
    )

    $tenantId = Get-SeedInternalTenantId -Tenant $Tenant
    $domain = $Alias.Value.ToString().Replace("'", "''")
    # Seed-only: the migration owner reads the already persisted HMAC tag and passes that exact
    # tag to the production verifier. The raw TXT value is neither reconstructed nor required.
    $sql = @"
BEGIN;
SELECT set_config('app.tenant_context', '$tenantId', TRUE);
SELECT COUNT(*)
FROM de_schema.fn_alias_domain_verify_publish(
    $tenantId,
    (SELECT stable_id FROM de_schema.alias
      WHERE tenant_id = $tenantId AND type = 'DM' AND normalized = '$domain'
        AND status = 'RQ' AND is_latest),
    ARRAY[(SELECT challenge.challenge_hash
           FROM de_schema.alias_domain_challenge challenge
           JOIN de_schema.alias requested ON requested.version_id = challenge.alias_version_id
           WHERE requested.tenant_id = $tenantId AND requested.type = 'DM'
             AND requested.normalized = '$domain' AND requested.status = 'RQ'
             AND requested.is_latest)]::BYTEA[],
    (SELECT created_by FROM de_schema.alias
      WHERE tenant_id = $tenantId AND type = 'DM' AND normalized = '$domain'
        AND status = 'RQ' AND is_latest)
);
DO `$seed`$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM de_schema.alias published
        JOIN de_schema.alias_domain_challenge challenge
          ON challenge.alias_stable_id = published.stable_id
        JOIN de_schema.alias_registry registry
          ON registry.alias_id = published.stable_id
        WHERE published.tenant_id = $tenantId AND published.type = 'DM'
          AND published.normalized = '$domain' AND published.status = 'PB'
          AND published.is_latest
          AND registry.type = 'DM' AND registry.normalized = '$domain'
          AND registry.status = 'EN' AND registry.tenant_id = $tenantId
          AND challenge.verified_at = published.published_at
          AND (SELECT ARRAY_AGG(BTRIM(history.status) ORDER BY history.version)
               FROM de_schema.alias history
               WHERE history.stable_id = published.stable_id) = ARRAY['RQ', 'VR', 'PB']
    ) THEN
        RAISE EXCEPTION 'seed DOMAIN publication close-loop assertion failed';
    END IF;
END
`$seed`$;
WITH published AS (
    SELECT * FROM de_schema.alias
    WHERE tenant_id = $tenantId AND type = 'DM' AND normalized = '$domain'
      AND status = 'PB' AND is_latest
)
SELECT CONCAT_WS('|', 'PUBLISHED', published.stable_id,
    TO_CHAR(challenge.expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
FROM published
JOIN de_schema.alias_domain_challenge challenge
  ON challenge.alias_stable_id = published.stable_id
JOIN de_schema.alias_registry registry
  ON registry.alias_id = published.stable_id
WHERE registry.type = 'DM' AND registry.normalized = '$domain'
  AND registry.status = 'EN' AND registry.tenant_id = $tenantId
  AND challenge.verified_at = published.published_at
  AND (SELECT ARRAY_AGG(BTRIM(history.status) ORDER BY history.version)
       FROM de_schema.alias history
       WHERE history.stable_id = published.stable_id) = ARRAY['RQ', 'VR', 'PB'];
COMMIT;
"@
    $output = @(Invoke-SeedSql -Sql $sql | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
    $proof = @($output | Where-Object { $_ -like "PUBLISHED|*" })
    if ($proof.Count -ne 1)
    {
        throw "Seed-only DOMAIN publication did not close-loop the stored-tag transition for $($Alias.Value)."
    }
    $parts = $proof[0].Split('|')
    $Alias.State = "PUBLISHED"
    $Alias.ChallengeExpiresAt = $parts[2]
    [void] $Tenant.PublishedAddresses.Add(("domain:{0}" -f $Alias.Value))
}

function Expire-SeedDomainAlias
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] $Alias
    )

    $tenantId = Get-SeedInternalTenantId -Tenant $Tenant
    $domain = $Alias.Value.ToString().Replace("'", "''")
    # Seed-only fixture maintenance. Both FORCE RLS settings are restored in the same
    # transaction; any failed assertion rolls back the timestamp updates and ALTERs together.
    $sql = @"
BEGIN;
SELECT set_config('app.tenant_context', '$tenantId', TRUE);
ALTER TABLE de_schema.alias NO FORCE ROW LEVEL SECURITY;
ALTER TABLE de_schema.alias_domain_challenge NO FORCE ROW LEVEL SECURITY;
WITH clock AS MATERIALIZED (
    SELECT NOW() - INTERVAL '2 hours' AS created_at,
           NOW() - INTERVAL '1 hour' AS expires_at
), target AS MATERIALIZED (
    SELECT version_id, stable_id
    FROM de_schema.alias
    WHERE tenant_id = $tenantId AND type = 'DM' AND normalized = '$domain'
      AND status = 'RQ' AND is_latest
), updated_alias AS (
    UPDATE de_schema.alias alias_version
    SET created_at = clock.created_at,
        requested_at = clock.created_at,
        verification_expires_at = clock.expires_at
    FROM target, clock
    WHERE alias_version.version_id = target.version_id
    RETURNING alias_version.version_id
), updated_challenge AS (
    UPDATE de_schema.alias_domain_challenge challenge
    SET created_at = clock.created_at,
        expires_at = clock.expires_at
    FROM target, clock
    WHERE challenge.alias_version_id = target.version_id
    RETURNING challenge.alias_version_id
)
SELECT CONCAT_WS('|', 'BACKDATED',
    (SELECT COUNT(*) FROM updated_alias),
    (SELECT COUNT(*) FROM updated_challenge));
ALTER TABLE de_schema.alias_domain_challenge FORCE ROW LEVEL SECURITY;
ALTER TABLE de_schema.alias FORCE ROW LEVEL SECURITY;
DO `$seed`$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM de_schema.alias alias_version
        JOIN de_schema.alias_domain_challenge challenge
          ON challenge.alias_version_id = alias_version.version_id
        WHERE alias_version.tenant_id = $tenantId AND alias_version.type = 'DM'
          AND alias_version.normalized = '$domain' AND alias_version.status = 'RQ'
          AND alias_version.is_latest
          AND alias_version.created_at = alias_version.requested_at
          AND alias_version.created_at = challenge.created_at
          AND alias_version.verification_expires_at = challenge.expires_at
          AND challenge.created_at < challenge.expires_at
          AND challenge.expires_at <= NOW()
          AND (SELECT relforcerowsecurity FROM pg_class
               WHERE oid = 'de_schema.alias'::REGCLASS)
          AND (SELECT relforcerowsecurity FROM pg_class
               WHERE oid = 'de_schema.alias_domain_challenge'::REGCLASS)
    ) THEN
        RAISE EXCEPTION 'seed DOMAIN expiry/FORCE-RLS close-loop assertion failed';
    END IF;
END
`$seed`$;
SELECT CONCAT_WS('|', 'EXPIRED', alias_version.stable_id,
    TO_CHAR(challenge.expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
FROM de_schema.alias alias_version
JOIN de_schema.alias_domain_challenge challenge
  ON challenge.alias_version_id = alias_version.version_id
WHERE alias_version.tenant_id = $tenantId AND alias_version.type = 'DM'
  AND alias_version.normalized = '$domain' AND alias_version.status = 'RQ'
  AND alias_version.is_latest
  AND alias_version.created_at = alias_version.requested_at
  AND alias_version.created_at = challenge.created_at
  AND alias_version.verification_expires_at = challenge.expires_at
  AND challenge.created_at < challenge.expires_at
  AND challenge.expires_at <= NOW()
  AND (SELECT relforcerowsecurity FROM pg_class
       WHERE oid = 'de_schema.alias'::REGCLASS)
  AND (SELECT relforcerowsecurity FROM pg_class
       WHERE oid = 'de_schema.alias_domain_challenge'::REGCLASS);
COMMIT;
"@
    $output = @(Invoke-SeedSql -Sql $sql | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
    if ($output -notcontains "BACKDATED|1|1")
    {
        throw "Expired DOMAIN fixture did not update exactly one anchored alias/challenge pair for $($Alias.Value)."
    }
    $proof = @($output | Where-Object { $_ -like "EXPIRED|*" })
    if ($proof.Count -ne 1)
    {
        throw "Expired DOMAIN fixture did not prove shared database-time expiry and restored FORCE RLS for $($Alias.Value)."
    }
    $Alias.State = "EXPIRED"
    $Alias.ChallengeExpiresAt = $proof[0].Split('|')[2]
}

function Get-SeedDomainClaimCounts
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] [string] $Domain
    )
    $tenantId = Get-SeedInternalTenantId -Tenant $Tenant
    $normalized = $Domain.Replace("'", "''")
    $output = @(Invoke-SeedSql -Sql @"
SELECT CONCAT_WS('|',
    (SELECT COUNT(*) FROM de_schema.alias
     WHERE tenant_id = $tenantId AND type = 'DM' AND normalized = '$normalized'),
    (SELECT COUNT(*) FROM de_schema.alias_domain_challenge
     WHERE tenant_id = $tenantId AND target_domain = '$normalized'));
"@ | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
    if ($output.Count -ne 1) { throw "Could not count claimed-domain rows for tenant $($Tenant.Key)." }
    return $output[0]
}

function Assert-SeedClaimedDomainRejected
{
    param(
        [Parameter(Mandatory = $true)] $Claimant,
        [Parameter(Mandatory = $true)] [string] $Domain
    )
    $before = Get-SeedDomainClaimCounts -Tenant $Claimant -Domain $Domain
    $result = Invoke-SeedTenantApi -Tenant $Claimant -Context "claimed DOMAIN proof" -Method POST `
        -Route "/aliases/" -Body @{ type = "DOMAIN"; value = $Domain; valid_for_months = 12 } -AllowStatus @(409)
    $expectedDetail = "This alias is already verified for a tenant. If you believe it was verified incorrectly, contact support."
    $problemCode = $null
    if ($null -ne $result.Json -and $result.Json.PSObject.Properties["properties"] -and
        $null -ne $result.Json.properties -and $result.Json.properties.PSObject.Properties["code"])
    {
        $problemCode = $result.Json.properties.code
    }
    if ($result.Ok -or $result.Status -ne 409 -or $null -eq $result.Json -or
        $problemCode -ne "ALIAS_ALREADY_CLAIMED" -or $result.Json.detail -ne $expectedDetail)
    {
        throw "Cross-tenant claimed DOMAIN POST did not return exact 409 ALIAS_ALREADY_CLAIMED support guidance."
    }
    $after = Get-SeedDomainClaimCounts -Tenant $Claimant -Domain $Domain
    if ($after -ne $before)
    {
        throw "Cross-tenant claimed DOMAIN POST created an alias or challenge row ($before -> $after)."
    }
    Write-SeedStep ("claimed domain {0} rejected for {1} with exact 409 and no row" -f $Domain, $Claimant.Key)
}

function Confirm-SeedEmailAlias
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] $Alias
    )
    if ($Alias.Code -notmatch '^[0-9]{6}$')
    {
        throw "Alias create returned no code for $($Alias.Value). The seed needs app.tenant-init.seed-echo on loopback QA."
    }
    $route = "/aliases/{0}:verify" -f $Alias.Id
    $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias EMAIL verify" -Method POST `
        -Route $route -Body @{ code = $Alias.Code } -AllowStatus @(410)
    if ($result.Status -eq 410)
    {
        # A long run outlives the 15 minutes of the first code.
        $sent = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias EMAIL send-code" -Method POST `
            -Route ("/aliases/{0}:send-code" -f $Alias.Id)
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "alias EMAIL verify" -Method POST `
            -Route $route -Body @{ code = [string] $sent.Json.verification.code }
    }
    if ($result.Json.status -ne "PUBLISHED") { throw "EMAIL alias $($Alias.Value) was not published." }
}

function Complete-SeedVatReview
{
    param(
        [Parameter(Mandatory = $true)] $Alias,
        [Parameter(Mandatory = $true)] [string] $Decision,
        [Parameter(Mandatory = $true)] [string] $ExpectedStatus
    )
    if ($Alias.Reference -notmatch '^VAT-[2-9A-HJ-NP-Z]{8}$')
    {
        throw "Alias create returned no reference for $($Alias.Value)."
    }
    $output = @(Invoke-SeedSql -Sql @"
SET ROLE aliasdomainverifier_role;
SELECT out_status FROM de_schema.fn_alias_vat_review('$($Alias.Reference)',
    (SELECT id FROM de_schema.backoffice_operator WHERE is_active ORDER BY id LIMIT 1), $Decision);
"@ | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
    if ($output.Count -ne 1 -or $output[0] -ne $ExpectedStatus)
    {
        throw "VAT review of $($Alias.Value) did not end as $ExpectedStatus."
    }
}

<#
.SYNOPSIS
Walks verifiable aliases to PUBLISHED, leaving a deliberate spread of lifecycle states behind.

.DESCRIPTION
AliasCommandMapper lands EMAIL, VAT_ID, and DOMAIN aliases in REQUESTED. An EMAIL is verified through
the public API with the code that a loopback seed call gets back. A VAT_ID is decided with the review
function of the operator. Selected DOMAIN rows use a seed-only migration-owner
path that reads the stored challenge tag and calls the production verifier; no raw DNS value is
reconstructed. A separate migration-owner transaction creates the deliberate expired DOMAIN.
This must happen before documents are sent because only published aliases resolve.
#>
function Invoke-SeedPhaseAliasPromotion
{
    param([Parameter(Mandatory = $true)] $Tenants)

    Write-SeedPhase "Phase 4/9 - promoting aliases and anchoring DOMAIN lifecycle fixtures"

    $promoted = 0
    $index = 0
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        $verifiable = @($tenant.Aliases | Where-Object { $_.Type -eq "EMAIL" -or $_.Type -eq "VAT_ID" })
        foreach ($alias in $verifiable)
        {
            $index++
            $normalized = $alias.Value.ToLowerInvariant()
            $typeCode = "EM"
            if ($alias.Type -eq "VAT_ID") { $typeCode = "VA" }

            # Leave a spread of non-published states so every lifecycle badge has data.
            $terminal = "PB"
            $reject = "NULL"
            if ($index % 11 -eq 4) { $terminal = "RQ" }
            elseif ($index % 11 -eq 7) { $terminal = "IP" }
            elseif ($index % 17 -eq 9) { $terminal = "RJ"; $reject = "'NR'" }

            if ($terminal -eq "RQ") { continue }

            if ($terminal -eq "PB")
            {
                if ($alias.Type -eq "EMAIL") { Confirm-SeedEmailAlias -Tenant $tenant -Alias $alias }
                else { Complete-SeedVatReview -Alias $alias -Decision "TRUE, NULL, NULL" -ExpectedStatus "PB" }
            }
            elseif ($terminal -eq "RJ" -and $alias.Type -eq "VAT_ID")
            {
                Complete-SeedVatReview -Alias $alias -Decision "FALSE, 'NR', NULL" -ExpectedStatus "RJ"
            }
            else
            {
                # Neither state has an API: a claim in progress, and a rejected email address.
                $canonicalAlias = $tenant.CanonicalAlias.ToString().Replace("'", "''")
                $sql = @"
SELECT set_config(
    'app.tenant_context',
    (SELECT tenant_id::TEXT
       FROM de_schema.fn_alias_registry_resolve(
           ARRAY['CA'::CHAR(2)], ARRAY['$canonicalAlias'])
      LIMIT 1),
    FALSE);
SELECT 1 FROM de_schema.fn_alias_transition(
    CURRENT_SETTING('app.tenant_context')::INT,
    '$typeCode', '$normalized', '$terminal',
    (SELECT version_id FROM de_schema.identity
      WHERE tenant_id = CURRENT_SETTING('app.tenant_context')::INT
      ORDER BY version_id LIMIT 1),
    NULL, NULL, NULL, NULL, NULL, $reject, NULL);
"@
                Invoke-SeedSql -Sql $sql -Quiet | Out-Null
            }

            if ($terminal -eq "PB")
            {
                $prefix = "email"
                if ($alias.Type -eq "VAT_ID") { $prefix = "vat_id" }
                [void] $tenant.PublishedAddresses.Add(("{0}:{1}" -f $prefix, $alias.Value))
                $promoted++
            }
        }
    }

    $publishedDomain = $null
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        foreach ($alias in @($tenant.Aliases | Where-Object { $_.Type -eq "DOMAIN" }))
        {
            if ($alias.TargetState -eq "PUBLISHED")
            {
                Publish-SeedDomainAlias -Tenant $tenant -Alias $alias
                $publishedDomain = [pscustomobject]@{ Tenant = $tenant; Alias = $alias }
                $promoted++
            }
            elseif ($alias.TargetState -eq "EXPIRED")
            {
                Expire-SeedDomainAlias -Tenant $tenant -Alias $alias
            }
        }
    }
    if ($null -eq $publishedDomain) { throw "Dataset did not produce a published DOMAIN fixture." }
    $claimant = @($Tenants.Values | Where-Object { $_.TenantId -ne $publishedDomain.Tenant.TenantId })[0]
    Assert-SeedClaimedDomainRejected -Claimant $claimant -Domain $publishedDomain.Alias.Value

    Write-SeedStep "published $promoted verifiable aliases; retained requested, expired, in-progress, and rejected UI states"
}

# ---------------------------------------------------------------------------------------------
# Phase 5 - cross-tenant
# ---------------------------------------------------------------------------------------------

function Add-SeedContractShares
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $Dataset
    )

    $records = New-Object System.Collections.ArrayList
    foreach ($fixture in $Dataset.ContractShares)
    {
        if (-not $Tenants.Contains($fixture.Owner) -or -not $Tenants.Contains($fixture.Grantee))
        {
            throw "Contract-share fixture references a missing tenant: $($fixture.Owner) -> $($fixture.Grantee)."
        }
        $owner = $Tenants[$fixture.Owner]
        $grantee = $Tenants[$fixture.Grantee]
        if ($owner.ContractVersions.Count -eq 0)
        {
            throw "Contract-share owner '$($fixture.Owner)' has no Contracts."
        }

        $ordinal = [int] $fixture.VersionOrdinal
        if ($ordinal -lt 0) { $ordinal = $owner.ContractVersions.Count - 1 }
        if ($ordinal -lt 0 -or $ordinal -ge $owner.ContractVersions.Count)
        {
            throw ("Contract-share ordinal {0} is outside owner '{1}' inventory of {2} Contracts." -f `
                $fixture.VersionOrdinal, $fixture.Owner, $owner.ContractVersions.Count)
        }
        $contractVersion = $owner.ContractVersions[$ordinal]
        $route = "/contracts/{0}/shares/{1}" -f $contractVersion.Id, $grantee.TenantId
        $created = Invoke-SeedTenantApi -Tenant $owner -Context "contract share" -Method PUT `
            -Route $route -Header @{ "If-None-Match" = "*" } -AllowStatus @(409, 412, 428)

        $expectsConflict = $fixture.Contains("ExpectedConflict") -and [bool] $fixture.ExpectedConflict
        if ($expectsConflict)
        {
            if ($created.Ok -or $created.Status -ne 409)
            {
                throw ("Self Contract-share fixture expected 409 but received {0}." -f $created.Status)
            }
            [void] $records.Add([pscustomobject]@{
                Kind = "CONTRACT"; Owner = $owner.DisplayName; Grantee = $grantee.DisplayName
                OwnerKey = $owner.Key; GranteeKey = $grantee.Key
                ContractId = $contractVersion.Id
                ContractVersion = $contractVersion.PublicVersion; Status = "REJECTED_SELF_SHARE"
                ExpectedConflict = $true; ETag = $null
            })
            continue
        }
        if (-not $created.Ok)
        {
            throw ("Contract share {0} -> {1} for {2} failed with status {3}." -f `
                $fixture.Owner, $fixture.Grantee, $contractVersion.Id, $created.Status)
        }

        $current = $created
        $status = "ENABLED"
        if ($fixture.Status -eq "DISABLED")
        {
            $current = Invoke-SeedTenantApi -Tenant $owner -Context "contract share disable" `
                -Method PATCH -Route ("{0}/status" -f $route) -Body @{ status = "DISABLED" } `
                -Header @{ "If-Match" = $created.ETag } -AllowStatus @(409, 412, 422, 428)
            if (-not $current.Ok)
            {
                throw ("Contract share disable {0} -> {1} for {2} failed with status {3}." -f `
                    $fixture.Owner, $fixture.Grantee, $contractVersion.Id, $current.Status)
            }
            $status = "DISABLED"
        }

        $record = [pscustomobject]@{
            Kind = "CONTRACT"; Owner = $owner.DisplayName; Grantee = $grantee.DisplayName
            OwnerKey = $owner.Key; GranteeKey = $grantee.Key
            ContractId = $contractVersion.Id
            ContractVersion = $contractVersion.PublicVersion; Status = $status
            ExpectedConflict = $false; ETag = $current.ETag
        }
        [void] $owner.ContractShares.Add($record)
        [void] $records.Add($record)
        Write-SeedStep ("contract {0} v{1} {2} -> {3} ({4})" -f `
            $contractVersion.Name, $contractVersion.PublicVersion, $fixture.Owner, $fixture.Grantee, $status)
    }
    return $records
}

function New-SeedMappingAttributes
{
    # Copies what the source always has, and leaves out an optional attribute that it does not send.
    param($Source, $Target)

    $sourceByKey = @{}
    foreach ($attribute in @($Source.Attributes)) { $sourceByKey[[string] $attribute.key] = $attribute }

    $attributes = [ordered]@{}
    foreach ($attribute in @($Target.Attributes))
    {
        $key = [string] $attribute.key
        if (-not $sourceByKey.ContainsKey($key)) { continue }
        $copy = @{ attribute = $key }
        if ($key -eq "purpose")
        {
            # A later public version of the source can have purposes that the target does not know.
            $attributes[$key] = @{ try = $copy; else = @{ const = "STANDARD" } }
        }
        elseif ($attribute.required) { $attributes[$key] = $copy }
        else { $attributes[$key] = @{ try = $copy; else = "OMIT" } }
    }
    return $attributes
}

function Add-SeedMapping
{
    param($Tenant, $Source, $Target, [string] $Description, $Body, [string] $OnRaise)

    $request = [ordered]@{
        source_contract_id = $Source.Id
        target_contract_id = $Target.Id
        description     = $Description
        on_raise        = $(if ($OnRaise) { $OnRaise } else { $null })
        body            = $Body
        attributes      = New-SeedMappingAttributes -Source $Source -Target $Target
    }
    $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "mapping" -Method POST `
        -Route "/mappings/" -Body $request -AllowStatus @(400, 404, 409)
    if (-not $result.Ok) { throw "Mapping '$Description' of '$($Tenant.Key)' failed with status $($result.Status)." }
    if ([bool] $result.Json.can_raise -ne [bool] $OnRaise)
    {
        throw "Mapping '$Description' of '$($Tenant.Key)' has an unexpected can_raise."
    }
    [void] $Tenant.Mappings.Add([ordered]@{
        id = $result.Json.id; source_contract_id = $Source.Id; target_contract_id = $Target.Id
        source_name = $Source.Name; target_name = $Target.Name; can_raise = [bool] $OnRaise
    })
}

function Add-SeedMappings
{
    <#
    Three kinds, so that the list shows each: a version upgrade that cannot fail, an order turned into a
    confirmation that can raise, and the Contract of a partner turned into the own one.
    #>
    param($Tenants, $ShareRecords)

    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        foreach ($contract in @($tenant.Contracts | Where-Object { $_.Versions.Count -gt 1 }))
        {
            Add-SeedMapping -Tenant $tenant -Source $contract.Versions[0] -Target $contract.Versions[1] `
                -Description ("{0}: da v1 a v2" -f $contract.Name) -Body @{ get = "" } -OnRaise ""
        }

        $order = $tenant.Contracts | Where-Object { $_.TemplateName -eq "Ordine di Acquisto" } | Select-Object -First 1
        $reply = $tenant.Contracts | Where-Object { $_.TemplateName -eq "Conferma Ordine" } | Select-Object -First 1
        if ($order -and $reply)
        {
            Add-SeedMapping -Tenant $tenant -Source $order.Versions[0] -Target $reply.Versions[0] `
                -Description "Ordine confermato, solo con data di consegna" -OnRaise "REPORT" -Body @{ object = [ordered]@{
                    ordine_riferimento = @{ get = "/numero_ordine" }
                    stato              = @{ const = "ACCETTATO" }
                    data_consegna      = @{ try = @{ get = "/consegna" }; else = "RAISE" }
                } }
        }
    }

    foreach ($record in @($ShareRecords | Where-Object { $_.Kind -eq "CONTRACT" -and $_.Status -eq "ENABLED" }))
    {
        $source = $Tenants[$record.OwnerKey].ContractVersions | Where-Object { $_.Id -eq $record.ContractId } |
            Select-Object -First 1
        $grantee = $Tenants[$record.GranteeKey]
        $target = $grantee.Contracts | Where-Object { $_.TemplateName -eq $source.TemplateName } | Select-Object -First 1
        if (-not $target) { continue }
        Add-SeedMapping -Tenant $grantee -Source $source -Target $target.Versions[0] `
            -Description ("{0} di {1}" -f $source.Name, $record.Owner) -Body @{ get = "" } -OnRaise ""
    }

    foreach ($key in $Tenants.Keys)
    {
        Write-SeedStep ("{0,-10} mappings {1}" -f $key, $Tenants[$key].Mappings.Count)
    }
}

function Invoke-SeedPhaseCrossTenant
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [int] $Seed
    )

    Write-SeedPhase "Phase 5/9 - Contract shares, identity shares, foreign grants and party groups"
    $random = New-SeedRandom ($Seed + 977)
    $records = New-Object System.Collections.ArrayList

    foreach ($record in @(Add-SeedContractShares -Tenants $Tenants -Dataset $Dataset))
    {
        [void] $records.Add($record)
    }

    Add-SeedMappings -Tenants $Tenants -ShareRecords @($records)

    foreach ($share in $Dataset.Shares)
    {
        if (-not $Tenants.Contains($share.Owner) -or -not $Tenants.Contains($share.Grantee)) { continue }
        $owner = $Tenants[$share.Owner]
        $grantee = $Tenants[$share.Grantee]

        $subjectId = $owner.AdminIdentityId
        $subjectName = "admin"
        if ($share.Subject -eq "human")
        {
            $candidate = @($owner.Identities | Where-Object { $_.Type -eq "PERSON" -and $_.Status -eq "ENABLED" })
            if ($candidate.Count -gt 0) { $subjectId = $candidate[0].Id; $subjectName = $candidate[0].DisplayName }
        }
        elseif ($share.Subject -eq "service")
        {
            $candidate = @($owner.Identities | Where-Object { $_.Type -eq "SERVICE_ACCOUNT" })
            if ($candidate.Count -gt 0) { $subjectId = $candidate[0].Id; $subjectName = $candidate[0].DisplayName }
        }

        # Owner side: publish the identity to the other tenant.
        $created = Invoke-SeedTenantApi -Tenant $owner -Context "identity share" -Method PUT `
            -Route ("/identities/{0}/shares/{1}" -f $subjectId, $grantee.TenantId) `
            -Body @{ allow_roles = $true; allow_povs = $true; single_use = $false } `
            -Header @{ "If-None-Match" = "*" } -AllowStatus @(409, 412, 422, 428)
        if (-not $created.Ok)
        {
            Write-SeedWarn ("share {0} -> {1} refused with {2}" -f $share.Owner, $share.Grantee, $created.Status)
            continue
        }

        $grantedRole = $null
        if ($share.Grant)
        {
            # Grantee side: its own role, granted back to the shared identity. The POV
            # follows in Invoke-SeedPhasePovs.
            $roles = @($grantee.Roles | Where-Object { $_.Status -eq "ENABLED" })
            if ($roles.Count -gt 0)
            {
                $role = $roles[$random.Next(0, $roles.Count)]
                $result = Invoke-SeedTenantApi -Tenant $grantee -Context "foreign role grant" -Method PUT `
                    -Route ("/identities/{0}/role" -f $subjectId) -Body @{ role_id = $role.Id } `
                    -Header @{ "If-None-Match" = "*" } -AllowStatus @(403, 409, 412, 422, 428)
                if ($result.Ok) { $grantedRole = $role.Name }
            }

        }

        # Status patches need the current ETag; re-read the share to get it.
        if ($share.OwnerStatus -eq "DISABLED")
        {
            $current = Invoke-SeedTenantApi -Tenant $owner -Context "share read" -Method GET `
                -Route ("/identities/{0}/shares/{1}" -f $subjectId, $grantee.TenantId) -AllowStatus @(404)
            if ($current.Ok)
            {
                Invoke-SeedTenantApi -Tenant $owner -Context "share disable" -Method PATCH `
                    -Route ("/identities/{0}/shares/{1}/status" -f $subjectId, $grantee.TenantId) `
                    -Body @{ status = "DISABLED" } -Header @{ "If-Match" = $current.ETag } `
                    -AllowStatus @(409, 412, 422, 428) | Out-Null
            }
        }

        # Discovery read from the grantee side, so the discovery list is exercised too.
        Invoke-SeedTenantApi -Tenant $grantee -Context "share discovery" -Method GET `
            -Route "/identity-share-discovery" -AllowStatus @(403, 404) | Out-Null

        [void] $records.Add([pscustomobject]@{
            Kind = "IDENTITY"
            Owner = $owner.DisplayName; Grantee = $grantee.DisplayName
            Identity = $subjectName; Role = $grantedRole; Pov = $null; Stream = $null
            IdentityId = $subjectId; GranteeKey = $grantee.Key; Grant = [bool] $share.Grant
            OwnerStatus = $share.OwnerStatus
        })
        Write-SeedStep ("{0} -> {1} ({2})" -f $share.Owner, $share.Grantee, $subjectName)
    }

    # Party groups mix foreign tenant ids with foreign published alias addresses.
    $partyHosts = @("aurora", "bellini", "dogane")
    $catalog = $Dataset.PartyGroupCatalog
    $catalogIndex = 0
    foreach ($hostKey in $partyHosts)
    {
        if (-not $Tenants.Contains($hostKey)) { continue }
        $tenant = $Tenants[$hostKey]

        $members = New-Object System.Collections.ArrayList
        foreach ($otherKey in $Tenants.Keys)
        {
            if ($otherKey -eq $hostKey) { continue }
            $other = $Tenants[$otherKey]
            [void] $members.Add(@{ type = "TENANT"; value = $other.TenantId })
            if ($other.PublishedAddresses.Count -gt 0)
            {
                [void] $members.Add(@{ type = "ALIAS"; value = $other.PublishedAddresses[0] })
            }
        }
        if ($members.Count -eq 0) { continue }

        $template = $catalog[$catalogIndex % $catalog.Count]
        $catalogIndex++
        $result = Invoke-SeedTenantApi -Tenant $tenant -Context "party group" -Method POST `
            -Route "/groups/party" `
            -Body @{ name = $template.Name; description = $template.Description; members = $members.ToArray() } `
            -AllowStatus @(409, 422)
        if ($result.Ok)
        {
            [void] $tenant.Groups.Add([pscustomobject]@{
                Id = $result.Json.id; Name = $template.Name; Entity = "PARTY"
            })
            Write-SeedStep ("party group '{0}' on {1} with {2} members" -f $template.Name, $hostKey, $members.Count)
        }
    }

    return $records
}

# ---------------------------------------------------------------------------------------------
# Phase 6 - documents
# ---------------------------------------------------------------------------------------------

function New-SeedDocumentPayload
{
    param([string] $TemplateName, $Random, [int] $Ordinal)

    switch ($TemplateName)
    {
        "Fattura Elettronica PA" {
            $imponibile = [Math]::Round($Random.NextDouble() * 9000 + 100, 2)
            $iva = [Math]::Round($imponibile * 0.22, 2)
            return @{
                numero = ("FT-{0}-{1:0000}" -f (Get-Date).Year, $Ordinal)
                data = (Get-Date).ToString("yyyy-MM-dd")
                imponibile = $imponibile
                iva = $iva
                totale = [Math]::Round($imponibile + $iva, 2)
                cig = ("Z{0:X7}" -f $Random.Next(1048576, 16777215))
            }
        }
        "Ordine di Acquisto" {
            $lines = New-Object System.Collections.ArrayList
            $count = $Random.Next(1, 6)
            for ($i = 0; $i -lt $count; $i++)
            {
                [void] $lines.Add(@{
                    codice = ("ART-{0:0000}" -f $Random.Next(1, 9999))
                    descrizione = "Materiale di consumo"
                    quantita = $Random.Next(1, 250)
                    prezzo = [Math]::Round($Random.NextDouble() * 400 + 5, 2)
                })
            }
            return @{
                numero_ordine = ("ODA-{0:00000}" -f $Ordinal)
                data = (Get-Date).ToString("yyyy-MM-dd")
                consegna = (Get-Date).AddDays($Random.Next(3, 45)).ToString("yyyy-MM-dd")
                righe = $lines.ToArray()
            }
        }
        "Documento di Trasporto" {
            return @{
                numero_ddt = ("DDT-{0:00000}" -f $Ordinal)
                data = (Get-Date).ToString("yyyy-MM-dd")
                vettore = "Cormorano Trasporti S.r.l."
                colli = $Random.Next(1, 40)
                peso_kg = [Math]::Round($Random.NextDouble() * 1800 + 10, 1)
                destinazione = "Verona"
            }
        }
        "Lettera di Vettura CMR" {
            return @{
                cmr = ("CMR-{0:000000}" -f $Ordinal)
                mittente = "Aurora Logistics S.r.l."
                destinatario = "Nordwind Spedition GmbH"
                luogo_carico = "Verona"
                luogo_scarico = "Hamburg"
                targa = ("{0}{1} {2:000} {3}{4}" -f "F", "G", $Random.Next(1, 999), "P", "T")
            }
        }
        "Dichiarazione Doganale Export" {
            return @{
                mrn = ("{0}IT{1:00000000}" -f (Get-Date).ToString("yy"), $Random.Next(1, 99999999))
                regime = "1000"
                valore_statistico = [Math]::Round($Random.NextDouble() * 50000 + 500, 2)
                paese_destinazione = "CH"
                voce_doganale = "84713000"
            }
        }
        "Rilascio Lotto Farmaceutico" {
            $esito = "CONFORME"
            if ($Random.Next(0, 12) -eq 0) { $esito = "NON_CONFORME" }
            return @{
                lotto = ("L{0:000000}" -f $Random.Next(1, 999999))
                aic = ("{0:000000000}" -f $Random.Next(1, 999999999))
                data_rilascio = (Get-Date).ToString("yyyy-MM-dd")
                esito = $esito
                qp = "Dott.ssa Elena Costa"
            }
        }
        "Notifica Legale" {
            return @{
                protocollo = ("PROT-{0}-{1:00000}" -f (Get-Date).Year, $Ordinal)
                oggetto = "Diffida ad adempiere"
                corpo = ("Con la presente si comunica quanto segue. " * $Random.Next(1, 12))
            }
        }
        default {
            $stato = @("ACCETTATO", "PARZIALE", "RIFIUTATO")[$Random.Next(0, 3)]
            return @{
                ordine_riferimento = ("ODA-{0:00000}" -f $Ordinal)
                stato = $stato
                data_consegna = (Get-Date).AddDays($Random.Next(1, 30)).ToString("yyyy-MM-dd")
            }
        }
    }
}

function New-SeedDocumentAttributes
{
    param(
        [Parameter(Mandatory = $true)] $ContractVersion,
        [Parameter(Mandatory = $true)] [int] $Ordinal
    )

    $snapshotKeys = @{}
    foreach ($definition in @($ContractVersion.Attributes))
    {
        $snapshotKeys[[string] $definition.key] = $definition
    }
    if (-not $snapshotKeys.ContainsKey("purpose") -or
        -not $snapshotKeys.ContainsKey("document_no"))
    {
        throw "Contract '$($ContractVersion.Id)' lacks the required seed attribute snapshot."
    }

    # Keys are inserted in frozen ASCII order. `document_no` is deliberately absent: its value is
    # inferred from the payload through the exact version's JSON pointer.
    $attributes = [ordered]@{}
    if ($snapshotKeys.ContainsKey("channel"))
    {
        if ($Ordinal % 3 -eq 0) { $attributes["channel"] = $null }
        elseif ($Ordinal % 3 -eq 1) { $attributes["channel"] = "API" }
    }
    if ($snapshotKeys.ContainsKey("comment"))
    {
        if ($Ordinal % 4 -eq 0) { $attributes["comment"] = $null }
        elseif ($Ordinal % 4 -eq 1) { $attributes["comment"] = "Seed note $Ordinal" }
    }
    $attributes["purpose"] = @("STANDARD", "EXPRESS", "AUDIT")[$Ordinal % 3]
    if ($snapshotKeys.ContainsKey("region") -and $Ordinal % 2 -eq 0)
    {
        $attributes["region"] = $(if ($Ordinal % 4 -eq 0) { "EU" } else { "NON_EU" })
    }
    return $attributes
}

function Invoke-SeedDocumentChunk
{
    param(
        [Parameter(Mandatory = $true)] $Tenant,
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [int] $Seed,
        [Parameter(Mandatory = $true)] [int] $StartOrdinal,
        [Parameter(Mandatory = $true)] [int] $Count,
        [string] $Password
    )

    Add-Type -AssemblyName System.Net.Http
    $random = New-SeedRandom ($Seed + 4231 + $Tenant.Key.GetHashCode() + ($StartOrdinal * 7919))
    if ($Tenant.ContractVersions.Count -eq 0 -and $Count -gt 0)
    {
        throw "Tenant '$($Tenant.Key)' cannot send $Count documents without an own Contract."
    }
    $recipientPool = New-Object System.Collections.ArrayList
    $weights = $Dataset.TrafficWeights[$Tenant.Key]
    foreach ($otherKey in $weights.Keys)
    {
        if (-not $Tenants.Contains($otherKey)) { continue }
        $other = $Tenants[$otherKey]
        # Canonical aliases are immediately registry-backed by bootstrap. Newly promoted
        # verifiable aliases can still be waiting on claim-backfill; using them in the volume
        # loop makes a fixture send depend on an asynchronous worker and can strand the request.
        # Published aliases remain exercised by party groups and alias screens.
        $addresses = @($other.CanonicalAlias)
        for ($w = 0; $w -lt $weights[$otherKey]; $w++)
        {
            [void] $recipientPool.Add($addresses[$random.Next(0, $addresses.Count)])
        }
    }
    if ($recipientPool.Count -eq 0) { return [pscustomobject]@{ Key = $Tenant.Key; Sent = 0; Requests = 0; Retries = 0; RateLimited = 0; Failures = 0 } }
    $uniqueRecipientCount = @($recipientPool | Select-Object -Unique).Count

    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.UseProxy = $false
    $client = New-Object System.Net.Http.HttpClient -ArgumentList $handler
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $sent = 0
    try
    {
        for ($i = 0; $i -lt $Count; $i++)
        {
            $ordinal = $StartOrdinal + $i + 1
            # Cycle across the retained exact-version inventory so old immutable snapshots are
            # exercised deterministically instead of always sending with the current lineage head.
            $contractVersion = $Tenant.ContractVersions[($ordinal - 1) % $Tenant.ContractVersions.Count]

        $recipientCount = 1
        $roll = $random.Next(0, 100)
        if ($roll -gt 92) { $recipientCount = $random.Next(4, 9) }
        elseif ($roll -gt 70) { $recipientCount = $random.Next(2, 4) }
        $recipientCount = [Math]::Min($recipientCount, $uniqueRecipientCount)

        $recipients = New-Object System.Collections.ArrayList
        while ($recipients.Count -lt $recipientCount)
        {
            $candidate = $recipientPool[$random.Next(0, $recipientPool.Count)]
            if (-not $recipients.Contains($candidate)) { [void] $recipients.Add($candidate) }
            if ($recipients.Count -ge $uniqueRecipientCount) { break }
        }

        $cc = New-Object System.Collections.ArrayList
        if ($random.Next(0, 100) -gt 72)
        {
            $ccCount = [Math]::Min(
                $random.Next(1, 4),
                [Math]::Max(0, $uniqueRecipientCount - $recipients.Count))
            while ($cc.Count -lt $ccCount)
            {
                $candidate = $recipientPool[$random.Next(0, $recipientPool.Count)]
                if (-not $recipients.Contains($candidate) -and -not $cc.Contains($candidate))
                {
                    [void] $cc.Add($candidate)
                }
                if (($cc.Count + $recipients.Count) -ge $uniqueRecipientCount) { break }
            }
        }

        $data = New-SeedDocumentPayload -TemplateName $contractVersion.TemplateName `
            -Random $random -Ordinal $ordinal
        $body = [ordered]@{
            recipients         = $recipients.ToArray()
            cc                 = $cc.ToArray()
            contract_id        = $contractVersion.Id
            attributes         = (New-SeedDocumentAttributes -ContractVersion $contractVersion -Ordinal $ordinal)
            data               = $data
            # Volume fixtures must persist. Strict guarantees intentionally reject unresolved
            # party lines and create no UI-visible row; those failure contracts belong in API
            # tests, while BEST_EFFORT preserves the resolved/unresolved line detail on a document.
            delivery_guarantee = "BEST_EFFORT"
        }

            $md5 = [Security.Cryptography.MD5]::Create()
            try
            {
                $keyBytes = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes(
                    ("ui-seed|{0}|{1}|{2}" -f $Seed, $Tenant.Key, $ordinal)))
                $idempotencyKey = (New-Object Guid -ArgumentList (, $keyBytes)).ToString()
            }
            finally { $md5.Dispose() }
            $result = Invoke-SeedDocumentHttp -Client $client -Tenant $Tenant -Body $body `
                -IdempotencyKey $idempotencyKey
            if (-not $result.Ok -and $result.Status -eq 401 -and
                $result.ErrorCode -eq "AUTH_TOKEN_EXPIRED")
            {
                if ([string]::IsNullOrWhiteSpace($Password))
                {
                    throw "document send [$($Tenant.Key)] cannot refresh an expired access token without its in-memory login"
                }
                $Tenant.AccessToken = Get-SeedAccessToken -Email $Tenant.Email -Password $Password
                Write-SeedWarn "access token expired for $($Tenant.Key); reauthenticated and replaying the document once"
                $result = Invoke-SeedDocumentHttp -Client $client -Tenant $Tenant -Body $body `
                    -IdempotencyKey $idempotencyKey
            }
            if (-not $result.Ok)
            {
                $script:SeedStats.Failures++
                $code = $(if ([string]::IsNullOrWhiteSpace([string] $result.ErrorCode)) {
                    "unknown"
                } else { [string] $result.ErrorCode })
                $detail = $(if ([string]::IsNullOrWhiteSpace([string] $result.ErrorBody)) {
                    ""
                } else { ": $([string] $result.ErrorBody)" })
                throw "document send [$($Tenant.Key)] failed with status $($result.Status) and code '$code'$detail"
            }
            $sent++
            foreach ($receiver in $Tenants.Values)
            {
                if ($recipients.Contains($receiver.CanonicalAlias)) { $role = "RECIPIENT" }
                elseif ($cc.Contains($receiver.CanonicalAlias)) { $role = "CC" }
                else { continue }
                $receiver.ReceivedTypes[$role][$contractVersion.Id] = 1 + $receiver.ReceivedTypes[$role][$contractVersion.Id]
            }
        }
    }
    finally
    {
        $client.Dispose()
        $handler.Dispose()
    }

    return [pscustomobject]@{
        Key = $Tenant.Key; Sent = $sent
        Requests = $script:SeedStats.Requests; Retries = $script:SeedStats.Retries
        RateLimited = $script:SeedStats.RateLimited; Failures = $script:SeedStats.Failures
    }
}

function Invoke-SeedPhaseDocuments
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $Dataset,
        [Parameter(Mandatory = $true)] [int] $Seed,
        [Parameter(Mandatory = $true)] [string] $Password
    )

    Write-SeedPhase "Phase 6/9 - sending documents (persistent HTTP client)"
    $chunkSize = 15
    $specs = New-Object System.Collections.ArrayList
    $sentByTenant = [ordered]@{}
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        $target = $tenant.Definition.Sends
        $sentByTenant[$key] = 0
        if ($target -le 0) { continue }
        if ($tenant.Contracts.Count -eq 0)
        {
            Write-SeedWarn "$key has no contract of its own; skipping its sends"
            continue
        }
        for ($start = 0; $start -lt $target; $start += $chunkSize)
        {
            [void] $specs.Add([pscustomobject]@{
                Tenant = $tenant; Start = $start; Count = [Math]::Min($chunkSize, $target - $start)
            })
        }
    }

    $activeTenantKey = $null
    foreach ($spec in $specs)
    {
        if ($activeTenantKey -ne $spec.Tenant.Key)
        {
            $spec.Tenant.AccessToken = Get-SeedAccessToken -Email $spec.Tenant.Email -Password $Password
            $activeTenantKey = $spec.Tenant.Key
        }
        $result = Invoke-SeedDocumentChunk -Tenant $spec.Tenant -Tenants $Tenants -Dataset $Dataset `
            -Seed $Seed -StartOrdinal $spec.Start -Count $spec.Count -Password $Password
        $sentByTenant[$result.Key] += $result.Sent
    }

    $sentTotal = 0
    foreach ($key in $Tenants.Keys)
    {
        $target = $Tenants[$key].Definition.Sends
        if ($target -le 0) { continue }
        $sent = $sentByTenant[$key]
        $sentTotal += $sent
        Write-SeedStep ("{0,-10} sent {1}/{2}" -f $key, $sent, $target)
    }
    $expectedTotal = [int] (($Tenants.Keys | ForEach-Object {
        [int] $Tenants[$_].Definition.Sends
    } | Measure-Object -Sum).Sum)
    if ($sentTotal -ne $expectedTotal)
    {
        throw "Document phase persisted $sentTotal/$expectedTotal configured documents."
    }
    Write-SeedStep "total documents sent: $sentTotal"
    return $sentTotal
}

# ---------------------------------------------------------------------------------------------
# Phase 7 - typed POVs
# ---------------------------------------------------------------------------------------------

function New-SeedPovFilter
{
    param($Template)

    $leaf = [ordered]@{
        attribute = $Template.AttributeKey
        op = $Template.AttributeOp
    }
    if ($Template.AttributeOp -in @("eq", "in"))
    {
        $leaf["value"] = $Template.AttributeValue
    }
    return [ordered]@{ and = @($leaf) }
}

# The one document type of a POV. The busiest received types come first, so inboxes are not empty.
# A tenant that received nothing in that role falls back to an owned type and gets an empty inbox.
function Get-SeedPovTypes
{
    param($Tenant, [string] $TenantRole)

    if ($TenantRole -ne "SENDER")
    {
        $received = $Tenant.ReceivedTypes[$TenantRole]
        if ($received.Count -gt 0)
        {
            return @($received.GetEnumerator() |
                Sort-Object -Property @{ Expression = "Value"; Descending = $true }, Key |
                ForEach-Object { $_.Key })
        }
    }
    return @($Tenant.ContractVersions | ForEach-Object { $_.Id })
}

function Add-SeedPovs
{
    param($Tenant)

    $definition = $Tenant.Definition
    $catalog = $script:SeedPovCatalog
    $partitionResult = Invoke-SeedTenantApi -Tenant $Tenant -Context "queue partitions" -Method GET -Route "/queue-partitions/"
    $partitionByPath = @{}
    foreach ($partition in @($partitionResult.Json.items)) { $partitionByPath[[string] $partition.path] = $partition.id }
    foreach ($requiredPath in @("default", "system/errors", "sent", "received", "cc")) {
        if (-not $partitionByPath.ContainsKey($requiredPath)) { throw "Fresh tenant is missing bootstrap partition '$requiredPath'." }
    }
    $rolePaths = @{ SENDER = "sent"; RECIPIENT = "received"; CC = "cc" }
    # The converting POV counts, too: the largest tenant is exactly at the limit of the service.
    $target = $definition.Povs
    if ($Tenant.Mappings.Count -gt 0 -and $target -gt 0) { $target-- }
    $usedTypes = @{ SENDER = 0; RECIPIENT = 0; CC = 0 }
    for ($i = 0; $i -lt $target; $i++)
    {
        $template = $catalog[$i % $catalog.Count]
        $name = $template.Name
        if ($i -ge $catalog.Count) { $name = "{0} {1}" -f $template.Name, ([Math]::Floor($i / $catalog.Count) + 1) }

        $types = @(Get-SeedPovTypes -Tenant $Tenant -TenantRole $template.TenantRole)
        if ($types.Count -eq 0) { throw "Tenant '$($Tenant.Key)' has no document type for POV '$name'." }
        $type = $types[$usedTypes[$template.TenantRole] % $types.Count]
        $usedTypes[$template.TenantRole]++

        $body = @{
            display_name  = $name
            description   = $template.Description
            from_datetime = (Get-SeedIsoNow -AddMonths (-1 * $template.Months))
            to_datetime   = (Get-SeedIsoNow -AddMonths 12)
            partition_id  = $partitionByPath[$rolePaths[[string] $template.TenantRole]]
            contract_id   = $type
            include_mappable  = $false
            convert_to_target = $false
            filter        = (New-SeedPovFilter -Template $template)
        }
        $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "pov" -Method POST `
            -Route "/povs/" -Body $body -AllowStatus @(409, 422)
        if (-not $result.Ok) { [void] $Tenant.CapHits.Add("pov=$($result.Status)"); break }
        [void] $Tenant.Povs.Add([pscustomobject]@{
            Id = $result.Json.id; Name = $name; TenantRole = $template.TenantRole
            ContractId = $type
            Filter = $body.filter
        })
    }
    if ($target -lt $definition.Povs) { Add-SeedDerivedPov -Tenant $Tenant -PartitionId $partitionByPath["received"] }
}

# One POV that reads every Contract mapped to an own one and converts the documents, on the Contract that gets the most of them.
function Add-SeedDerivedPov
{
    param($Tenant, [string] $PartitionId)

    $received = $Tenant.ReceivedTypes.RECIPIENT
    $target = @($Tenant.Mappings) | Group-Object { $_.target_contract_id } |
        Sort-Object -Property @{ Descending = $true; Expression = {
            $documents = 0
            foreach ($mapping in $_.Group) { $documents += [int] $received[[string] $mapping.source_contract_id] }
            $documents
        } }, @{ Expression = "Count"; Descending = $true }, Name | Select-Object -First 1
    if ($null -eq $target) { return }

    $name = "Nel mio formato"
    $filter = [ordered]@{ and = @() }
    $body = @{
        display_name      = $name
        description       = "Tutti i tipi convertibili, nel formato proprio."
        from_datetime     = (Get-SeedIsoNow -AddMonths -36)
        to_datetime       = (Get-SeedIsoNow -AddMonths 12)
        partition_id      = $PartitionId
        contract_id       = $target.Name
        include_mappable  = $true
        convert_to_target = $true
        filter            = $filter
    }
    $result = Invoke-SeedTenantApi -Tenant $Tenant -Context "derived pov" -Method POST `
        -Route "/povs/" -Body $body -AllowStatus @(409, 422)
    if (-not $result.Ok) { [void] $Tenant.CapHits.Add("derived pov=$($result.Status)"); return }
    [void] $Tenant.Povs.Add([pscustomobject]@{
        Id = $result.Json.id; Name = $name; TenantRole = "RECIPIENT"; ContractId = $target.Name; Filter = $filter
    })
}

function Add-SeedPovGrants
{
    param($Tenant)

    $povs = @($Tenant.Povs)
    if ($povs.Count -eq 0) { return }

    # The read phase authenticates as the bootstrap admin. Assign every POV to that identity, and
    # make the first one its default because bootstrap sets none.
    foreach ($pov in $povs)
    {
        $grant = Invoke-SeedTenantApi -Tenant $Tenant -Context "admin pov" -Method PUT `
            -Route ("/identities/{0}/povs/{1}" -f $Tenant.AdminIdentityId, $pov.Id) `
            -Body @{} -Header @{ "If-None-Match" = "*" } -AllowStatus @(409, 412, 422, 428)
        if (-not $grant.Ok)
        {
            throw "Admin POV grant unexpectedly failed for tenant $($Tenant.Key), POV $($pov.Id)."
        }
        if ($null -eq $Tenant.DefaultPovId)
        {
            Invoke-SeedTenantApi -Tenant $Tenant -Context "admin default pov" -Method PATCH `
                -Route ("/identities/{0}/povs/{1}/default" -f $Tenant.AdminIdentityId, $pov.Id) `
                -Body @{ is_default = $true; default_advance_cursor = $true } `
                -Header @{ "If-Match" = $grant.ETag } | Out-Null
            $Tenant.DefaultPovId = $pov.Id
        }
    }

    $index = 0
    foreach ($identity in $Tenant.Identities)
    {
        $pov = $povs[$index % $povs.Count]
        Invoke-SeedTenantApi -Tenant $Tenant -Context "identity pov" -Method PUT `
            -Route ("/identities/{0}/povs/{1}" -f $identity.Id, $pov.Id) `
            -Body @{} `
            -Header @{ "If-None-Match" = "*" } -AllowStatus @(409, 412, 422, 428) | Out-Null
        $index++
    }
}

# The three Streams of a new tenant start at its creation. The documents are backdated later, so the
# windows are opened to the past, through the same PATCH that an admin uses.
function Add-SeedStreams
{
    param($Tenant)

    $listed = Invoke-SeedTenantApi -Tenant $Tenant -Context "streams" -Method GET -Route "/streams/"
    foreach ($item in @($listed.Json.items))
    {
        $current = Invoke-SeedTenantApi -Tenant $Tenant -Context "stream" -Method GET -Route ("/streams/{0}" -f $item.id)
        $stream = $current.Json
        Invoke-SeedTenantApi -Tenant $Tenant -Context "stream window" -Method PATCH -Route ("/streams/{0}" -f $stream.id) `
            -Body @{
                display_name  = $stream.display_name
                description   = $stream.description
                from_datetime = (Get-SeedIsoNow -AddMonths -12)
                to_datetime   = $stream.to_datetime
                partition_id  = $stream.partition_id
                starts        = @()
            } -Header @{ "If-Match" = $current.ETag } | Out-Null
        [void] $Tenant.Streams.Add([pscustomobject]@{ Id = $stream.id; Name = $stream.display_name })
        if ($stream.display_name -eq "Inbox") { $Tenant.DefaultStreamId = $stream.id }
    }
    if ($Tenant.Streams.Count -ne 3 -or $null -eq $Tenant.DefaultStreamId)
    {
        throw "Tenant '$($Tenant.Key)' does not have its three starting Streams."
    }

    # Up to five more own consumers of the Inbox.
    foreach ($identity in @($Tenant.Identities | Select-Object -First 5))
    {
        Invoke-SeedTenantApi -Tenant $Tenant -Context "identity stream" -Method PUT `
            -Route ("/identities/{0}/streams/{1}" -f $identity.Id, $Tenant.DefaultStreamId) `
            -Body @{} -Header @{ "If-None-Match" = "*" } -AllowStatus @(409, 412, 422, 428) | Out-Null
    }
}

<#
.SYNOPSIS
Creates the typed POVs, opens the Streams, and creates the grants of both.

.DESCRIPTION
A POV needs access to its document type. A tenant gains access to a received type with its first
delivery, so this runs after routing.
#>
function Invoke-SeedPhasePovs
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $ShareRecords
    )

    Write-SeedPhase "Phase 7/9 - typed POVs, Streams, defaults and grants"
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        Add-SeedPovs -Tenant $tenant
        Add-SeedPovGrants -Tenant $tenant
        Add-SeedStreams -Tenant $tenant
        Write-SeedStep ("{0,-10} povs {1,-4} received types {2}" -f $key, $tenant.Povs.Count, `
            $tenant.ReceivedTypes.RECIPIENT.Count)
    }

    # Foreign identities get the Inbox and a POV of the tenant that they were shared into.
    $index = 0
    foreach ($record in @($ShareRecords | Where-Object { $_.Kind -eq "IDENTITY" -and $_.Grant }))
    {
        $grantee = $Tenants[$record.GranteeKey]
        $result = Invoke-SeedTenantApi -Tenant $grantee -Context "foreign stream grant" -Method PUT `
            -Route ("/identities/{0}/streams/{1}" -f $record.IdentityId, $grantee.DefaultStreamId) -Body @{} `
            -Header @{ "If-None-Match" = "*" } -AllowStatus @(403, 409, 412, 422, 428)
        if ($result.Ok) { $record.Stream = "Inbox" }
        $povs = @($grantee.Povs)
        if ($povs.Count -eq 0) { continue }
        $pov = $povs[$index % $povs.Count]
        $index++
        $result = Invoke-SeedTenantApi -Tenant $grantee -Context "foreign pov grant" -Method PUT `
            -Route ("/identities/{0}/povs/{1}" -f $record.IdentityId, $pov.Id) -Body @{} `
            -Header @{ "If-None-Match" = "*" } -AllowStatus @(403, 409, 412, 422, 428)
        if ($result.Ok) { $record.Pov = $pov.Name }
    }
}

# ---------------------------------------------------------------------------------------------
# Phases 8 and 9 - backdating (SQL) and reads
# ---------------------------------------------------------------------------------------------

<#
.SYNOPSIS
Waits until the router has delivered every sent document.

.DESCRIPTION
A Send returns before its document is visible. Backdating and the read probes need all deliveries.
#>
function Wait-SeedRouting
{
    param([int] $TimeoutSeconds = 120)

    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true)
    {
        # FORCE RLS hides these rows from the migration user. The routing owner may read them.
        $waiting = [int] ((Invoke-SeedSql -Sql @"
SET ROLE routing_owner;
SELECT COUNT(*) FROM de_schema.outbox_document;
"@) -join "").Trim()
        if ($waiting -eq 0) { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline)
        {
            throw ("{0} documents are still not routed after {1} seconds. Check that app.runtime.role is " +
                "API_WORKER, or that a WORKER process is running." -f $waiting, $TimeoutSeconds)
        }
        Start-Sleep -Milliseconds 500
    }
    Write-SeedStep "all sent documents are routed"
}

<#
.SYNOPSIS
Spreads deliveries and their documents across the trailing 90 days.

.DESCRIPTION
Without this every row lands inside the same minute, every date-ranged POV returns an identical
set, and the whole filter UI looks broken while being perfectly correct.

Queue reads need delivered_at to rise with seq, so times are assigned in seq order. A document is
created one second before its first delivery. This runs after routing and before the read phase.
#>
function Invoke-SeedPhaseBackdate
{
    param([int] $Days = 90)

    Write-SeedPhase "Phase 8/9 - backdating documents across the last $Days days"

    # These are local fixture-maintenance updates, not product writes. FORCE RLS and the append-only
    # trigger are relaxed inside one transaction and restored before commit. An error rolls back all of it.
    $sql = @"
BEGIN;
ALTER TABLE de_schema.document NO FORCE ROW LEVEL SECURITY;
ALTER TABLE de_schema.trace NO FORCE ROW LEVEL SECURITY;
ALTER TABLE de_schema.trace DISABLE TRIGGER trace_immutable;
WITH ordered AS (
    SELECT partition_sid, seq, DENSE_RANK() OVER (ORDER BY seq) AS position
    FROM de_schema.trace
), bounds AS (
    SELECT MAX(position) AS total FROM ordered
)
UPDATE de_schema.trace t
SET delivered_at = NOW() - INTERVAL '$Days days'
    + ((o.position::FLOAT8 / b.total::FLOAT8) * INTERVAL '$Days days')
FROM ordered o, bounds b
WHERE o.partition_sid = t.partition_sid AND o.seq = t.seq;
UPDATE de_schema.document d
SET created_at = first.delivered_at - INTERVAL '1 second'
FROM (SELECT doc_id, MIN(delivered_at) AS delivered_at FROM de_schema.trace GROUP BY doc_id) first
WHERE first.doc_id = d.id;
DO `$seed`$
BEGIN
    IF EXISTS (
        SELECT FROM (
            SELECT delivered_at, LAG(delivered_at) OVER (PARTITION BY partition_sid ORDER BY seq) AS previous
            FROM de_schema.trace
        ) deliveries WHERE delivered_at < previous
    ) THEN
        RAISE EXCEPTION 'seed backdating broke the delivery order';
    END IF;
END
`$seed`$;
SELECT CONCAT_WS('|', 'BACKDATED', (SELECT COUNT(*) FROM de_schema.document),
    (SELECT COUNT(*) FROM de_schema.trace));
ALTER TABLE de_schema.trace ENABLE TRIGGER trace_immutable;
ALTER TABLE de_schema.trace FORCE ROW LEVEL SECURITY;
ALTER TABLE de_schema.document FORCE ROW LEVEL SECURITY;
COMMIT;
"@
    $proof = @(Invoke-SeedSql -Sql $sql | ForEach-Object { $_.ToString().Trim() } |
        Where-Object { $_ -like "BACKDATED|*" })
    if ($proof.Count -ne 1) { throw "Backdating returned no row counts." }
    $parts = $proof[0].Split('|')
    Write-SeedStep "backdated $($parts[1]) documents and $($parts[2]) deliveries"
}

<#
.SYNOPSIS
Reads inboxes so queue_cursor and stream_cursor rows end up genuinely mixed.

.DESCRIPTION
Some identities are left fully caught up, some with a backlog, some having never read at all —
otherwise every unread badge in the UI shows the same number.
#>
function Invoke-SeedPhaseReads
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] [string] $Password,
        [int] $MaxPagesPerPov = 6
    )

    Write-SeedPhase "Phase 9/9 - advancing read cursors"
    $index = 0
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        $index++
        # Leave every third admin entirely untouched for the "never read" state. A tenant
        # without POVs has nothing to read.
        if ($index % 3 -eq 0 -or $tenant.Povs.Count -eq 0)
        {
            Write-SeedStep ("{0,-10} left unread" -f $key)
            continue
        }

        $tenant.AccessToken = Get-SeedAccessToken -Email $tenant.Email -Password $Password
        foreach ($pov in @($tenant.Povs))
        {
            $povId = [Uri]::EscapeDataString([string] $pov.Id)
            $probe = Invoke-SeedTenantApi -Tenant $tenant -Context "seeded pov queue probe" `
                -Method GET -Route ("/documents/pov?id={0}&advance_cursor=false" -f $povId)
            if ($null -eq $probe.Json -or -not $probe.Json.PSObject.Properties["pov_id"] -or
                [string] $probe.Json.pov_id -ne [string] $pov.Id)
            {
                throw "Queue probe for tenant '$key' did not preserve POV id '$($pov.Id)'."
            }
        }
        foreach ($stream in @($tenant.Streams))
        {
            $probe = Invoke-SeedTenantApi -Tenant $tenant -Context "seeded stream probe" -Method GET `
                -Route ("/documents/stream?id={0}&advance_cursor=false" -f [Uri]::EscapeDataString([string] $stream.Id))
            if ($null -eq $probe.Json -or [string] $probe.Json.stream_id -ne [string] $stream.Id)
            {
                throw "Stream probe for tenant '$key' did not preserve Stream id '$($stream.Id)'."
            }
        }
        # The high-volume tenants exercise different amounts of genuine cursor movement. Other
        # readable tenants only peek, while the every-third set above remains completely untouched.
        # There is no client cursor query parameter on this endpoint.
        $advanceCursor = $key -in @("aurora", "lumen", "nordwind")
        $advance = $advanceCursor.ToString().ToLowerInvariant()
        $pageLimit = if ($advanceCursor)
        {
            [Math]::Min($MaxPagesPerPov, (@{ aurora = 1; lumen = 2; nordwind = 5 }[$key]))
        }
        else { 1 }
        $pages = 0
        for ($page = 0; $page -lt $pageLimit; $page++)
        {
            $result = Invoke-SeedTenantApi -Tenant $tenant -Context "document read" -Method GET `
                -Route ("/documents/pov?advance_cursor={0}" -f $advance)
            $pages++

            $payload = $result.Json
            if ($null -eq $payload) { break }
            $hasMore = $false
            if ($payload.PSObject.Properties["has_more"]) { $hasMore = [bool] $payload.has_more }
            if (-not $hasMore) { break }
        }
        # The default Stream moves by the same number of pages and keeps its own position.
        for ($page = 0; $page -lt $pageLimit; $page++)
        {
            $result = Invoke-SeedTenantApi -Tenant $tenant -Context "stream read" -Method GET `
                -Route ("/documents/stream?advance_cursor={0}" -f $advance)
            $pages++
            if ($null -eq $result.Json -or -not [bool] $result.Json.has_more) { break }
        }
        Write-SeedStep ("{0,-10} read {1} pages (advance={2})" -f $key, $pages, $advance)
    }
}

# ---------------------------------------------------------------------------------------------
# Manifest
# ---------------------------------------------------------------------------------------------

function Export-SeedManifest
{
    param(
        [Parameter(Mandatory = $true)] $Tenants,
        [Parameter(Mandatory = $true)] $ShareRecords,
        [Parameter(Mandatory = $true)] [string] $Password,
        [Parameter(Mandatory = $true)] [string] $Path,
        [Parameter(Mandatory = $true)] [string] $BaseUrl,
        [int] $DocumentsSent = 0
    )

    $entries = New-Object System.Collections.ArrayList
    foreach ($key in $Tenants.Keys)
    {
        $tenant = $Tenants[$key]
        [void] $entries.Add([ordered]@{
            key             = $tenant.Key
            display_name    = $tenant.DisplayName
            type            = $tenant.Type
            note            = $tenant.Definition.Note
            tenant_id       = $tenant.TenantId
            canonical_alias = $tenant.CanonicalAlias
            admin_login     = @{ email = $tenant.Email; password = $Password }
            default_pov_id  = $tenant.DefaultPovId
            default_stream_id = $tenant.DefaultStreamId
            admin_role_id   = $tenant.AdminRoleId
            counts          = [ordered]@{
                aliases = $tenant.Aliases.Count + 1
                roles = $tenant.Roles.Count + 2
                povs = $tenant.Povs.Count
                streams = $tenant.Streams.Count
                contracts = $tenant.ContractVersions.Count
                contract_lineages = $tenant.Contracts.Count
                tenant_attribute_definitions = $tenant.AttributeDefinitions.Count
                contract_shares = $tenant.ContractShares.Count
                mappings = $tenant.Mappings.Count
                identities = $tenant.Identities.Count + 1
                groups = $tenant.Groups.Count
            }
            cap_refusals    = @($tenant.CapHits)
            published_addresses = @($tenant.PublishedAddresses)
            domain_aliases = @($tenant.Aliases | Where-Object {
                $_.Type -eq "DOMAIN"
            } | ForEach-Object {
                [ordered]@{
                    id = $_.Id
                    value = $_.Value
                    state = $_.State
                    record_name = $_.RecordName
                    challenge_expires_at = $_.ChallengeExpiresAt
                }
            })
            attribute_definitions = @($tenant.AttributeDefinitions | ForEach-Object {
                [ordered]@{
                    stable_id = $_.StableId
                    version_id = $_.VersionId
                    key = $_.Key
                    description = $_.Description
                    kind = $_.Kind
                    enum_values = $_.EnumValues
                    required = $_.Required
                    nullable = $_.Nullable
                }
            })
            mappings = @($tenant.Mappings)
            contract_versions = @($tenant.ContractVersions | ForEach-Object {
                [ordered]@{
                    id = $_.Id
                    version_id = $_.VersionId
                    public_version = $_.PublicVersion
                    name = $_.Name
                    template = $_.TemplateName
                }
            })
            credentialed_identities = @($tenant.Credentialed | ForEach-Object {
                [ordered]@{
                    display_name = $_.DisplayName
                    email = $_.Email
                    password = $_.Password
                    identity_id = $_.IdentityId
                }
            })
            service_accounts = @($tenant.Identities | Where-Object {
                $_.Type -eq "SERVICE_ACCOUNT"
            } | ForEach-Object {
                [ordered]@{
                    method = $_.AuthMethod
                    identity_id = $_.Id
                    credential_expires_at = $_.CredentialExpiresAt
                }
            })
        })
    }

    $manifest = [ordered]@{
        generated_at   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        base_url       = $BaseUrl
        shared_password = $Password
        documents_sent = $DocumentsSent
        tenants        = $entries.ToArray()
        shares         = @($ShareRecords)
        stats          = (Get-SeedStats)
    }

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
    [IO.File]::WriteAllText($Path, (ConvertTo-Json $manifest -Depth 20), [Text.UTF8Encoding]::new($false))
    return $Path
}
