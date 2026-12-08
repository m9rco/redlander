<#
.SYNOPSIS
  Downloads and installs Redlander for Windows (agent and/or center).

  Mirrors install.sh: verifies SHA256, installs redlander-agent.exe /
  redlander-center.exe into a local bin directory, and can optionally
  trigger `pair` immediately.

.DESCRIPTION
  Usage (PowerShell):
    .\install.ps1 -Role agent -Version latest
    .\install.ps1 -Role agent -Connect center.example.com
    .\install.ps1 -Role both -Version v0.1.0

.PARAMETER Role
  Which components to install: agent | center | both (default: agent).

.PARAMETER Version
  Release tag to install (default: latest).

.PARAMETER Prefix
  Install prefix (default: $env:LOCALAPPDATA\redlander\bin).

.PARAMETER Connect
  After installing agent, immediately run `redlander-agent pair --center <host>`.

.EXAMPLE
  .\install.ps1 -Role agent -Connect center.example.com
#>
[CmdletBinding()]
param(
  [string]$Repo = "m9rco/redlander",
  [ValidateSet("agent", "center", "both")]
  [string]$Role = "agent",
  [string]$Version = "latest",
  [string]$Prefix = "",
  [string]$ConnectCenter = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Repo -eq "m9rco/redlander") { $Repo = "m9rco/redlander" }

if (-not $Prefix) {
  $Prefix = Join-Path $env:LOCALAPPDATA "redlander"
}
$Prefix = Join-Path $Prefix "bin"
New-Item -ItemType Directory -Force -Path $Prefix | Out-Null

$arch = "x86_64"
if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $arch = "aarch64" }
$archive = "redlander-windows-$arch.zip"

if ($Version -eq "latest") {
  $baseUrl = "https://github.com/$Repo/releases/latest/download"
} else {
  $baseUrl = "https://github.com/$Repo/releases/download/$Version"
}
$archiveUrl = "$baseUrl/$archive"
$sigUrl = "$baseUrl/SHA256SUMS"

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("redlander-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
try {
  Write-Host "Downloading $archive from $baseUrl ..."
  $archivePath = Join-Path $tempDir $archive
  Invoke-WebRequest -UseBasicParsing -Uri $archiveUrl -OutFile $archivePath -RetryCount 3

  $sigPath = Join-Path $tempDir "SHA256SUMS"
  Invoke-WebRequest -UseBasicParsing -Uri $sigUrl -OutFile $sigPath -RetryCount 3

  $expected = (Get-Content $sigPath | Where-Object { $_ -match [regex]::Escape("  $archive$") } |
    ForEach-Object { ($_ -split '\s+')[0] }).Trim()
  if (-not $expected) {
    Write-Error "Checksum entry for $archive not found in SHA256SUMS"
    exit 1
  }
  $actual = (Get-FileHash -Algorithm SHA256 -Path $archivePath).Hash.ToLower()
  if ($expected -ne $actual) {
    Write-Error "SHA256 mismatch for $archive: expected $expected, got $actual"
    exit 1
  }

  Expand-Archive -LiteralPath $archivePath -DestinationPath $tempDir -Force

  function Install-Bin([string]$Name) {
    $src = Join-Path $tempDir "$Name.exe"
    if (-not (Test-Path $src)) {
      Write-Error "Binary $Name.exe missing from archive"
      exit 1
    }
    $dst = Join-Path $Prefix "$Name.exe"
    Copy-Item -LiteralPath $src -Destination $dst -Force
    Write-Host "Installed $dst"
  }

  switch ($Role) {
    "agent" { Install-Bin "redlander-agent" }
    "center" { Install-Bin "redlander-center" }
    "both" { Install-Bin "redlander-agent"; Install-Bin "redlander-center" }
  }

  if ($ConnectCenter -and $Role -ne "center") {
    & (Join-Path $Prefix "redlander-agent.exe") pair --center $ConnectCenter
  }

  Write-Host ""
  Write-Host "Redlander installed to: $Prefix"
  Write-Host "Add '$Prefix' to your PATH to use redlander-agent / redlander-center from any shell."
  if ($Role -ne "center") {
    Write-Host "Tip: to keep the agent running in the background on Windows, use:"
    Write-Host "  redlander-agent serve-paired <host.json>   (or register a scheduled task / service)"
  }
} finally {
  Remove-Item -Recurse -Force $tempDir -ErrorAction SilentlyContinue
}
