param(
    [string] $ServiceRepository = "C:\Users\DavideTonin\IdeaProjects\doc-exchange-service",
    [string] $DatabaseRepository = "C:\Users\DavideTonin\DataGripProjects\doc-exchange-db",
    [string] $FlywayConfig = "flyway.conf",
    [string] $Environment = "postman\environments\local-qa.postman_environment.json",
    [int] $TimeoutSeconds = 130,
    [int] $PollIntervalSeconds = 2
)

$ErrorActionPreference = "Stop"
$repoRoot = (Resolve-Path -LiteralPath $ServiceRepository).Path
$databaseRepoRoot = (Resolve-Path -LiteralPath $DatabaseRepository).Path
$flywayConfigPath = (Resolve-Path -LiteralPath (
    Join-Path $databaseRepoRoot $FlywayConfig
)).Path
$environmentPath = (Resolve-Path -LiteralPath (Join-Path $repoRoot $Environment)).Path
$environmentDocument = Get-Content -LiteralPath $environmentPath -Raw -Encoding UTF8 |
    ConvertFrom-Json

function Get-EnvironmentValue([string] $Key) {
    return ($environmentDocument.values |
        Where-Object { $_.key -eq $Key } |
        Select-Object -First 1).value
}

function Require-EnvironmentValue([string] $Key) {
    $value = Get-EnvironmentValue $Key
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Claim smoke requires Postman environment value '$Key'."
    }
    return $value
}

function Get-FlywayValue([string] $Key) {
    $line = Get-Content -LiteralPath $flywayConfigPath |
        Where-Object { $_ -match "^\s*flyway\.$([regex]::Escape($Key))\s*=" } |
        Select-Object -First 1
    if ($null -eq $line) {
        throw "Claim smoke requires flyway.$Key in $flywayConfigPath."
    }
    return ($line -split "=", 2)[1].Trim()
}

function Resolve-Psql {
    $command = Get-Command psql -ErrorAction SilentlyContinue
    if ($null -ne $command) {
        return $command.Source
    }
    $postgresRoot = Join-Path $env:ProgramFiles "PostgreSQL"
    $candidate = Get-ChildItem -LiteralPath $postgresRoot -Filter "psql.exe" `
        -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match "\\bin\\psql\.exe$" } |
        Sort-Object FullName -Descending |
        Select-Object -First 1
    if ($null -eq $candidate) {
        throw "Claim smoke requires psql on PATH or under Program Files\PostgreSQL."
    }
    return $candidate.FullName
}

$flywayUrl = Get-FlywayValue "url"
if (-not $flywayUrl.StartsWith("jdbc:postgresql://", [StringComparison]::Ordinal)) {
    throw "Claim smoke requires a PostgreSQL Flyway URL."
}
$databaseUri = [Uri] $flywayUrl.Substring(5)
if ($databaseUri.Host -notin @("localhost", "127.0.0.1", "::1")) {
    throw "Refusing claim smoke against non-loopback Flyway target: $flywayUrl"
}
$databaseName = $databaseUri.AbsolutePath.TrimStart("/")
if ([string]::IsNullOrWhiteSpace($databaseName)) {
    throw "Claim smoke Flyway URL must name a database."
}
$flywayUser = Get-FlywayValue "user"
$flywayPassword = Get-FlywayValue "password"
$psql = Resolve-Psql

function Invoke-LocalPostgres([string] $Sql) {
    $previousPassword = $env:PGPASSWORD
    $env:PGPASSWORD = $flywayPassword
    try {
        $output = $Sql | & $psql `
            --host $databaseUri.Host `
            --port $databaseUri.Port `
            --username $flywayUser `
            --dbname $databaseName `
            --no-psqlrc `
            --set ON_ERROR_STOP=1 `
            --quiet `
            --tuples-only `
            --no-align
        if ($LASTEXITCODE -ne 0) {
            throw "Local claim-smoke SQL failed with exit code $LASTEXITCODE."
        }
        return (@($output) -join "`n").Trim()
    }
    finally {
        if ($null -eq $previousPassword) {
            Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
        } else {
            $env:PGPASSWORD = $previousPassword
        }
    }
}

$baseUrl = (Require-EnvironmentValue "base_url").TrimEnd("/")
$baseUri = [Uri] $baseUrl
if ($baseUri.Host -notin @("localhost", "127.0.0.1", "::1")) {
    throw "Refusing claim smoke against non-loopback base_url: $baseUrl"
}

$attributeSuffix = Require-EnvironmentValue "attribute_suffix"
if ($attributeSuffix -notmatch "^[a-z0-9]{1,12}$") {
    throw "Claim-smoke attribute_suffix must be 1..12 lowercase ASCII alphanumerics."
}
$claimDomain = "claim-$attributeSuffix.example.test"
$peerAlias = Require-EnvironmentValue "peer_alias"
$peerAccessToken = Require-EnvironmentValue "peer_access_token"
$serviceApiKey = Require-EnvironmentValue "service_api_key"
$peerPovId = Require-EnvironmentValue "peer_pov_id"
$claimShapeId = Require-EnvironmentValue "claim_shape_id"
$claimDocumentId = Require-EnvironmentValue "claim_document_id"
$runId = Require-EnvironmentValue "run_id"

$publishSql = @"
BEGIN;
SET LOCAL ROLE aliasdomainverifier_role;
SELECT alias_version.tenant_id,
       alias_version.stable_id AS alias_stable_id,
       alias_version.created_by AS actor_id,
       encode(challenge.challenge_hash, 'hex') AS candidate_hash
FROM de_schema.alias AS alias_version
JOIN de_schema.alias_domain_challenge AS challenge
  ON challenge.alias_version_id = alias_version.version_id
WHERE alias_version.type = 'DM'
  AND alias_version.status = 'RQ'
  AND alias_version.is_latest
  AND alias_version.normalized = '$claimDomain'
  AND challenge.verified_at IS NULL
\gset claim_
SELECT set_config('app.tenant_context', :'claim_tenant_id', TRUE);
SELECT COUNT(*)
FROM de_schema.fn_alias_domain_verify_publish(
    :'claim_tenant_id'::INT,
    :'claim_alias_stable_id'::BIGINT,
    ARRAY[decode(:'claim_candidate_hash', 'hex')],
    :'claim_actor_id'::BIGINT
);
COMMIT;
"@
[void] (Invoke-LocalPostgres $publishSql)

$stateSql = @"
BEGIN;
SET LOCAL ROLE backfill_worker_role;
WITH claimed_alias AS (
    SELECT alias_id, tenant_id
    FROM de_schema.alias_registry
    WHERE type = 'DM'
      AND normalized = '$claimDomain'
      AND status = 'EN'
      AND tenant_id IS NOT NULL
), claimed_traces AS (
    SELECT trace.doc_id, trace.sender_id, trace.tenant_id, document.shape_version_id
    FROM claimed_alias
    JOIN de_schema.trace AS trace ON trace.alias_id = claimed_alias.alias_id
    JOIN de_schema.document AS document ON document.id = trace.doc_id
    WHERE trace.tenant_id = claimed_alias.tenant_id
), exact_access AS (
    SELECT access.first_document_id
    FROM claimed_traces
    JOIN de_schema.shape_delivery_access AS access
      ON access.grantor_id = claimed_traces.sender_id
     AND access.grantee_id = claimed_traces.tenant_id
     AND access.shape_version_id = claimed_traces.shape_version_id
     AND access.first_document_id = claimed_traces.doc_id
)
SELECT CONCAT(backfill.status, '|',
              (SELECT COUNT(*) FROM claimed_traces), '|',
              (SELECT COUNT(*) FROM exact_access))
FROM claimed_alias
JOIN de_schema.claim_backfill AS backfill
  ON backfill.alias_id = claimed_alias.alias_id
ORDER BY backfill.id DESC
LIMIT 1;
COMMIT;
"@

$deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
$state = ""
do {
    $state = Invoke-LocalPostgres $stateSql
    if ($state -eq "DO|1|1") {
        break
    }
    if ($state -like "ER|*") {
        throw "Claim backfill entered ERRORED state: $state"
    }
    Start-Sleep -Seconds $PollIntervalSeconds
} while ([DateTimeOffset]::UtcNow -lt $deadline)

if ($state -ne "DO|1|1") {
    throw "Claim backfill did not reach DO|1|1 within $TimeoutSeconds seconds; last state '$state'."
}
Write-Host "Claim backfill DB state: DO, promoted trace 1, exact delivery access 1." -ForegroundColor Green

$requestHeaders = @{
    "Authorization" = "Bearer $peerAccessToken"
    "X-Correlation-Id" = [Guid]::NewGuid().ToString()
    "X-Idempotency-Key" = [Guid]::NewGuid().ToString()
}
$escapedPeerAlias = [Uri]::EscapeDataString($peerAlias)
$shape = Invoke-RestMethod `
    -Uri "$baseUrl/v1/tenants/$escapedPeerAlias/shapes/$claimShapeId" `
    -Headers $requestHeaders `
    -TimeoutSec 10
if ($shape.version_id -ne $claimShapeId -or
    $shape.access_sources -notcontains "DELIVERY" -or
    $shape.access_sources -contains "EXPLICIT") {
    throw "Claimed tenant did not receive delivery-only access to the claim Shape."
}

$queueHeaders = @{
    "X-Api-Key" = $serviceApiKey
    "X-Correlation-Id" = [Guid]::NewGuid().ToString()
    "X-Idempotency-Key" = [Guid]::NewGuid().ToString()
}
$encodedPov = [Uri]::EscapeDataString($peerPovId)
$queueUrl = "$baseUrl/v1/tenants/$escapedPeerAlias/documents/?pov=$encodedPov&advance_cursor=false"
$expectedInvoice = "CLAIM-INV-$runId"
$document = $null
$queueDeadline = [DateTimeOffset]::UtcNow.AddSeconds(30)
do {
    $page = Invoke-RestMethod -Uri $queueUrl -Headers $queueHeaders -TimeoutSec 10
    $document = @($page.documents) | Where-Object {
        $_.id -eq $claimDocumentId -and $_.data.invoice_number -eq $expectedInvoice
    } | Select-Object -First 1
    if ($null -eq $document) {
        Start-Sleep -Seconds $PollIntervalSeconds
    }
} while ($null -eq $document -and [DateTimeOffset]::UtcNow -lt $queueDeadline)

if ($null -eq $document) {
    throw "Claimed document did not become visible through the peer POV."
}
$manualKey = "int_$attributeSuffix"
$attributeNames = @($document.attributes.PSObject.Properties.Name | Sort-Object)
$expectedNames = @($manualKey, "pub_$attributeSuffix", "currency", "po_ref") | Sort-Object
if ($document.shape_version_id -ne $claimShapeId -or
    (Compare-Object $attributeNames $expectedNames) -or
    $document.attributes.PSObject.Properties[$manualKey].Value -ne "domestic" -or
    $document.attributes.currency -ne "EUR" -or
    $null -ne $document.attributes.po_ref) {
    throw "Claimed document lost its exact Shape or resolved attribute snapshot."
}
Write-Host "Claimed document is visible through the peer POV with exact Shape/attributes." -ForegroundColor Green
