param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "local_agent_config.json"),
    [switch]$PersistEnv,
    [switch]$CreateProfileModel,
    [switch]$ServerOnly,
    [switch]$CheckOnly,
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
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd) {
        $ollamaExe = $cmd.Source
    } else {
        throw "Ollama not found at $ollamaExe or on PATH."
    }
}

function Get-OptionalConfigValue {
    param($Obj, [string]$Name, $Default)
    if ($Obj -and $Obj.PSObject.Properties[$Name] -and $null -ne $Obj.$Name) {
        return $Obj.$Name
    }
    return $Default
}

function Parse-FirstInt {
    param([string]$Text, [int]$Default = -1)
    if ($Text -and ($Text -match '(-?\d+)')) {
        return [int]$Matches[1]
    }
    return $Default
}

function Get-OllamaLoadedVramMiB {
    param([string]$OllamaUrl)
    try {
        $ps = Invoke-RestMethod -Uri "$OllamaUrl/api/ps" -Method Get -TimeoutSec 2
        if ($ps -and $ps.models) {
            $bytes = 0L
            foreach ($m in $ps.models) {
                if ($m.PSObject.Properties["size_vram"] -and $m.size_vram -gt 0) {
                    $bytes += [int64]$m.size_vram
                }
            }
            if ($bytes -gt 0) {
                return [int][math]::Ceiling($bytes / 1MB)
            }
        }
    } catch {}
    return 0
}

function Get-WindowsGpuProcessMemMap {
    $map = @{}
    try {
        $samples = (Get-Counter '\GPU Process Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples
        foreach ($s in $samples) {
            if ($s.InstanceName -match 'pid_(\d+)_' -and $s.CookedValue -gt 0) {
                $pId = [int]$Matches[1]
                $mib = [int][math]::Round($s.CookedValue / 1MB)
                if ($map.ContainsKey($pId)) { $map[$pId] += $mib } else { $map[$pId] = $mib }
            }
        }
    } catch {}
    return $map
}

function Get-NvidiaGpuSnapshot {
    param([string]$OllamaUrl = "")
    $nvsmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $nvsmi) { return $null }

    try {
        $rawXml = & nvidia-smi -q -x 2>$null
        if (-not $rawXml) { return $null }
        [xml]$doc = $rawXml
        $gpus = @($doc.nvidia_smi_log.gpu)
        if ($gpus.Count -eq 0 -or $null -eq $gpus[0]) { return $null }

        # Pick the GPU with the largest total framebuffer memory
        $gpu = $gpus | Sort-Object { Parse-FirstInt $_.fb_memory_usage.total 0 } -Descending | Select-Object -First 1

        $tempC     = Parse-FirstInt $gpu.temperature.gpu_temp -1
        $vramTotal = Parse-FirstInt $gpu.fb_memory_usage.total 0
        $vramUsed  = Parse-FirstInt $gpu.fb_memory_usage.used 0
        $vramFree  = Parse-FirstInt $gpu.fb_memory_usage.free 0

        $ollamaPids = @{}
        foreach ($op in (Get-Process -Name "ollama*","ollama app" -ErrorAction SilentlyContinue)) {
            $ollamaPids[$op.Id] = $true
        }

        $smiOllamaVramMiB   = 0
        $ollamaGpuProcCount = 0
        $otherApps          = @()

        if ($gpu.processes -and $gpu.processes.process_info) {
            foreach ($p in @($gpu.processes.process_info)) {
                if (-not $p) { continue }
                $procId    = Parse-FirstInt $p.pid 0
                $procType  = [string]$p.type
                $rawName   = [string]$p.process_name
                $usedRaw   = [string]$p.used_memory
                $usedMiB   = Parse-FirstInt $usedRaw -1

                $friendlyName = if ($rawName -and $rawName -notmatch 'Insufficient Permissions') {
                    [System.IO.Path]::GetFileNameWithoutExtension($rawName)
                } else {
                    "PID-$procId"
                }
                if ($procId -gt 0) {
                    $winProc = Get-Process -Id $procId -ErrorAction SilentlyContinue
                    if ($winProc -and $winProc.ProcessName) {
                        $friendlyName = $winProc.ProcessName
                    }
                }

                $isOllama = ($ollamaPids.ContainsKey($procId)) -or ($friendlyName -match '^ollama') -or ($rawName -match '(?i)\\ollama\\|ollama')
                if ($isOllama) {
                    $ollamaGpuProcCount++
                    if ($usedMiB -gt 0) { $smiOllamaVramMiB += $usedMiB }
                } else {
                    $otherApps += [PSCustomObject]@{
                        App      = $friendlyName
                        PID      = $procId
                        Type     = if ($procType) { $procType } else { "?" }
                        VramMiB  = if ($usedMiB -ge 0) { $usedMiB } else { "N/A (WDDM)" }
                        SortKey  = if ($usedMiB -ge 0) { $usedMiB } else { -1 }
                    }
                }
            }
        }

        # On Windows WDDM, nvidia-smi often reports used_memory=N/A for CUDA processes.
        # Combine nvidia-smi with Ollama's /api/ps so a warm Ollama model doesn't false-block a re-run.
        $apiOllamaVramMiB = if ($OllamaUrl) { Get-OllamaLoadedVramMiB -OllamaUrl $OllamaUrl } else { 0 }
        $ollamaVramMiB = [math]::Max($smiOllamaVramMiB, $apiOllamaVramMiB)
        if ($ollamaGpuProcCount -gt 0 -and $otherApps.Count -eq 0 -and $smiOllamaVramMiB -eq 0) {
            # Only Ollama is running on the GPU, so all used framebuffer memory is Ollama (weights + CUDA context)
            $ollamaVramMiB = $vramUsed
        } elseif ($apiOllamaVramMiB -gt 0 -and $ollamaVramMiB -lt $vramUsed) {
            # Account for ~200 MiB CUDA context overhead above Ollama's reported size_vram
            $ollamaVramMiB = [math]::Min($vramUsed, ($apiOllamaVramMiB + 200))
        }
        if ($ollamaVramMiB -gt $vramUsed) { $ollamaVramMiB = $vramUsed }

        return [PSCustomObject]@{
            Name                 = [string]$gpu.product_name
            TempC                = $tempC
            VramTotalMiB         = $vramTotal
            VramUsedMiB          = $vramUsed
            VramFreeMiB          = $vramFree
            OllamaVramMiB        = $ollamaVramMiB
            EffectiveFreeVramMiB = ($vramFree + $ollamaVramMiB)
            OtherGpuApps         = @($otherApps | Sort-Object SortKey -Descending)
        }
    } catch {
        return $null
    }
}

function Test-OllamaModelInstalled {
    param([string[]]$InstalledNames, [string]$TargetName)
    if (-not $TargetName -or -not $InstalledNames) { return $false }
    $normalized = if ($TargetName -match ':') { $TargetName } else { "${TargetName}:latest" }
    foreach ($n in $InstalledNames) {
        if ($n -ieq $TargetName -or $n -ieq $normalized) {
            return $true
        }
    }
    return $false
}

$numGpu          = [int](Get-OptionalConfigValue $cfg.defaults "num_gpu" 0)
$numCtx          = [int](Get-OptionalConfigValue $cfg.defaults "num_ctx" 8192)
$requireGpu      = [bool](Get-OptionalConfigValue $safety "require_gpu" ($numGpu -gt 0))
$minFreeVramMiB  = [int](Get-OptionalConfigValue $safety "min_free_vram_mb" 0)
$minFreeRamGB    = [double](Get-OptionalConfigValue $safety "min_free_ram_gb" 2.5)
$maxPageMB       = [int](Get-OptionalConfigValue $safety "max_pagefile_used_mb" 6144)
$maxGpuTempC     = [int](Get-OptionalConfigValue $safety "max_gpu_temp_c" 85)
$minFreeDiskGB   = [double](Get-OptionalConfigValue $safety "min_free_disk_gb" 30)
$topProcsToShow  = [int](Get-OptionalConfigValue $safety "top_processes_to_show" 8)

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Native Local Agent Launcher (Resource-Gated Safety Checks)" -ForegroundColor Cyan
Write-Host (" Target: {0} (base: {1} | num_ctx={2} | num_gpu={3})" -f $cfg.profile_model_name, $cfg.model, $numCtx, $numGpu) -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$warnings    = @()
$hardBlocks  = @()
$vramBlocked = $false
$ramBlocked  = $false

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
    $onBattery = $false
    $batteryPct = $null
    $powerChecked = $false
    try {
        $bat = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
        if ($bat) {
            $powerChecked = $true
            $onBattery = ($bat.BatteryStatus -notin @(2, 6, 7, 8))
            $batteryPct = $bat.EstimatedChargeRemaining
        }
    } catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $ps = [System.Windows.Forms.SystemInformation]::PowerStatus
            $powerChecked = $true
            $onBattery = ($ps.PowerLineStatus -eq [System.Windows.Forms.PowerLineStatus]::Offline)
            $batteryPct = [math]::Round($ps.BatteryLifePercent * 100)
        } catch {}
    }

    if ($powerChecked -and $onBattery) {
        $warnings += "Laptop is running on BATTERY (${batteryPct}%). Plug in AC power for full GPU speed and battery health."
    } elseif ($powerChecked) {
        Write-Host "[OK] Power: Plugged in (AC)" -ForegroundColor Green
    } else {
        Write-Host "[OK] Power: AC / Desktop (no battery detected)" -ForegroundColor Green
    }
}

# 3. GPU availability, temperature & free VRAM check (config-driven)
$gpuSnap = Get-NvidiaGpuSnapshot -OllamaUrl $cfg.ollama_url
if (-not $gpuSnap) {
    if ($requireGpu -and $numGpu -gt 0) {
        $hardBlocks += "NVIDIA GPU / nvidia-smi not available, but local_agent_config.json requires GPU (num_gpu=$numGpu, require_gpu=true)."
    } else {
        $warnings += "nvidia-smi not detected; skipping GPU temperature and VRAM checks."
    }
} else {
    if ($gpuSnap.TempC -ge $maxGpuTempC) {
        $hardBlocks += "GPU temperature is already $($gpuSnap.TempC)C (limit: ${maxGpuTempC}C). Let laptop cool down before launching."
    } else {
        Write-Host "[OK] GPU Thermal: $($gpuSnap.TempC)C (limit: < ${maxGpuTempC}C)" -ForegroundColor Green
    }

    if ($numGpu -gt 0 -and $minFreeVramMiB -gt 0) {
        $vramNote = if ($gpuSnap.OllamaVramMiB -gt 0) { " (includes $($gpuSnap.OllamaVramMiB) MiB held by Ollama, freed on restart)" } else { "" }
        if ($gpuSnap.EffectiveFreeVramMiB -lt $minFreeVramMiB) {
            $vramBlocked = $true
            $shortBy = $minFreeVramMiB - $gpuSnap.EffectiveFreeVramMiB
            $hardBlocks += "Insufficient free VRAM: $($gpuSnap.EffectiveFreeVramMiB) MiB available / $($gpuSnap.VramTotalMiB) MiB total${vramNote} (need >= ${minFreeVramMiB} MiB; short by ${shortBy} MiB)."
        } else {
            Write-Host "[OK] VRAM: $($gpuSnap.EffectiveFreeVramMiB) MiB available / $($gpuSnap.VramTotalMiB) MiB total${vramNote} (required: >= ${minFreeVramMiB} MiB)" -ForegroundColor Green
        }
    } else {
        Write-Host "[OK] VRAM: $($gpuSnap.VramFreeMiB) MiB free / $($gpuSnap.VramTotalMiB) MiB total (no strict VRAM floor configured)" -ForegroundColor Green
    }
}

# 4. Free disk space check
$drive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
if ($drive -and $null -ne $drive.Free) {
    $freeDiskGB = [math]::Round($drive.Free / 1GB, 1)
    if ($freeDiskGB -lt $minFreeDiskGB) {
        $warnings += "Low disk space on C:: ${freeDiskGB} GB free (recommended >= ${minFreeDiskGB} GB)."
    } else {
        Write-Host "[OK] Disk C:: ${freeDiskGB} GB free (limit: >= ${minFreeDiskGB} GB)" -ForegroundColor Green
    }
}

# 5. Docker / WSL2 RAM & VRAM contention check
$dockerMB = 0
$dockerProcs = Get-Process -Name "Docker Desktop","com.docker.backend","vmmemWSL","vmmem" -ErrorAction SilentlyContinue
if ($dockerProcs) {
    $dockerMB = [math]::Round((($dockerProcs | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 0)
    if ($safety.warn_if_docker_running) {
        $warnings += "Docker/WSL2 is running (~${dockerMB} MB RAM). Close Docker Desktop if RAM or VRAM is tight."
    }
} elseif ($safety.warn_if_docker_running) {
    Write-Host "[OK] Docker/WSL2: Not running (full RAM & VRAM available)" -ForegroundColor Green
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

# 7. RAM & Pagefile availability check (config-driven hard gate)
$freeGB = 0.0
$totalGB = 0.0
$pageMB = $null
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $freeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
    $totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
} catch {
    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
    $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
    $freeGB  = [math]::Round($ci.AvailablePhysicalMemory / 1GB, 2)
    $totalGB = [math]::Round($ci.TotalPhysicalMemory / 1GB, 2)
}
try {
    $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | Select-Object -First 1
    $pageMB = if ($pf) { [int]$pf.CurrentUsage } else { 0 }
} catch {
    $pageMB = $null
}

$ollamaRamProcs = Get-Process -Name "ollama*","ollama app" -ErrorAction SilentlyContinue
$ollamaRamGB = if ($ollamaRamProcs) { [math]::Round((($ollamaRamProcs | Measure-Object WorkingSet64 -Sum).Sum / 1GB), 2) } else { 0 }
$effectiveFreeRamGB = [math]::Round($freeGB + $ollamaRamGB, 2)
$ramNote = if ($ollamaRamGB -ge 0.1) { " (includes ${ollamaRamGB} GB held by Ollama, freed on restart)" } else { "" }

if ($effectiveFreeRamGB -lt $minFreeRamGB) {
    $ramBlocked = $true
    $shortRamGB = [math]::Round($minFreeRamGB - $effectiveFreeRamGB, 2)
    $hardBlocks += "Insufficient free RAM: ${effectiveFreeRamGB} GB available / ${totalGB} GB usable${ramNote} (need >= ${minFreeRamGB} GB for '$($cfg.model)'; short by ${shortRamGB} GB)."
} else {
    Write-Host "[OK] RAM: ${effectiveFreeRamGB} GB available / ${totalGB} GB usable${ramNote} (required: >= ${minFreeRamGB} GB)" -ForegroundColor Green
}

if ($null -eq $pageMB) {
    Write-Host "[INFO] Pagefile: unavailable in current session (skipped)" -ForegroundColor DarkGray
} elseif ($pageMB -ge $maxPageMB) {
    $ramBlocked = $true
    $hardBlocks += "Windows pagefile usage is too high: ${pageMB} MB used (limit: < ${maxPageMB} MB). Risk of SSD swap thrashing."
} else {
    Write-Host "[OK] Pagefile: ${pageMB} MB used (limit: < ${maxPageMB} MB)" -ForegroundColor Green
}

# Enforce hard blocks — report offending apps and let the user close them manually (never auto-kill)
if ($hardBlocks.Count -gt 0) {
    Write-Host "`n[BLOCKED] Cannot launch local agent — available resources do not meet config requirements:" -ForegroundColor Red
    foreach ($b in $hardBlocks) { Write-Host "  - $b" -ForegroundColor Red }

    if ($vramBlocked -and $gpuSnap) {
        Write-Host "`nApplications currently using NVIDIA GPU VRAM:" -ForegroundColor Yellow
        if ($gpuSnap.OtherGpuApps.Count -gt 0) {
            if ($gpuSnap.OtherGpuApps | Where-Object { $_.VramMiB -eq "N/A (WDDM)" }) {
                $winGpuMem = Get-WindowsGpuProcessMemMap
                foreach ($a in $gpuSnap.OtherGpuApps) {
                    if ($a.VramMiB -eq "N/A (WDDM)" -and $winGpuMem.ContainsKey([int]$a.PID)) {
                        $a.VramMiB = $winGpuMem[[int]$a.PID]
                        $a.SortKey = $winGpuMem[[int]$a.PID]
                    }
                }
            }
            $gpuSnap.OtherGpuApps | Sort-Object SortKey -Descending | Select-Object App, PID, Type, VramMiB | Format-Table -AutoSize
        } else {
            Write-Host "  (No per-process GPU breakdown reported by nvidia-smi; VRAM is likely used by display/WDDM or GPU-accelerated apps such as browsers, IDEs, or games.)" -ForegroundColor Yellow
        }
    }

    if ($ramBlocked) {
        Write-Host "`nTop memory-heavy applications currently running:" -ForegroundColor Yellow
        Get-Process | Where-Object { $_.ProcessName -notmatch '^(ollama|Idle|System|Registry|Memory Compression)' -and $_.WorkingSet64 -gt 0 } | Group-Object ProcessName | ForEach-Object {
            [PSCustomObject]@{
                App       = $_.Name
                Instances = $_.Count
                MemoryMB  = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 1)
            }
        } | Sort-Object MemoryMB -Descending | Select-Object -First $topProcsToShow | Format-Table -AutoSize
        if ($dockerMB -gt 0) {
            Write-Host "  Note: Docker/WSL2 is currently holding ~${dockerMB} MB RAM." -ForegroundColor Yellow
        }
    }

    if (-not $Force) {
        Write-Host "Action required:" -ForegroundColor Cyan
        if ($vramBlocked -or $ramBlocked) {
            Write-Host "  The applications above are using resources required by '$($cfg.profile_model_name)'." -ForegroundColor Cyan
            Write-Host "  Please close one or more of them manually and re-run .\start_local_agent.ps1." -ForegroundColor Cyan
            Write-Host "  (This script will NOT close your applications automatically.)" -ForegroundColor DarkGray
        } else {
            Write-Host "  Resolve the safety check(s) listed above and re-run .\start_local_agent.ps1." -ForegroundColor Cyan
        }
        exit 1
    }
    Write-Host "Continuing anyway due to -Force." -ForegroundColor Yellow
}

# Surface non-blocking warnings (battery, dirty git, low disk, Docker when RAM/VRAM are still ok)
if ($warnings.Count -gt 0) {
    Write-Host "`n[SAFETY WARNINGS]" -ForegroundColor Yellow
    foreach ($w in $warnings) { Write-Host "  - $w" -ForegroundColor Yellow }

    if (-not $Force -and -not $CheckOnly) {
        $ans = Read-Host "Continue launching anyway? (y/N)"
        if ($ans -notin @("y", "Y", "yes", "YES")) {
            Write-Host "Aborted by user." -ForegroundColor Red
            exit 1
        }
    }
}

if ($CheckOnly) {
    Write-Host "`n[OK] Resource gate passed for '$($cfg.profile_model_name)' (CheckOnly mode — server/agent not started)." -ForegroundColor Green
    exit 0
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

# Ensure Ollama is available on PATH in the current PowerShell session
$ollamaDir = Split-Path -Parent $ollamaExe
if ($env:PATH -notlike "*$ollamaDir*") {
    $env:PATH += ";$ollamaDir"
}

# Verify installed models via /api/tags
$installedModels = @()
try {
    $tagsResp = Invoke-RestMethod -Uri "$($cfg.ollama_url)/api/tags" -TimeoutSec 5
    if ($tagsResp -and $tagsResp.models) {
        $installedModels = @($tagsResp.models | ForEach-Object { $_.name })
    }
} catch {
    Write-Host "[WARN] Could not query installed models from $($cfg.ollama_url)/api/tags." -ForegroundColor Yellow
}

$baseInstalled = Test-OllamaModelInstalled -InstalledNames $installedModels -TargetName $cfg.model

# Optionally create profile model with num_ctx, num_gpu, sampler params, num_predict, and system_prompt baked in
if ($CreateProfileModel) {
    if (-not $baseInstalled) {
        Write-Host "`n[BLOCKED] Base model '$($cfg.model)' is not pulled locally yet." -ForegroundColor Red
        Write-Host "  Run first: ollama pull $($cfg.model)" -ForegroundColor Cyan
        Write-Host "  Then run : .\start_local_agent.ps1 -CreateProfileModel" -ForegroundColor Cyan
        exit 1
    }

    $modelfilePath = Join-Path $PSScriptRoot "Modelfile.local_agent"
    $lines = @("FROM $($cfg.model)", "PARAMETER num_ctx $numCtx")
    if ($numGpu -gt 0) { $lines += "PARAMETER num_gpu $numGpu" }
    $lines += "PARAMETER temperature $($cfg.defaults.temperature)"
    if ($cfg.defaults.PSObject.Properties["top_p"])          { $lines += "PARAMETER top_p $($cfg.defaults.top_p)" }
    if ($cfg.defaults.PSObject.Properties["top_k"])          { $lines += "PARAMETER top_k $($cfg.defaults.top_k)" }
    if ($cfg.defaults.PSObject.Properties["repeat_penalty"]) { $lines += "PARAMETER repeat_penalty $($cfg.defaults.repeat_penalty)" }
    $lines += "PARAMETER num_predict $($cfg.defaults.num_predict)"
    if ($cfg.defaults.system_prompt) {
        $lines += "SYSTEM `"`"`"`r`n$($cfg.defaults.system_prompt)`r`n`"`"`""
    }
    Set-Content -Path $modelfilePath -Value ($lines -join "`r`n") -Encoding UTF8
    Write-Host "`nCreating configured profile model '$($cfg.profile_model_name)' (num_ctx=$numCtx, num_gpu=$numGpu, temp=$($cfg.defaults.temperature), num_predict=$($cfg.defaults.num_predict))..." -ForegroundColor Cyan
    & $ollamaExe create $cfg.profile_model_name -f $modelfilePath
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to create profile model '$($cfg.profile_model_name)'."
    }
    Write-Host "Profile model '$($cfg.profile_model_name)' created." -ForegroundColor Green

    # Refresh installed model list
    try {
        $tagsResp = Invoke-RestMethod -Uri "$($cfg.ollama_url)/api/tags" -TimeoutSec 5
        if ($tagsResp -and $tagsResp.models) {
            $installedModels = @($tagsResp.models | ForEach-Object { $_.name })
        }
    } catch {}
}

$profileInstalled = Test-OllamaModelInstalled -InstalledNames $installedModels -TargetName $cfg.profile_model_name

Write-Host "`nActive guardrails: min_vram=${minFreeVramMiB}MiB | max_gpu_temp=${maxGpuTempC}C | min_ram=${minFreeRamGB}GB | crit_ram=$($safety.critical_free_ram_gb)GB | max_page=${maxPageMB}MB | max_turns=$($safety.max_agent_turns) | ctx_warn=$($safety.context_warn_pct)%" -ForegroundColor Cyan

if ($ServerOnly) {
    Write-Host "`n--- Quick Commands (ServerOnly mode) ---" -ForegroundColor Green
    Write-Host "  Run benchmark & get config   : .\benchmark_local_llm.ps1"
    Write-Host "  Launch agent (resource-gated): .\start_local_agent.ps1"
    Write-Host "  Live monitor (2nd terminal)  : .\watch_local_agent.ps1"
    Write-Host "  Check GPU/RAM split          : ollama ps ; nvidia-smi"
    Write-Host "  Free RAM/VRAM immediately    : ollama stop $($cfg.profile_model_name)"
    exit 0
}

if (-not $profileInstalled) {
    Write-Host "`n[BLOCKED] Profile model '$($cfg.profile_model_name)' is not installed yet; Ollama server is running." -ForegroundColor Red
    if (-not $baseInstalled) {
        Write-Host "  Step 1: ollama pull $($cfg.model)" -ForegroundColor Cyan
        Write-Host "  Step 2: .\start_local_agent.ps1 -CreateProfileModel" -ForegroundColor Cyan
    } else {
        Write-Host "  Run: .\start_local_agent.ps1 -CreateProfileModel" -ForegroundColor Cyan
    }
    exit 1
}

Write-Host "`n[LAUNCH] All resource checks passed. Starting local agent '$($cfg.profile_model_name)'..." -ForegroundColor Green
Write-Host "  Tip: Run .\watch_local_agent.ps1 in a 2nd terminal for live monitoring. Type /bye to exit.`n" -ForegroundColor DarkGray
& $ollamaExe run $cfg.profile_model_name
