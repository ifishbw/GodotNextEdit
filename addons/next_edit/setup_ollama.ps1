# Installs Ollama (if missing) and pulls the Sweep Next-Edit 1.5B model.
# Usage: powershell -ExecutionPolicy Bypass -File setup_ollama.ps1 [-ModelsDir D:\Ollama\models]
param(
    [string]$ModelsDir = "",
    [string]$Model = "hf.co/sweepai/sweep-next-edit-1.5B"
)

$ErrorActionPreference = "Stop"

if ($ModelsDir -ne "") {
    New-Item -ItemType Directory -Force $ModelsDir | Out-Null
    [Environment]::SetEnvironmentVariable("OLLAMA_MODELS", $ModelsDir, "User")
    $env:OLLAMA_MODELS = $ModelsDir
    Write-Host "Ollama models will be stored in $ModelsDir"
}

$ollama = Get-Command ollama -ErrorAction SilentlyContinue
if (-not $ollama) {
    $exe = Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"
    if (-not (Test-Path $exe)) {
        Write-Host "Installing Ollama with winget..."
        winget install --id Ollama.Ollama -e --accept-source-agreements --accept-package-agreements
    }
    $ollama = $exe
} else {
    $ollama = $ollama.Source
}

try {
    Invoke-RestMethod -Uri "http://127.0.0.1:11434/api/version" -TimeoutSec 2 | Out-Null
} catch {
    Write-Host "Starting the Ollama server..."
    Start-Process -FilePath $ollama -ArgumentList "serve" -WindowStyle Hidden
    Start-Sleep -Seconds 4
}

Write-Host "Pulling $Model ..."
& $ollama pull $Model
& $ollama list
Write-Host "Done. Enable the 'Next Edit' plugin in Project > Project Settings > Plugins."
