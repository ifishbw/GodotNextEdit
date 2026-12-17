# Builds dist/next_edit-<version>.zip from the last commit.
# The zip holds only addons/next_edit (see .gitattributes), which is the layout the
# Godot Asset Library and Asset Store expect. Commit your changes first.
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$cfg = Get-Content "addons/next_edit/plugin.cfg" -Raw
if ($cfg -notmatch 'version="([^"]+)"') { throw "No version in plugin.cfg" }
$version = $Matches[1]

$dirty = git status --porcelain -- addons
if ($dirty) { Write-Warning "addons/ has uncommitted changes; they are NOT in the zip:`n$dirty" }

New-Item -ItemType Directory -Force dist | Out-Null
$zip = "dist/next_edit-$version.zip"
git archive --format=zip -o $zip HEAD
if ($LASTEXITCODE -ne 0) { throw "git archive failed" }

Write-Host "Built $zip"
tar -tf $zip
