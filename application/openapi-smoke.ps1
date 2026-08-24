# OpenAPI internal-spec smoke generation (ledger task OAS-004).
#
# Uses an explicitly supplied INTERNAL OpenAPI document or fetches one from a running instance,
# then runs an OpenAPI Generator `typescript-angular` smoke generation into build/openapi-smoke to
# prove the internal spec produces Angular client models (every *ExpandedResponse / *Refs / RefInfo /
# TenantRefInfo / TenantRefAddress and the typed Industry enum + tenant profiles). Nothing generated
# is committed: build/ is gitignored.
#
# Prerequisites:
#   1. Supply -InternalSpec, or run the app at -BaseUrl (start it with .\run-app.ps1).
#   2. Node/npx on PATH (the OpenAPI Generator CLI is fetched via npx; no global install needed).
#
# The generator + CLI-wrapper versions are PINNED below so the smoke is reproducible. Record the
# printed versions in the ledger evidence for OAS-004.
#
# Usage:
#   .\openapi-smoke.ps1
#   .\openapi-smoke.ps1 -InternalSpec C:\path\to\internal.json
#   .\openapi-smoke.ps1 -BasicUser user -BasicPassword $env:OPENAPI_SMOKE_PASSWORD
#   .\openapi-smoke.ps1 -BaseUrl http://localhost:8080/api -GeneratorVersion 7.13.0

param(
    [string] $ServiceRepository = "C:\\Users\\DavideTonin\\IdeaProjects\\doc-exchange-service",
    [string] $InternalSpec,
    [string] $BaseUrl = "http://localhost:8080/api",
    [string] $BasicUser,
    [string] $BasicPassword,
    # Pinned OpenAPI Generator (the JAR that actually generates). Bump deliberately, not silently.
    [string] $GeneratorVersion = "7.13.0",
    # Pinned @openapitools/openapi-generator-cli npm wrapper version.
    [string] $CliVersion = "2.20.0"
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path -LiteralPath $ServiceRepository).Path
$buildDir = Join-Path $repoRoot "build"
$outDir   = Join-Path $buildDir "openapi-smoke"

New-Item -ItemType Directory -Force -Path $buildDir | Out-Null

if (-not [string]::IsNullOrWhiteSpace($InternalSpec)) {
    if (-not [string]::IsNullOrWhiteSpace($BasicUser) -or
        -not [string]::IsNullOrWhiteSpace($BasicPassword)) {
        throw "BasicUser and BasicPassword apply only to live fetches; omit them with InternalSpec"
    }
    $sourceSpecFile = (Resolve-Path -LiteralPath $InternalSpec).Path
    $specFile = Join-Path $buildDir "internal-openapi.json"
    if (-not $sourceSpecFile.Equals($specFile, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $sourceSpecFile -Destination $specFile -Force
    }
    Write-Host "Using internal OpenAPI spec from $sourceSpecFile"
    Write-Host "Saved internal spec to $specFile"
}
else {
    $specFile = Join-Path $buildDir "internal-openapi.json"
    $requestHeaders = @{
        # QA/test runs may deliberately disable the TID secret snapshot. Supplying
        # caller-owned request metadata keeps the normal request-context filter deterministic.
        "X-Correlation-Id" = [Guid]::NewGuid().ToString()
        "X-Idempotency-Key" = [Guid]::NewGuid().ToString()
    }
    if ([string]::IsNullOrWhiteSpace($BasicUser) -ne [string]::IsNullOrWhiteSpace($BasicPassword)) {
        throw "BasicUser and BasicPassword must be supplied together"
    }
    if (-not [string]::IsNullOrWhiteSpace($BasicUser)) {
        $basicBytes = [Text.Encoding]::UTF8.GetBytes("${BasicUser}:${BasicPassword}")
        $requestHeaders["Authorization"] = "Basic $([Convert]::ToBase64String($basicBytes))"
    }

    $specUrl = "$BaseUrl/v3/api-docs/internal"
    Write-Host "Fetching internal OpenAPI spec from $specUrl"
    Invoke-WebRequest -Uri $specUrl -Headers $requestHeaders -OutFile $specFile -UseBasicParsing
    Write-Host "Saved internal spec to $specFile"
}

$specInput = "build/internal-openapi.json"
$cliConfig = "build/openapitools.json"

$cli = "@openapitools/openapi-generator-cli@$CliVersion"

Push-Location $repoRoot
try {
    Write-Host "Pinning OpenAPI Generator to $GeneratorVersion (CLI wrapper $CliVersion)"
    & npx --yes $cli --openapitools $cliConfig version-manager set $GeneratorVersion
    if ($LASTEXITCODE -ne 0) { throw "openapi-generator-cli version-manager set failed" }

    Write-Host "Validating $specFile"
    & npx --yes $cli --openapitools $cliConfig validate -i $specInput
    if ($LASTEXITCODE -ne 0) { throw "internal spec failed OpenAPI validation" }

    if (Test-Path $outDir) { Remove-Item -Recurse -Force $outDir }
    Write-Host "Generating typescript-angular models into $outDir"
    & npx --yes $cli --openapitools $cliConfig generate -g typescript-angular -i $specInput -o $outDir
    if ($LASTEXITCODE -ne 0) { throw "typescript-angular smoke generation failed" }
}
finally {
    Pop-Location
}

$expectedModels = @(
    "documentReadExpandedResponse.ts",
    "documentReadItemResponse.ts",
    "documentReadRefs.ts",
    "documentSentExpandedResponse.ts",
    "documentSentRefs.ts",
    "documentSentResponse.ts",
    "povCreateRequest.ts",
    "povExpandedResponse.ts",
    "povPatchRequest.ts",
    "povRefs.ts",
    "sendDocumentRequest.ts",
    "shapeAttributeDefinitionRequest.ts",
    "shapeAttributeResponse.ts",
    "shapeExpandedResponse.ts",
    "shapeRefs.ts",
    "shapeRequest.ts",
    "shapeResponse.ts",
    "shapeShareExpandedResponse.ts",
    "shapeShareRefs.ts",
    "shapeShareResponse.ts",
    "shapeShareStatusPatchRequest.ts",
    "shapeVersionRefInfo.ts",
    "tenantAttributeBindingRequest.ts",
    "tenantAttributeDefinitionCreateRequest.ts",
    "tenantAttributeDefinitionExpandedResponse.ts",
    "tenantAttributeDefinitionRefs.ts",
    "tenantAttributeDefinitionReplaceRequest.ts",
    "tenantAttributeDefinitionResponse.ts"
)
$expectedServices = @(
    "internalDocument.service.ts",
    "internalPOV.service.ts",
    "internalShape.service.ts",
    "internalShapeShares.service.ts",
    "internalTenantAttributeDefinitions.service.ts"
)

$modelDir = Join-Path $outDir "model"
$apiDir = Join-Path $outDir "api"
foreach ($name in $expectedModels) {
    if (-not (Test-Path -LiteralPath (Join-Path $modelDir $name) -PathType Leaf)) {
        throw "generated client is missing required model $name"
    }
}
foreach ($name in $expectedServices) {
    if (-not (Test-Path -LiteralPath (Join-Path $apiDir $name) -PathType Leaf)) {
        throw "generated client is missing required API service $name"
    }
}

function Assert-GeneratedContains {
    param([string] $File, [string[]] $Values)

    $source = Get-Content -Raw -LiteralPath $File
    foreach ($value in $Values) {
        if (-not $source.Contains($value)) {
            throw "generated client file $File is missing required text: $value"
        }
    }
}

function Assert-GeneratedOmits {
    param([string] $File, [string[]] $Values)

    $source = Get-Content -Raw -LiteralPath $File
    foreach ($value in $Values) {
        if ($source.Contains($value)) {
            throw "generated client file $File contains retired text: $value"
        }
    }
}

$sendModel = Join-Path $modelDir "sendDocumentRequest.ts"
$sentModel = Join-Path $modelDir "documentSentResponse.ts"
$readModel = Join-Path $modelDir "documentReadItemResponse.ts"
Assert-GeneratedContains $sendModel @("shape_version_id: string;", "attributes: { [key: string]: string; };")
Assert-GeneratedContains $sentModel @("shape_version_id?: string;", "attributes?: { [key: string]: string; };")
Assert-GeneratedContains $readModel @("shape_version_id?: string;", "attributes?: { [key: string]: string; };")
Assert-GeneratedContains (Join-Path $modelDir "shapeRequest.ts") @(
    "tenant_attribute_bindings: Array<TenantAttributeBindingRequest>;",
    "attributes: Array<ShapeAttributeDefinitionRequest>;")
Assert-GeneratedContains (Join-Path $modelDir "povCreateRequest.ts") @("filter: any | null;")
Assert-GeneratedOmits $sendModel @("subject", "shape: string;")
Assert-GeneratedOmits $sentModel @("subject", "shape?: string;")
Assert-GeneratedOmits $readModel @("subject", "shape?: string;")

Write-Host "Generated client surface checks OK: $($expectedModels.Count) models, $($expectedServices.Count) API services."

Write-Host "OpenAPI smoke generation OK."
Write-Host "  spec : $specFile"
Write-Host "  models: $outDir"
Write-Host "Record the generator version ($GeneratorVersion) and CLI wrapper ($CliVersion) in the ledger (OAS-004)."
