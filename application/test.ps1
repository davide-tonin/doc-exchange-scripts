param(
    [string] $ServiceRepository = "C:\\Users\\DavideTonin\\IdeaProjects\\doc-exchange-service",
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]] $GradleArgs
)

$ErrorActionPreference = "Stop"

$repoRoot = (Resolve-Path -LiteralPath $ServiceRepository).Path

if ($GradleArgs.Count -eq 0) {
    $GradleArgs = @("test")
}

& "$PSScriptRoot\..\database\Ensure-Docker.ps1"
Push-Location $repoRoot
try {
    & ".\gradlew.bat" @GradleArgs
    $gradleExitCode = $LASTEXITCODE
}
finally {
    Pop-Location
}
exit $gradleExitCode
