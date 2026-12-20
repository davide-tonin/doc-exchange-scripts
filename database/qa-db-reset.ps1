param(
    [string] $ServiceRepository = "C:\Users\DavideTonin\IdeaProjects\doc-exchange-service",
    [string] $DatabaseRepository = "C:\Users\DavideTonin\DataGripProjects\doc-exchange-db",
    [string] $FlywayConfig = "flyway.conf"
)

$ErrorActionPreference = "Stop"
$expectedJdbcUrl = "jdbc:postgresql://localhost:5433/de-db"
$databaseRepositoryPath = (Resolve-Path -LiteralPath $DatabaseRepository).Path
$flywayConfigPath = (Resolve-Path -LiteralPath (
    Join-Path $databaseRepositoryPath $FlywayConfig
)).Path

$configuredUrl = Get-Content -LiteralPath $flywayConfigPath |
    Where-Object { $_ -match "^\s*flyway\.url\s*=" } |
    Select-Object -First 1
if ($null -eq $configuredUrl) {
    throw "flyway.url is missing from $flywayConfigPath."
}
$configuredUrl = ($configuredUrl -split "=", 2)[1].Trim()
if ($configuredUrl -ne $expectedJdbcUrl) {
    throw ("Refusing destructive Flyway clean. Expected '$expectedJdbcUrl', " +
        "but $flywayConfigPath targets '$configuredUrl'.")
}

$configuredUser = Get-Content -LiteralPath $flywayConfigPath |
    Where-Object { $_ -match "^\s*flyway\.user\s*=" } |
    Select-Object -First 1
$configuredPassword = Get-Content -LiteralPath $flywayConfigPath |
    Where-Object { $_ -match "^\s*flyway\.password\s*=" } |
    Select-Object -First 1
if ($null -eq $configuredUser -or $null -eq $configuredPassword) {
    throw "flyway.user and flyway.password are required in $flywayConfigPath."
}
$configuredUser = ($configuredUser -split "=", 2)[1].Trim()
$configuredPassword = ($configuredPassword -split "=", 2)[1].Trim()

$initScriptPath = (Resolve-Path -LiteralPath (
    Join-Path $databaseRepositoryPath "src\main\resources\db\migration\_init__roles_and_schema.sql"
)).Path

$flyway = Get-Command flyway -ErrorAction SilentlyContinue
if ($null -eq $flyway) {
    throw "Flyway CLI is not available on PATH."
}

$psql = Get-Command psql -ErrorAction SilentlyContinue
if ($null -eq $psql) {
    $postgres18Psql = "C:\Program Files\PostgreSQL\18\bin\psql.exe"
    if (-not (Test-Path -LiteralPath $postgres18Psql)) {
        throw "PostgreSQL psql is not available on PATH or at $postgres18Psql."
    }
    $psqlSource = $postgres18Psql
}
else {
    $psqlSource = $psql.Source
}

Write-Host "Reset target verified: $expectedJdbcUrl" -ForegroundColor Yellow
Write-Host "Using native PostgreSQL on localhost:5433; Docker PostgreSQL is not touched."

# The migration user cannot create cluster roles. Check them before the clean, which cannot be undone.
$requiredRoles = @([regex]::Matches((Get-Content -LiteralPath $initScriptPath -Raw),
    "rolname\s*=\s*'([a-z_]+)'") | ForEach-Object { $_.Groups[1].Value }) +
    @("routing_owner", "catalog_owner", "claim_owner") | Sort-Object -Unique
$roleList = ($requiredRoles | ForEach-Object { "'$_'" }) -join ","
$previousPgPassword = [Environment]::GetEnvironmentVariable("PGPASSWORD", "Process")
try {
    $env:PGPASSWORD = $configuredPassword
    $presentRoles = @(& $psqlSource -h localhost -p 5433 -U $configuredUser -d de-db -X -At `
        -c "SELECT rolname FROM pg_roles WHERE rolname IN ($roleList)")
    if ($LASTEXITCODE -ne 0) { throw "Cannot read the roles of the local QA server." }
}
finally {
    if ($null -eq $previousPgPassword) { Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue }
    else { $env:PGPASSWORD = $previousPgPassword }
}
$missingRoles = @($requiredRoles | Where-Object { $_ -notin $presentRoles })
if ($missingRoles.Count -ne 0) {
    throw ("Nothing was changed. These roles are missing: $($missingRoles -join ', '). Create them once as " +
        "superuser: & '$psqlSource' -h localhost -p 5433 -U postgres -d de-db -v ON_ERROR_STOP=1 -f '$initScriptPath'")
}

Push-Location $databaseRepositoryPath
try {
    # Flyway clean drops the configured schema. Reapply the repository's
    # cluster/schema bootstrap after clean and before numbered migrations so
    # application and worker roles retain schema USAGE on the rebuilt schema.
    & $flyway.Source "-configFiles=$flywayConfigPath" clean
    if ($LASTEXITCODE -ne 0) {
        throw "Flyway clean failed with exit code $LASTEXITCODE."
    }

    $previousPgPassword = [Environment]::GetEnvironmentVariable("PGPASSWORD", "Process")
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $env:PGPASSWORD = $configuredPassword
        # Windows PowerShell wraps native stderr (including harmless psql
        # NOTICE/WARNING lines) as ErrorRecord objects when a caller redirects
        # output. psql's exit code remains the authoritative result.
        $ErrorActionPreference = "Continue"
        & $psqlSource -h localhost -p 5433 -U $configuredUser -d de-db -X -v ON_ERROR_STOP=1 -f $initScriptPath
        $psqlExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
        if ($null -eq $previousPgPassword) {
            Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
        }
        else {
            $env:PGPASSWORD = $previousPgPassword
        }
    }
    if ($psqlExitCode -ne 0) {
        throw "Database bootstrap failed with exit code $psqlExitCode."
    }

    & $flyway.Source "-configFiles=$flywayConfigPath" migrate validate
    if ($LASTEXITCODE -ne 0) {
        throw "Flyway migrate/validate failed with exit code $LASTEXITCODE."
    }
}
finally {
    Pop-Location
}

Write-Host "Local QA database is empty and migrated: $expectedJdbcUrl" -ForegroundColor Green
