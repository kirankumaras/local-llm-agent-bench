param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "local_agent_config.json"),
    [int]$IntervalSec = 5
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ConfigPath)) {
    throw "Config file not found: $ConfigPath"
}

$cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
$safety = $cfg.safety
$ollamaUrl = $cfg.ollama_url

function Stop-AllLoadedModels {
    try {
        $ps = Invoke-RestMethod -Uri "$ollamaUrl/api/ps" -Method Get -TimeoutSec 5
        foreach ($m in $ps.models) {
            Write-Host "  [AUTO-UNLOAD] Unloading model '$($m.name)' to protect PC..." -ForegroundColor Red
            $body = @{ model = $m.name; keep_alive = 0 } | ConvertTo-Json -Compress
            Invoke-RestMethod -Uri "$ollamaUrl/api/generate" -Method Post -Body $body -ContentType "application/json" -TimeoutSec 10 | Out-Null
        }
    } catch {
        Write-Host "  [WARN] Could not contact Ollama to unload models: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Local Agent Live Safety Watchdog (Ctrl+C to stop)" -ForegroundColor Cyan
Write-Host (" Limits -> GPU <= {0}C | Free RAM >= {1} GB (crit {2} GB) | PageFile < {3} MB | Auto-Unload: {4}" -f `
    $safety.max_gpu_temp_c, $safety.min_free_ram_gb, $safety.critical_free_ram_gb, $safety.max_pagefile_used_mb, $safety.auto_unload_on_critical) -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

while ($true) {
    $now = Get-Date -Format "HH:mm:ss"
    $gpuLine = & nvidia-smi --query-gpu=temperature.gpu,memory.used,memory.total,power.draw,utilization.gpu --format=csv,noheader,nounits 2>$null
    $gpuTemp = -1; $vramUsed = -1; $vramTotal = -1; $gpuW = 0; $gpuUtil = 0
    if ($gpuLine) {
        $firstGpuLine = ($gpuLine -split "`r?`n" | Select-Object -First 1)
        $g = $firstGpuLine.Split(",") | ForEach-Object { $_.Trim() }
        $gpuTemp   = [int]$g[0]
        $vramUsed  = [int]$g[1]
        $vramTotal = [int]$g[2]
        $gpuW      = [double]$g[3]
        $gpuUtil   = [int]$g[4]
    }

    $freeGB = 0.0; $pageMB = 0
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $freeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
    } catch {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
        $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
        $freeGB = [math]::Round($ci.AvailablePhysicalMemory / 1GB, 2)
    }
    try {
        $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | Select-Object -First 1
        if ($pf) { $pageMB = [int]$pf.CurrentUsage }
    } catch {}

    $onBattery = $false
    $batteryPct = $null
    try {
        $bat = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
        if ($bat) {
            $onBattery = ($bat.BatteryStatus -notin @(2, 6, 7, 8))
            $batteryPct = $bat.EstimatedChargeRemaining
        }
    } catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
            $onBattery = ($ps.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Offline)
            $batteryPct = [math]::Round($ps.BatteryLifePercent * 100)
        } catch {}
    }

    $criticalReasons = @()
    $warnReasons = @()

    if ($gpuTemp -ge [int]$safety.max_gpu_temp_c) {
        $criticalReasons += "GPU TEMP ${gpuTemp}C >= $($safety.max_gpu_temp_c)C"
    }
    if ($freeGB -le [double]$safety.critical_free_ram_gb) {
        $criticalReasons += "CRITICAL RAM ${freeGB}GB <= $($safety.critical_free_ram_gb)GB"
    } elseif ($freeGB -lt [double]$safety.min_free_ram_gb) {
        $warnReasons += "Low RAM (${freeGB}GB)"
    }
    if ($pageMB -ge [int]$safety.max_pagefile_used_mb) {
        $criticalReasons += "SWAP THRASH ${pageMB}MB >= $($safety.max_pagefile_used_mb)MB"
    }
    if ($safety.require_ac_power -and $onBattery) {
        $warnReasons += "On Battery (${batteryPct}%)"
    }

    $line = ("[{0}] GPU: {1}C {2}W ({3}%) | VRAM: {4}/{5} MiB | RAM Free: {6} GB | Page: {7} MB" -f `
        $now, $gpuTemp, $gpuW, $gpuUtil, $vramUsed, $vramTotal, $freeGB, $pageMB)

    if ($criticalReasons.Count -gt 0) {
        Write-Host "$line  [CRITICAL: $($criticalReasons -join '; ')]" -ForegroundColor Red
        [console]::Beep(1000, 300)
        if ($safety.auto_unload_on_critical) {
            Stop-AllLoadedModels
        }
    } elseif ($warnReasons.Count -gt 0) {
        Write-Host "$line  [WARN: $($warnReasons -join '; ')]" -ForegroundColor Yellow
    } else {
        Write-Host "$line  [OK]" -ForegroundColor Green
    }

    Start-Sleep -Seconds $IntervalSec
}
