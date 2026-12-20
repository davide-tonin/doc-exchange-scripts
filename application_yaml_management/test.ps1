param([string] $ServiceRepository = "C:/Users/DavideTonin/IdeaProjects/doc-exchange-service")
$ErrorActionPreference = "Stop"
$previousDirectory = $env:QUEUE_STAGE_DIRECTORY
$env:QUEUE_STAGE_DIRECTORY = $PSScriptRoot
Push-Location (Resolve-Path -LiteralPath $ServiceRepository).Path
try {
    & .\gradlew.bat test --tests '*RealStageDocumentsTest' --console=plain
    if ($LASTEXITCODE -ne 0) { throw "Stage preflight/binding failed" }
}
finally { Pop-Location; $env:QUEUE_STAGE_DIRECTORY = $previousDirectory }
