<#
  Builds the Game Grumps Bingo site with WSL containers (wslc), tests it locally, and publishes it to Portainer.

    .\deploy\deploy.ps1              build, test, publish
    .\deploy\deploy.ps1 -NoPublish   build and test only
    .\deploy\deploy.ps1 -Rollback    put the previous image back on the server

  Steps:
   1. wslc build             -> game-grumps-bingo:latest
   2. wslc-compose up        -> local smoke test on http://localhost:8091 (then removed)
   3. wslc save              -> deploy\out\game-grumps-bingo.tar
   4. Portainer API          -> tag the running image :previous, load the new one, update the stack
   5. checks                 -> the container runs the new image ID, healthy, and serves the site

  Uses the same Portainer token as Charleston House (one token per Portainer user), stored once with
  Charleston-House\deploy\set-portainer-token.ps1.
#>
param(
  [switch]$NoPublish,
  [switch]$Rollback,
  [string]$Portainer = "http://192.168.1.40:8980",
  [string]$PublicUrl = "https://pauldevincentz.com/GGB",
  [string]$StackName = "game-grumps-bingo",
  # where to create the stack if Portainer has lost it (e.g. its data was reset)
  [int]$EndpointId = 3,
  [string]$Image = "game-grumps-bingo:latest",
  [int]$HostPort = 9680,  # must match portainer-stack.yml
  [int]$TestPort = 8091
)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path $PSScriptRoot -Parent
$out = Join-Path $PSScriptRoot "out"
New-Item -ItemType Directory -Force $out | Out-Null

function Step($msg) { Write-Host "`n== $msg" -ForegroundColor Cyan }
# runs a native tool; its stderr (progress, warnings) is shown, and only the exit code decides failure
# (Windows PowerShell 5.1 would otherwise turn any stderr line into a terminating error)
function Native {
  param([scriptblock]$cmd)
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  try { & $cmd 2>&1 | ForEach-Object { "$_" } | Out-Host } finally { $ErrorActionPreference = $old }
  if ($LASTEXITCODE -ne 0) { throw "command failed ($LASTEXITCODE): $cmd" }
}
function Quiet {
  param([scriptblock]$cmd)
  $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
  try { & $cmd 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -notmatch "is ignored|no wslc equivalent" } | Out-Host } finally { $ErrorActionPreference = $old }
}

function Get-Token {
  $f = Join-Path $env:APPDATA "charleston-house\portainer-token.xml"
  if (-not (Test-Path $f)) { throw "No Portainer token yet. Run Charleston-House\deploy\set-portainer-token.ps1 once." }
  $s = Import-Clixml $f
  [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
}
# Invoke-WebRequest rather than Invoke-RestMethod: in Windows PowerShell 5.1 the latter can sit on
# Docker's streamed image-load response long after the server has finished
function Api([string]$method, [string]$path, $body = $null, [string]$inFile = $null, [string]$contentType = "application/json", [int]$timeout = 60) {
  $p = @{ Method = $method; Uri = "$Portainer/api$path"; Headers = @{ "X-API-Key" = $script:token }; UseBasicParsing = $true; TimeoutSec = $timeout }
  if ($inFile) { $p.InFile = $inFile; $p.ContentType = $contentType }
  elseif ($null -ne $body) { $p.Body = ($body | ConvertTo-Json -Depth 10); $p.ContentType = "application/json" }
  $r = Invoke-WebRequest @p
  $text = if ($r.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($r.Content) } else { "$($r.Content)" }
  try { return $text | ConvertFrom-Json } catch { return $text }
}
function Find-Stack([switch]$AllowMissing) {
  $stacks = Api GET "/stacks"
  $s = $stacks | Where-Object { $_.Name -eq $StackName } | Select-Object -First 1
  if (-not $s -and -not $AllowMissing) { throw "Portainer has no stack named '$StackName'." }
  $s
}
function New-Stack([int]$ep) {
  $compose = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "portainer-stack.yml"))
  Api POST "/stacks/create/standalone/string?endpointId=$ep" @{ name = $StackName; stackFileContent = $compose; env = @() } -timeout 300 | Out-Null
}
function Update-Stack($stack) {
  # ReadAllText, not Get-Content: 5.1's Get-Content strings carry PSPath etc., which ConvertTo-Json would send
  $compose = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "portainer-stack.yml"))
  Api PUT "/stacks/$($stack.Id)?endpointId=$($stack.EndpointId)" @{ stackFileContent = $compose; env = @(); prune = $false; pullImage = $false } -timeout 300 | Out-Null
}
function Wait-Container($ep, [string]$wantImageId) {
  for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep 2
    $c = Api GET "/endpoints/$ep/docker/containers/game-grumps-bingo/json"
    $h = $c.State.Health.Status
    if ($c.Image -eq $wantImageId -and $h -eq "healthy") { return $c }
  }
  throw "Container did not become healthy on image $wantImageId (now: $($c.Image), $($c.State.Status)/$h)."
}

# ---------------------------------------------------------------- rollback
if ($Rollback) {
  $script:token = Get-Token
  $stack = Find-Stack; $ep = $stack.EndpointId
  Step "Rolling back to game-grumps-bingo:previous"
  $prev = Api GET "/endpoints/$ep/docker/images/game-grumps-bingo:previous/json"
  Api POST "/endpoints/$ep/docker/images/game-grumps-bingo:previous/tag?repo=game-grumps-bingo&tag=latest" | Out-Null
  Update-Stack $stack
  Wait-Container $ep $prev.Id | Out-Null
  Write-Host "Rolled back to build $($prev.Config.Labels.'cloud.rapps.game-grumps-bingo.build')." -ForegroundColor Green
  return
}

# ---------------------------------------------------------------- 1. build
Step "Building $Image with wslc"
# a build stamp label identifies this build on the server (Docker's image IDs differ between image stores)
$stampKey = "cloud.rapps.game-grumps-bingo.build"
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
Push-Location $root
try { Native { wslc build --progress plain --label "$stampKey=$stamp" -t $Image . } } finally { Pop-Location }
Write-Host "build $stamp"

# ---------------------------------------------------------------- 2. local test
Step "Smoke test on http://localhost:$TestPort"
$env:PORT = "$TestPort"
$compose = Join-Path $root "docker-compose.yml"
Quiet { wslc-compose -f $compose down }
Native { wslc-compose -f $compose up -d --force-recreate web }
try {
  $ok = $false
  for ($i = 0; $i -lt 20 -and -not $ok; $i++) {
    Start-Sleep 1
    try { $ok = (Invoke-WebRequest "http://localhost:$TestPort/healthz" -UseBasicParsing -TimeoutSec 3).Content.Trim() -eq "ok" } catch {}
  }
  if (-not $ok) { throw "local container never answered /healthz" }
  $localIndex = (Invoke-WebRequest "http://localhost:$TestPort/" -UseBasicParsing).Content
  if ($localIndex -notmatch "css/style\.css") { throw "local container served an unexpected page" }
  # every local file the page and its stylesheet load must exist
  $css = (Invoke-WebRequest "http://localhost:$TestPort/css/style.css" -UseBasicParsing).Content
  $refs = @([regex]::Matches($localIndex, '(?:src|href)="(?!https?:|#)([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
  $refs += [regex]::Matches($css, "url\('\.\./([^']+)'\)") | ForEach-Object { $_.Groups[1].Value }
  $refs = $refs | Sort-Object -Unique
  # at the root and under /GGB/, the public path
  foreach ($r in $refs) { foreach ($base in "", "GGB/") { Invoke-WebRequest "http://localhost:$TestPort/$base$r" -UseBasicParsing -TimeoutSec 10 | Out-Null } }
  Write-Host "ok: healthz, index.html, $(@($refs).Count) assets at / and /GGB/"
} finally {
  Quiet { wslc-compose -f $compose down }
}
if ($NoPublish) { Write-Host "`nBuilt and tested; not published (-NoPublish)." -ForegroundColor Green; return }

# ---------------------------------------------------------------- 3. save
Step "Saving image"
$tar = Join-Path $out "game-grumps-bingo.tar"
Remove-Item $tar -ErrorAction SilentlyContinue
Native { wslc save -o $tar $Image }
Write-Host ("{0:N1} MB" -f ((Get-Item $tar).Length / 1MB))

# ---------------------------------------------------------------- 4. publish
Step "Publishing to Portainer ($Portainer)"
$script:token = Get-Token
$stack = Find-Stack -AllowMissing
if ($stack) { $ep = $stack.EndpointId }
else {
  $ep = $EndpointId
  $null = Api GET "/endpoints/$ep"  # fails loudly if that endpoint is gone too
  Write-Host "Portainer has no stack named '$StackName': it will be created on endpoint $ep" -ForegroundColor Yellow
}
# keep what the container is actually running (not whatever :latest is: a failed earlier run may have moved it)
try {
  $running = (Api GET "/endpoints/$ep/docker/containers/game-grumps-bingo/json").Image
  Api POST "/endpoints/$ep/docker/images/$running/tag?repo=game-grumps-bingo&tag=previous" | Out-Null
  Write-Host "kept the running image as game-grumps-bingo:previous"
} catch { Write-Host "no running container; nothing kept as :previous" }
$sw = [Diagnostics.Stopwatch]::StartNew()
Api POST "/endpoints/$ep/docker/images/load?quiet=1" -inFile $tar -contentType "application/x-tar" -timeout 300 | Out-Null
Write-Host ("uploaded in {0:N0} s" -f $sw.Elapsed.TotalSeconds)
$remote = Api GET "/endpoints/$ep/docker/images/game-grumps-bingo:latest/json"
$remoteStamp = $remote.Config.Labels.$stampKey
if ($remoteStamp -ne $stamp) { throw "server's game-grumps-bingo:latest is build '$remoteStamp', expected '$stamp'" }
Write-Host "image loaded on the server"
if ($stack) { Update-Stack $stack } else { New-Stack $ep; Write-Host "stack '$StackName' created" }

# ---------------------------------------------------------------- 5. verify
Step "Verifying"
Wait-Container $ep $remote.Id | Out-Null
Write-Host "container healthy on the new image"
$direct = "http://$(([Uri]$Portainer).Host):$HostPort"
if ((Invoke-WebRequest "$direct/" -UseBasicParsing -TimeoutSec 15).Content -ne $localIndex) { throw "$direct does not serve the new index.html" }
Write-Host "$direct serves the new build"
if ($PublicUrl) {
  # /healthz only exists in the container, so it shows whether the reverse proxy sends traffic to it yet
  $proxied = $false
  try { $proxied = "$((Invoke-WebRequest "$PublicUrl/healthz" -UseBasicParsing -TimeoutSec 15).Content)".Trim() -eq "ok" } catch {}
  if ($proxied) { Write-Host "$PublicUrl is served by the container" }
  else { Write-Warning "$PublicUrl is not proxied to the container yet (that is set up in the reverse proxy)." }
}
Write-Host "`nDeployed build $stamp. Undo with: .\deploy\deploy.ps1 -Rollback" -ForegroundColor Green
