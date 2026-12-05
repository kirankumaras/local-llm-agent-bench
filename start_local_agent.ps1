param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "local_agent_config.json"),
    [switch]$PersistEnv,
    [switch]$CreateProfileModel,
    [switch]$Force
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ConfigPath)) {
    throw "Config file not found: $ConfigPath"
}

$cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
$safety = $cfg.safety
$ollamaExe = "$env:LocalAppData\Programs\Ollama\ollama.exe"
if (-not (Test-Path $ollamaExe)) {
    throw "Ollama not found at $ollamaExe"
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Native Local Agent Launcher (Safety Guardrails Enabled)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$warnings = @()
$hardBlocks = @()

# 1. Localhost-only network binding check (no unauthenticated LAN exposure)
$ollamaHost = [string]$cfg.env.OLLAMA_HOST
if ($safety.require_localhost_only) {
    if ($ollamaHost -notmatch '^(127\.0\.0\.1|localhost)(:\d+)?$') {
        $hardBlocks += "OLLAMA_HOST='$ollamaHost' is not localhost! Set to 127.0.0.1:11434 or disable require_localhost_only."
    } else {
        Write-Host "[OK] Network bind: $ollamaHost (localhost-only)" -ForegroundColor Green
    }
}

# 2. AC power check (laptop throttling / battery protection)
if ($safety.require_ac_power) {
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($bat -and $bat.BatteryStatus -ne 2 -and $bat.BatteryStatus -ne 6 -and $bat.BatteryStatus -ne 7 -and $bat.BatteryStatus -ne 8) {
        $warnings += "Laptop is running on BATTERY ($($bat.EstimatedChargeRemaining)%). Plug in AC power for full GPU speed and battery health."
    } else {
        Write-Host "[OK] Power: Plugged in (AC)" -ForegroundColor Green
    }
}

# 3. GPU temperature check
$gpuLine = & nvidia-smi --query-gpu=temperature.gpu,memory.used,memory.total,power.draw --format=csv,noheader,nounits 2>$null
if ($gpuLine) {
    $g = $gpuLine.Split(",") | ForEach-Object { $_.Trim() }
    $gpuTemp = [int]$g[0]
    $vramUsed = [int]$g[1]
    $vramTotal = [int]$g[2]
    if ($gpuTemp -ge [int]$safety.max_gpu_temp_c) {
        $hardBlocks += "GPU temperature is already ${gpuTemp}C (limit: $($safety.max_gpu_temp_c)C). Let laptop cool down before launching."
    } else {
        Write-Host "[OK] GPU: ${gpuTemp}C | VRAM: ${vramUsed}/${vramTotal} MiB (thermal limit: $($safety.max_gpu_temp_c)C)" -ForegroundColor Green
    }
}

# 4. Free disk space check
$drive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
if ($drive) {
    $freeDiskGB = [math]::Round($drive.Free / 1GB, 1)
    if ($freeDiskGB -lt [double]$safety.min_free_disk_gb) {
        $warnings += "Low disk space on C:: ${freeDiskGB} GB free (recommended >= $($safety.min_free_disk_gb) GB)."
    } else {
        Write-Host "[OK] Disk C:: ${freeDiskGB} GB free (limit: >= $($safety.min_free_disk_gb) GB)" -ForegroundColor Green
    }
}

# 5. Docker / WSL2 RAM & VRAM contention check
if ($safety.warn_if_docker_running) {
    $dockerProcs = Get-Process -Name "Docker Desktop","com.docker.backend","vmmemWSL","vmmem" -ErrorAction SilentlyContinue
    if ($dockerProcs) {
        $dockerMB = [math]::Round((($dockerProcs | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 0)
        $warnings += "Docker/WSL2 is running (~${dockerMB} MB RAM). Stop Docker before running local LLM inference to prevent RAM/VRAM contention."
    } else {
        Write-Host "[OK] Docker/WSL2: Not running (full RAM & VRAM available)" -ForegroundColor Green
    }
}

# 6. Git clean checkpoint check
if ($safety.warn_if_git_dirty -and (Test-Path (Join-Path $PSScriptRoot ".git"))) {
    $gitStatus = & git -C $PSScriptRoot status --porcelain 2>$null
    if ($gitStatus) {
        $warnings += "Git working tree has uncommitted changes. Commit or branch before letting a local agent edit files."
    } else {
        Write-Host "[OK] Git checkpoint: Clean working tree" -ForegroundColor Green
    }
}

# 7. RAM & Pagefile pre-flight check
$os = Get-CimInstance Win32_OperatingSystem
$pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Select-Object -First 1
$freeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
$totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
$pageMB  = if ($pf) { [int]$pf.CurrentUsage } else { 0 }
$minFree = [double]$safety.min_free_ram_gb

if ($freeGB -lt $minFree) {
    $warnings += "Free RAM is ${freeGB} GB / ${totalGB} GB (recommended >= ${minFree} GB for $($cfg.model))."
} else {
    Write-Host "[OK] RAM: ${freeGB} GB free / ${totalGB} GB usable" -ForegroundColor Green
}

if ($pageMB -ge [int]$safety.max_pagefile_used_mb) {
    $warnings += "Windows pagefile usage is high (${pageMB} MB >= $($safety.max_pagefile_used_mb) MB limit). Risk of SSD swap thrashing."
} else {
    Write-Host "[OK] Pagefile: ${pageMB} MB used (limit: < $($safety.max_pagefile_used_mb) MB)" -ForegroundColor Green
}

# Enforce hard blocks
if ($hardBlocks.Count -gt 0) {
    Write-Host "`n[BLOCKED] Safety guardrails prevented launch:" -ForegroundColor Red
    foreach ($b in $hardBlocks) { Write-Host "  - $b" -ForegroundColor Red }
    if (-not $Force) { exit 1 }
    Write-Host "Continuing anyway due to -Force." -ForegroundColor Yellow
}

# Surface warnings & heavy-app list
if ($warnings.Count -gt 0) {
    Write-Host "`n[SAFETY WARNINGS]" -ForegroundColor Yellow
    foreach ($w in $warnings) { Write-Host "  - $w" -ForegroundColor Yellow }

    if ($freeGB -lt $minFree -or $pageMB -ge [int]$safety.max_pagefile_used_mb) {
        Write-Host "`nTop memory-heavy apps currently running:" -ForegroundColor Yellow
        Get-Process | Group-Object ProcessName | ForEach-Object {
            [PSCustomObject]@{
                App       = $_.Name
                Instances = $_.Count
                MemoryMB  = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 1)
            }
        } | Sort-Object MemoryMB -Descending | Select-Object -First $safety.top_processes_to_show | Format-Table -AutoSize
    }

    if (-not $Force) {
        $ans = Read-Host "Continue launching Ollama anyway? (y/N)"
        if ($ans -notin @("y", "Y", "yes", "YES")) {
            Write-Host "Aborted by user." -ForegroundColor Red
            exit 1
        }
    }
}

# Apply configured Ollama environment variables
Write-Host "`nApplying Ollama environment settings:" -ForegroundColor Cyan
foreach ($prop in $cfg.env.PSObject.Properties) {
    [Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value, "Process")
    if ($PersistEnv) {
        [Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value, "User")
    }
    Write-Host ("  {0} = {1}" -f $prop.Name, $prop.Value) -ForegroundColor Green
}

# Restart Ollama server so it strictly inherits these env vars
Write-Host "`nRestarting Ollama server with configured safety & env settings..." -ForegroundColor Cyan
Get-Process -Name "ollama*","ollama app" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
Start-Process -FilePath $ollamaExe -ArgumentList "serve" -WorkingDirectory $env:USERPROFILE -WindowStyle Hidden

$ready = $false
for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Seconds 1
    try {
        $ver = Invoke-RestMethod -Uri "$($cfg.ollama_url)/api/version" -TimeoutSec 2
        Write-Host "Ollama server ready (version $($ver.version)) at $($cfg.ollama_url)" -ForegroundColor Green
        $ready = $true
        break
    } catch {}
}
if (-not $ready) {
    throw "Ollama server did not respond at $($cfg.ollama_url) within 25 seconds."
}

# Optionally create profile model with num_ctx, num_gpu, sampler params, num_predict, and system_prompt baked in
if ($CreateProfileModel) {
    $modelfilePath = Join-Path $PSScriptRoot "Modelfile.local_agent"
    $lines = @("FROM $($cfg.model)", "PARAMETER num_ctx $($cfg.defaults.num_ctx)")
    if ($cfg.defaults.num_gpu -and [int]$cfg.defaults.num_gpu -gt 0) { $lines += "PARAMETER num_gpu $($cfg.defaults.num_gpu)" }
    $lines += "PARAMETER temperature $($cfg.defaults.temperature)"
    if ($cfg.defaults.PSObject.Properties["top_p"])          { $lines += "PARAMETER top_p $($cfg.defaults.top_p)" }
    if ($cfg.defaults.PSObject.Properties["top_k"])          { $lines += "PARAMETER top_k $($cfg.defaults.top_k)" }
    if ($cfg.defaults.PSObject.Properties["repeat_penalty"]) { $lines += "PARAMETER repeat_penalty $($cfg.defaults.repeat_penalty)" }
    $lines += "PARAMETER num_predict $($cfg.defaults.num_predict)"
    if ($cfg.defaults.system_prompt) {
        $lines += "SYSTEM `"`"`"`r`n$($cfg.defaults.system_prompt)`r`n`"`"`""
    }
    Set-Content -Path $modelfilePath -Value ($lines -join "`r`n") -Encoding UTF8
    Write-Host "`nCreating configured profile model '$($cfg.profile_model_name)' (num_ctx=$($cfg.defaults.num_ctx), num_gpu=$($cfg.defaults.num_gpu), temp=$($cfg.defaults.temperature), num_predict=$($cfg.defaults.num_predict))..." -ForegroundColor Cyan
    & $ollamaExe create $cfg.profile_model_name -f $modelfilePath
    Write-Host "Profile model ready! Run anytime with: ollama run $($cfg.profile_model_name)" -ForegroundColor Green
}

# Ensure Ollama is available on PATH in the current PowerShell session
$ollamaDir = Split-Path -Parent $ollamaExe
if ($env:PATH -notlike "*$ollamaDir*") {
    $env:PATH += ";$ollamaDir"
}

Write-Host "`nActive guardrails: max_gpu_temp=$($safety.max_gpu_temp_c)C | min_ram=$($safety.min_free_ram_gb)GB | crit_ram=$($safety.critical_free_ram_gb)GB | max_page=$($safety.max_pagefile_used_mb)MB | max_turns=$($safety.max_agent_turns) | ctx_warn=$($safety.context_warn_pct)%" -ForegroundColor Cyan
Write-Host "`n--- Quick Commands ---" -ForegroundColor Green
Write-Host "  Start agent (this terminal)  : ollama run $($cfg.profile_model_name)"
Write-Host "  Live monitor (2nd terminal)  : .\watch_local_agent.ps1"
Write-Host "  Check GPU/RAM split          : ollama ps ; nvidia-smi"
Write-Host "  Free RAM/VRAM immediately    : ollama stop $($cfg.profile_model_name)"
