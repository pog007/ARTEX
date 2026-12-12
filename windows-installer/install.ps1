# ARTEX install script (Windows): 1) all-Docker  2) local build & run
#
# Usage, from a checkout of https://github.com/BaaRai/ARTEX (no edit to the
# upstream files is required; this script is a drop-in):
#   powershell -ExecutionPolicy Bypass -File .\windows-installer\install.ps1
#
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
[CmdletBinding()]
param([string]$RepoRoot = '')

$ErrorActionPreference = 'Stop'
# pipe text to native tools (psql) as UTF-8 instead of ASCII
$OutputEncoding = New-Object System.Text.UTF8Encoding $false

function Info($m) { Write-Host "[*] $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "[+] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[!] $m" -ForegroundColor Yellow }
function Die($m)  { Write-Host "[x] $m" -ForegroundColor Red; exit 1 }
function Ask($p, $d = '') {
  $prompt = if ($d -ne '') { "$p [$d]" } else { $p }
  $a = Read-Host $prompt
  if ([string]::IsNullOrEmpty($a)) { $d } else { $a }
}
function Rand {
  $chars = [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
  $bytes = New-Object byte[] 24
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}
function Have($cmd) { [bool](Get-Command $cmd -ErrorAction SilentlyContinue) }
# The installer is a drop-in for an upstream checkout, so it must not depend on
# living at the repo root: accept the checkout the script sits in, that
# checkout's parent, or an explicit -RepoRoot.
function Resolve-RepoRoot($scriptDir, $explicit) {
  if ($explicit -ne '') {
    if (Test-Path (Join-Path $explicit 'docker-compose.yml')) { return (Resolve-Path -LiteralPath $explicit).Path }
    Die "-RepoRoot '$explicit' does not contain docker-compose.yml"
  }
  foreach ($c in @($scriptDir, (Split-Path -Parent $scriptDir))) {
    if ($c -and (Test-Path (Join-Path $c 'docker-compose.yml'))) { return (Resolve-Path -LiteralPath $c).Path }
  }
  if (Have git) {
    $top = (& git -C $scriptDir rev-parse --show-toplevel 2>$null | Out-String).Trim()
    if ($top -ne '' -and (Test-Path (Join-Path $top 'docker-compose.yml'))) { return $top }
  }
  Die "cannot find the ARTEX checkout: no docker-compose.yml next to this script or one level up. Run it from a checkout of BaaRai/ARTEX, or pass -RepoRoot <path>"
}
Set-Location -LiteralPath (Resolve-RepoRoot $PSScriptRoot $RepoRoot)
# Native commands don't throw on failure; check the exit code explicitly.
# Keep the remaining arguments as an array even when there is only one item.
# Otherwise splatting a scalar string such as "ci" can be expanded incorrectly.
function Run {
  $exe = $args[0]
  $rest = @($args | Select-Object -Skip 1)
  & $exe @rest
  if ($LASTEXITCODE -ne 0) { Die "$exe $($rest -join ' ') failed (exit $LASTEXITCODE)" }
}
# Run silently and return success; keep remaining arguments as a real array.
function Test-Native {
  $ErrorActionPreference = 'Continue'
  $exe = $args[0]
  $rest = @($args | Select-Object -Skip 1)
  & $exe @rest *> $null
  $LASTEXITCODE -eq 0
}
# BOM-less UTF-8: Go's JSON parser rejects a BOM, and CRLF in .env would leave a
# trailing CR inside every value Compose reads.
function WriteUtf8($path, $text) {
  [System.IO.File]::WriteAllText((Join-Path $PWD $path), $text, (New-Object System.Text.UTF8Encoding $false))
}
# -- .env helpers ------------------------------------------------
function Read-EnvLines {
  if (Test-Path .env) { @(Get-Content -LiteralPath .env) } else { @() }
}
function Get-EnvValue($Key) {
  $lines = @(Read-EnvLines)
  $pattern = '^' + [regex]::Escape($Key) + '=(.*)$'
  $hit = $lines | Where-Object { $_ -match $pattern } | Select-Object -First 1
  if ($null -eq $hit) { return '' }
  ([regex]::Match($hit, $pattern)).Groups[1].Value.Trim()
}
function Set-EnvValue($Lines, $Key, $Value) {
  $found = $false
  $out = foreach ($l in @($Lines)) {
    if ($l -match ('^\s*' + [regex]::Escape($Key) + '=')) { $found = $true; "$Key=$Value" }
    elseif ($l -match ('^\s*#\s*' + [regex]::Escape($Key) + '=')) { $found = $true; "$Key=$Value" }
    else { $l }
  }
  $out = @($out)
  if (-not $found) { $out += "$Key=$Value" }
  ,$out
}
# version/revision stamped into the build from the checkout, empty outside git
function Get-BuildIdentity {
  $id = @{ Version = ''; Revision = '' }
  if (-not (Have git)) { return $id }
  $inside = (& git rev-parse --is-inside-work-tree 2>$null | Out-String).Trim()
  if ($inside -ne 'true') { return $id }
  $ver = (& git describe --tags --always --dirty 2>$null | Out-String).Trim()
  if ([string]::IsNullOrEmpty($ver)) { $ver = (& git rev-parse --short HEAD 2>$null | Out-String).Trim() }
  if (-not [string]::IsNullOrEmpty($ver)) { $id.Version = $ver }
  $rev = (& git rev-parse HEAD 2>$null | Out-String).Trim()
  if (-not [string]::IsNullOrEmpty($rev)) { $id.Revision = $rev }
  $id
}
# config.json carries the database password: drop inherited ACEs and grant the
# current user only (the Windows counterpart of chmod 600).
function Restrict-File($path) {
  try {
    & icacls $path /inheritance:r /grant:r "$($env:USERNAME):(R,W)" *> $null
  } catch {
    Warn "could not restrict permissions on $path; restrict it manually"
  }
}

# Docker Desktop (the only Docker engine on Windows) serves ./data, ./keys and
# ./skills as bind mounts the container cannot lock down, so the agent-isolation
# self-test refuses to start and the panel crash-loops. The desktop overlay swaps
# those three mounts for Docker-managed named volumes, keeping isolation enabled.
$ComposeFiles = @('-f', 'docker-compose.yml', '-f', 'docker-compose.desktop.yml')

# A bind-mount deployment that already holds sealed secrets must seed the named
# volumes before the first up: otherwise the panel starts against a database
# whose secrets it cannot decrypt with an empty keys volume.
function Test-VolumeMigration {
  if ((Get-EnvValue 'ARTEX_SECRET_KEY') -ne '') { return }
  $populated = $false
  foreach ($d in @('keys', 'data')) {
    if (Test-Path $d) {
      if (@(Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue).Count -gt 0) { $populated = $true }
    }
  }
  if (-not $populated) { return }
  Warn "existing ./keys or ./data found: this install moves them into Docker volumes."
  Warn "if that database already holds encrypted secrets, seed the volumes BEFORE the first up:"
  Write-Host "    docker compose -f docker-compose.yml -f docker-compose.desktop.yml create artex"
  Write-Host "    docker compose -f docker-compose.yml -f docker-compose.desktop.yml cp ./keys/. artex:/app/keys"
  Write-Host "    docker compose -f docker-compose.yml -f docker-compose.desktop.yml cp ./data/. artex:/app/data"
  Warn "or set ARTEX_SECRET_KEY in .env; then rerun this script."
  if ((Ask 'Continue anyway? (y/n)' 'n') -ne 'y') {
    Die "aborted: seed the volumes or set ARTEX_SECRET_KEY and rerun"
  }
}

# -- docker environment check ------------------------------------
function Ensure-Docker {
  if (-not (Have docker)) {
    Warn "docker not detected"
    Die "please install Docker Desktop (https://www.docker.com/products/docker-desktop/ or: winget install Docker.DockerDesktop) and retry"
  }

  # Check Compose separately. Avoid Test-Native here because recent PowerShell
  # versions can report a false negative when native output streams are redirected.
  & docker compose version *> $null
  if ($LASTEXITCODE -ne 0) {
    Die "docker is installed but Docker Compose is not available"
  }

  # The checkout build is BuildKit-only: without the buildx plugin Compose falls
  # back to the legacy builder and the Dockerfile stops at the first stage.
  & docker buildx version *> $null
  if ($LASTEXITCODE -ne 0) {
    Die "docker buildx not detected; the image build needs it. Docker Desktop includes it; otherwise update Docker Desktop or install the buildx plugin"
  }

  # Query the server directly instead of using redirected `docker info`.
  # A non-empty server version proves that the Docker Engine is reachable.
  $serverVersion = & docker version --format '{{.Server.Version}}' 2>$null
  $dockerExitCode = $LASTEXITCODE
  if ($dockerExitCode -ne 0 -or [string]::IsNullOrWhiteSpace(($serverVersion | Out-String).Trim())) {
    Die "docker is installed but the engine is not running; start Docker Desktop and retry"
  }

  Ok "docker and docker compose detected (engine $(($serverVersion | Out-String).Trim()))"
}

# -- .env for the all-Docker path --------------------------------
# The panel and the runner fail closed unless ARTEX_RUNNER_TOKEN is set, so the
# token is generated with the rest of the setup instead of being left empty.
function Ensure-Env {
  if (-not (Test-Path .env)) {
    $lines = if (Test-Path .env.example) { @(Get-Content .env.example) } else { @() }
    $pw  = Ask 'Postgres password (press Enter to generate randomly)' (Rand)
    $key = Ask 'ANTHROPIC_API_KEY (may be empty, configure later in the UI)' ''
    $lines = Set-EnvValue $lines 'POSTGRES_PASSWORD' $pw
    $lines = Set-EnvValue $lines 'ANTHROPIC_API_KEY' $key
    # a handwritten .env may carry CRLF; rewriting it as LF normalizes it
    WriteUtf8 '.env' ((@($lines) -join "`n") + "`n")
    Ok ".env generated (POSTGRES_PASSWORD set)"
  } else {
    Info "reusing existing .env"
  }

  $lines = @(Read-EnvLines)
  if ((Get-EnvValue 'ARTEX_RUNNER_TOKEN') -eq '') {
    $lines = Set-EnvValue $lines 'ARTEX_RUNNER_TOKEN' (Rand)
    Ok "ARTEX_RUNNER_TOKEN generated"
  }
  $id = Get-BuildIdentity
  if ($id.Version -ne '') {
    $lines = Set-EnvValue $lines 'ARTEX_VERSION' $id.Version
    if ($id.Revision -ne '') { $lines = Set-EnvValue $lines 'ARTEX_REVISION' $id.Revision }
    Ok "Build identity: $($id.Version)"
  }
  WriteUtf8 '.env' ((@($lines) -join "`n") + "`n")
}

# -- 1) All-Docker -----------------------------------------------
function Install-Docker {
  Ensure-Docker
  Ensure-Env

  # The Dockerfile builds the frontend and the Go binary in its own stages, so
  # nothing has to be prebuilt on the host. artex-worker and artex-egress-proxy
  # live in the build-only profile: a plain `up -d` skips them and the first
  # task then fails with "No such image: artex-egress-proxy:local" (#900).
  Info "building the panel and the sandbox images from this checkout..."
  Run docker compose @ComposeFiles build artex artex-runner
  Run docker compose @ComposeFiles --profile build-only build artex-worker artex-egress-proxy

  Test-VolumeMigration
  Info "starting... (the first start pulls PostgreSQL)"
  Run docker compose @ComposeFiles up -d
  Ok "started -> http://localhost:8787 (agent isolation enabled via the desktop overlay)"
  Info "setup token: docker compose @ComposeFiles logs artex | Select-String 'Setup token'"
  Info "view logs: docker compose @ComposeFiles logs -f artex"
}

# -- 2) Local build & run ----------------------------------------
function Install-Local {
  Write-Host "Database setup:"
  Write-Host "  1) Connect to an existing PostgreSQL"
  Write-Host "  2) Start a PostgreSQL with Docker (requires docker)"
  switch (Ask 'Choose' '1') {
    '2' {
      Ensure-Docker
      $pw = Ask 'Postgres password (press Enter for random)' (Rand)
      $names = docker ps -a --format '{{.Names}}'
      if ($names -contains 'artex-pg') {
        Info "reusing existing artex-pg container"
        Run docker start artex-pg | Out-Null
      } else {
        # loopback only: the database has no business answering on the LAN
        Run docker run -d --name artex-pg -p 127.0.0.1:5432:5432 `
          -e POSTGRES_USER=artex -e "POSTGRES_PASSWORD=$pw" -e POSTGRES_DB=artex `
          -v artex-pg:/var/lib/postgresql/data postgres:16-alpine
      }
      # POSTGRES_PASSWORD only applies to an empty volume; force the chosen password
      # so config.json matches even when the artex-pg volume is reused
      Info "waiting for PostgreSQL..."
      for ($i = 0; $i -lt 30; $i++) {
        if (Test-Native docker exec artex-pg pg_isready -h 127.0.0.1 -U artex -d artex) { break }
        Start-Sleep -Seconds 1
      }
      # the password goes through stdin, not argv, to avoid Windows argument quoting
      $sqlPw = $pw -replace "'", "''"
      "ALTER USER artex PASSWORD '$sqlPw';" | docker exec -i artex-pg psql -q -U artex -d artex -v ON_ERROR_STOP=1
      if ($LASTEXITCODE -ne 0) { Die "failed to set the artex password" }
      $db = [ordered]@{ host = '127.0.0.1'; port = 5432; user = 'artex'; password = $pw; dbname = 'artex'; sslmode = 'disable' }
    }
    default {
      $db = [ordered]@{
        host     = Ask 'Database host' '127.0.0.1'
        port     = [int](Ask 'Port' '5432')
        user     = Ask 'User' 'artex'
        password = Ask 'Password' ''
        dbname   = Ask 'Database name' 'artex'
        sslmode  = Ask 'sslmode (disable/require)' 'disable'
      }
    }
  }

  # generate config.json (ConvertTo-Json escapes quotes/backslashes in the password)
  WriteUtf8 'config.json' ((@{ database = $db } | ConvertTo-Json) + "`n")
  Restrict-File 'config.json'
  Ok "config.json generated (restricted to $($env:USERNAME))"

  # go environment check
  if (-not (Have go)) { Die "Go not detected; please install Go (>=1.26.11) first: https://go.dev/dl/" }
  Ok "Go: $(go version)"

  $env:CGO_ENABLED = '0'
  $id = Get-BuildIdentity
  $ldflags = if ($id.Version -ne '') {
    $l = "-X main.version=$($id.Version)"
    if ($id.Revision -ne '') { $l = "$l -X main.revision=$($id.Revision)" }
    $l
  } else { '' }

  # embedding the frontend requires node to produce the static assets
  if ((Have npm.cmd) -and (Have node)) {
    $nodeVer = [version]((node -v).TrimStart('v'))
    if ($nodeVer -lt [version]'20.9.0') { Die "Node $nodeVer detected; Next.js needs Node >= 20.9 (nvm-windows: nvm install 22 && nvm use 22)" }
    Info "building frontend static assets..."
    Push-Location web
    try {
      Run npm.cmd ci --ignore-scripts
      # build:static uses POSIX "NEXT_EXPORT=1 next build", which cmd.exe can't run
      $env:NEXT_EXPORT = '1'
      Run npx.cmd next build
    } finally {
      Remove-Item Env:NEXT_EXPORT -ErrorAction SilentlyContinue
      Pop-Location
    }
    if (Test-Path server\webui\dist) { Remove-Item -Recurse -Force server\webui\dist }
    New-Item -ItemType Directory -Force server\webui | Out-Null
    Copy-Item -Recurse web\out server\webui\dist
    Info "compiling embedded single binary..."
    Run go build -tags embedui -trimpath -ldflags $ldflags -o artex.exe ./cmd/artex
  } else {
    Warn "npm not detected: building a backend WITHOUT the embedded frontend (run npm run dev separately for the frontend)"
    Run go build -ldflags $ldflags -o artex.exe ./cmd/artex
  }
  Ok "build complete -> .\artex.exe"

  Info "starting... (Ctrl-C to exit)"
  & .\artex.exe
}

Write-Host "=============================="
Write-Host "  ARTEX Install"
Write-Host "  1) All-Docker install"
Write-Host "  2) Run locally (go build)"
Write-Host "=============================="
switch (Ask 'Choose' '1') {
  '1' { Install-Docker }
  '2' { Install-Local }
  default { Die "invalid choice" }
}
