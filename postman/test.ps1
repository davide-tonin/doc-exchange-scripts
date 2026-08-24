param(
    [string] $ServiceRepository = "C:\Users\DavideTonin\IdeaProjects\doc-exchange-service"
)

$ErrorActionPreference = "Stop"
$repoRoot = (Resolve-Path -LiteralPath $ServiceRepository).Path
$collectionPath = Join-Path $repoRoot "postman\generated\doc-exchange-e2e.postman_collection.json"
$collection = Get-Content -LiteralPath $collectionPath -Raw -Encoding UTF8 | ConvertFrom-Json
$exampleEnvironment = Get-Content -LiteralPath (
    Join-Path $repoRoot "postman\environments\local-qa.example.postman_environment.json"
) -Raw -Encoding UTF8 | ConvertFrom-Json

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) {
        throw $Message
    }
}

$parseErrors = @()
foreach ($script in @("run.ps1", "claim-smoke.ps1", "e2e-local.ps1", "test.ps1")) {
    $scriptErrors = $null
    [void] [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $PSScriptRoot $script),
        [ref] $null,
        [ref] $scriptErrors)
    $parseErrors += @($scriptErrors)
}
Assert-True ($parseErrors.Count -eq 0) "Postman PowerShell scripts must parse without errors."

$runSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot "run.ps1") -Raw
$claimSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot "claim-smoke.ps1") -Raw
$e2eSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot "e2e-local.ps1") -Raw
Assert-True ($runSource -match '"Full"[\s\S]*?Invoke-SmokeWithClaim') `
    "Full mode must run claim smoke."
Assert-True ($runSource -match '"Smoke"[\s\S]*?Invoke-SmokeWithClaim') `
    "Smoke mode must run claim smoke."
Assert-True ($runSource -match 'Invoke-SmokeFolders -ExcludeCleanup[\s\S]*?' +
    'claim-smoke\.ps1[\s\S]*?900 Cleanup') `
    "Claim verification must run before cleanup."
Assert-True ($runSource -match 'Get-EnvironmentValue "primary_init_token"[\s\S]*?' +
    'Read-Host "Paste the primary tenant init token') `
    "Provision must prefer the local QA init-token echo and retain email fallback."
Assert-True ($runSource -match 'Get-EnvironmentValue "peer_init_token"[\s\S]*?' +
    'Read-Host "Paste the peer tenant init token') `
    "Peer provisioning must prefer the local QA init-token echo and retain email fallback."
Assert-True ($runSource -match 'provision-bootstrap"[\s\S]*?-JunitOnly') `
    "Token-bearing bootstrap requests must suppress the Newman CLI reporter."
Assert-True ($runSource -match 'Invoke-Newman \$e2eCollection \$folders "smoke" -JunitOnly') `
    "Full smoke must use bounded JUnit-only output."
Assert-True ($runSource -match 'claim-smoke\.ps1[\s\S]*?-DatabaseRepository') `
    "Claim smoke must receive the selected database repository."
Assert-True ($e2eSource -match 'run\.ps1[\s\S]*?-DatabaseRepository') `
    "The clean-room wrapper must pass its selected database repository."
Assert-True ($claimSource -match 'Get-FlywayValue "url"') `
    "Claim smoke must use the exact guarded Flyway target."
Assert-True ($claimSource -match 'PGPASSWORD') `
    "Claim smoke must pass the Flyway password only through the child-process environment."
Assert-True ($claimSource -notmatch 'docker compose exec') `
    "Claim smoke must not query a potentially different compose database."
Assert-True ($claimSource -match 'fn_alias_domain_verify_publish') `
    "Claim smoke must invoke the exact publish/claim/enqueue function."
Assert-True ($claimSource -match 'SET LOCAL ROLE aliasdomainverifier_role') `
    "Claim publish must assume only the RLS-bypass domain-verifier role in its transaction."
Assert-True ($claimSource -match 'SET LOCAL ROLE backfill_worker_role') `
    "Claim state evidence must assume only the RLS-bypass worker role in its transaction."
Assert-True ($claimSource -match 'DO\|1\|1') `
    "Claim smoke must require DONE plus one promoted trace and one exact access row."
Assert-True ($claimSource -match 'access_sources[\s\S]*?DELIVERY[\s\S]*?EXPLICIT') `
    "Claim smoke must prove delivery-only Shape access."
Assert-True ($claimSource -match 'claimDocumentId[\s\S]*?peerPovId') `
    "Claim smoke must prove the claimed document through the peer POV."

$exampleBrowserOrigin = ($exampleEnvironment.values | Where-Object {
    $_.key -eq "browser_origin"
} | Select-Object -First 1).value
Assert-True ($exampleBrowserOrigin -eq "http://localhost:4200") `
    "The local QA Postman origin must match the exact deployed QA browser origin."

$items = @($collection.item | ForEach-Object { $_.item })
$claimAlias = $items | Where-Object {
    $_.name -eq "public - peer creates claim-smoke DOMAIN alias"
} | Select-Object -First 1
$claimDocument = $items | Where-Object {
    $_.name -eq "public - send claim-only BEST_EFFORT document"
} | Select-Object -First 1
$publicDocumentRead = $items | Where-Object {
    $_.request.description -match [regex]::Escape('OpenAPI: `GET /v1/tenants/*/documents/`')
} | Select-Object -First 1
$primaryInit = $items | Where-Object {
    $_.name -eq "Primary — POST /internal/tenants/init"
} | Select-Object -First 1
$peerInit = $items | Where-Object {
    $_.name -eq "Peer — POST /internal/tenants/init"
} | Select-Object -First 1

Assert-True ($null -ne $claimAlias) "Generated E2E must create the peer claim DOMAIN alias."
Assert-True ($null -ne $claimDocument) "Generated E2E must send the claim-only document."
Assert-True ($null -ne $publicDocumentRead) "Generated E2E must retain the public queue read."
Assert-True ($null -ne $primaryInit) "Generated E2E must retain primary tenant init."
Assert-True ($null -ne $peerInit) "Generated E2E must retain peer tenant init."

$primaryInitScript = (($primaryInit.event | Where-Object { $_.listen -eq "test" }).script.exec -join "`n")
$peerInitScript = (($peerInit.event | Where-Object { $_.listen -eq "test" }).script.exec -join "`n")
Assert-True ($primaryInitScript -match 'environment\.set\("primary_init_token"') `
    "Primary tenant init must capture the guarded local QA echo."
Assert-True ($peerInitScript -match 'environment\.set\("peer_init_token"') `
    "Peer tenant init must capture the guarded local QA echo."

$aliasBody = $claimAlias.request.body.raw | ConvertFrom-Json
$documentBody = $claimDocument.request.body.raw | ConvertFrom-Json
Assert-True ($aliasBody.value -eq "claim-{{attribute_suffix}}.example.test") `
    "Claim alias must use the bounded generated suffix."
Assert-True ($claimAlias.request.auth.bearer[0].value -eq "{{peer_access_token}}") `
    "The peer must own the future claim alias."
Assert-True ($documentBody.recipients[0] -eq
    "domain:claim-{{attribute_suffix}}.example.test") `
    "Claim document must address the still-unclaimed domain alias."
Assert-True ($documentBody.shape_version_id -eq "{{claim_shape_id}}") `
    "Claim document must use the delivery-isolated Shape version."
Assert-True ($documentBody.delivery_guarantee -eq "BEST_EFFORT") `
    "Claim document must persist before alias ownership exists."

$documentFolder = $collection.item | Where-Object { $_.name -eq "110 Document" } |
    Select-Object -First 1
$claimIndex = [Array]::IndexOf(@($documentFolder.item.name), $claimDocument.name)
$readIndex = [Array]::IndexOf(@($documentFolder.item.name), $publicDocumentRead.name)
Assert-True ($claimIndex -ge 0 -and $claimIndex -lt $readIndex) `
    "Claim-only send must occur before the public queue read."

$prelude = ($collection.event | Where-Object { $_.listen -eq "prerequest" } |
    Select-Object -First 1).script.exec -join "`n"
Assert-True ($prelude -match 'slice\(-12\)') "Attribute suffix must be bounded to 12 characters."
Assert-True ($prelude -match 'attribute_suffix') "Attribute suffix must be exported for every request."

Write-Host "Postman claim-smoke offline contract passed." -ForegroundColor Green
