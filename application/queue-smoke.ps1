param([string] $ServiceRepository = "C:/Users/DavideTonin/IdeaProjects/doc-exchange-service", [switch] $FullSuite)
$ErrorActionPreference = "Stop"
$repo = (Resolve-Path -LiteralPath $ServiceRepository).Path
& "$PSScriptRoot/../database/Ensure-Docker.ps1"
Push-Location $repo
try {
    # Real service/controller/native DB pipeline; disposable Testcontainers database.
    # No QA reset, existing fixture, performance task or external body store is used.
    if ($FullSuite) { & .\gradlew.bat test --console=plain }
    else { & .\gradlew.bat test --tests '*DocumentQueueFlowIT' --tests '*DocumentAcceptanceRetryIT' --tests '*RoutingNoSkipIT' --tests '*ClaimDeliveryIT' --tests '*PostmanOpenApiExportIT' --console=plain }
    if ($LASTEXITCODE -ne 0) { throw "Queue product smoke failed" }
    & node postman/generator.mjs --public build/postman/openapi/public.json --internal build/postman/openapi/internal.json --check
    if ($LASTEXITCODE -ne 0) { throw "Generated API collections are stale" }
}
finally { Pop-Location }
Write-Host "Queue product smoke passed: committed Send, routing, reads in both directions, late claims and recovery."
