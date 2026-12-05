param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "local_agent_config.json"),
    [string]$Model = "",
    [string[]]$Models = @(),
    [string]$OllamaUrl = "",
    [int[]]$ContextSizes = @(),
    [double]$Temperature = -1,
    [int]$MaxPredictTokens = -1,
    [int]$SwePredictTokens = -1,
    [int]$NumGpu = -1,
    [int]$NumGpuHighCtx = -1,
    [int]$TimeoutSec = -1,
    [switch]$CompareOnly,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"

# Load defaults & safety settings from local_agent_config.json
$cfg = $null
if (Test-Path $ConfigPath) {
    $cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
}
$safety = if ($cfg -and $cfg.safety) { $cfg.safety } else { $null }

$PrimaryConfigModel = if ($cfg -and $cfg.model) { [string]$cfg.model } else { "qwen3:8b" }
if (-not $OllamaUrl)           { $OllamaUrl        = if ($cfg) { $cfg.ollama_url } else { "http://127.0.0.1:11434" } }
if ($ContextSizes.Count -eq 0) { $ContextSizes     = if ($cfg) { @($cfg.benchmark.context_sizes) } else { @(4096, 8192, 16384) } }
if ($Temperature -lt 0)        { $Temperature      = if ($cfg) { [double]$cfg.defaults.temperature } else { 0.6 } }
if ($MaxPredictTokens -lt 0)   { $MaxPredictTokens = if ($cfg) { [int]$cfg.benchmark.max_predict_tokens } else { 1024 } }
if ($TimeoutSec -lt 0)         { $TimeoutSec       = if ($cfg) { [int]$cfg.benchmark.timeout_sec } else { 600 } }
if ($SwePredictTokens -lt 0)   { $SwePredictTokens = if ($cfg -and $cfg.benchmark.swe_predict_tokens) { [int]$cfg.benchmark.swe_predict_tokens } else { 3072 } }
$DefaultNumCtx     = if ($cfg) { [int]$cfg.defaults.num_ctx } else { 8192 }
$SystemPrompt      = if ($cfg -and $cfg.defaults.system_prompt) { [string]$cfg.defaults.system_prompt } else { "" }
$TopP              = if ($cfg -and $cfg.defaults.PSObject.Properties["top_p"]) { [double]$cfg.defaults.top_p } else { 0.95 }
$TopK              = if ($cfg -and $cfg.defaults.PSObject.Properties["top_k"]) { [int]$cfg.defaults.top_k } else { 20 }
$RepeatPenalty     = if ($cfg -and $cfg.defaults.PSObject.Properties["repeat_penalty"]) { [double]$cfg.defaults.repeat_penalty } else { 1.1 }

$ExplicitNumGpu        = ($NumGpu -ge 0)
$ExplicitNumGpuHighCtx = ($NumGpuHighCtx -ge 0)
$DefaultNumGpu         = if ($ExplicitNumGpu) { $NumGpu } elseif ($cfg -and $cfg.defaults.num_gpu) { [int]$cfg.defaults.num_gpu } else { 0 }
$DefaultNumGpuHighCtx  = if ($ExplicitNumGpuHighCtx) { $NumGpuHighCtx } elseif ($cfg -and $cfg.benchmark.num_gpu_high_ctx) { [int]$cfg.benchmark.num_gpu_high_ctx } else { 0 }

# Resolve candidate model list
if ($Models.Count -eq 0) {
    if ($Model) {
        $Models = @($Model)
    } elseif ($cfg -and $cfg.benchmark -and $cfg.benchmark.PSObject.Properties["models"] -and $cfg.benchmark.models.Count -gt 0) {
        $Models = @($cfg.benchmark.models | ForEach-Object { [string]$_ })
    } else {
        $Models = @($PrimaryConfigModel)
    }
}

# Configurable safety thresholds
$MinFreeVramMiB    = if ($safety -and $safety.PSObject.Properties["min_free_vram_mb"]) { [int]$safety.min_free_vram_mb } else { 0 }
$MinFreeRamGB      = if ($safety) { [double]$safety.min_free_ram_gb } else { 2.5 }
$CritFreeRamGB     = if ($safety) { [double]$safety.critical_free_ram_gb } else { 1.5 }
$MaxPageMB         = if ($safety) { [int]$safety.max_pagefile_used_mb } else { 6144 }
$MaxGpuTempC       = if ($safety) { [int]$safety.max_gpu_temp_c } else { 85 }
$MinFreeDiskGB     = if ($safety) { [double]$safety.min_free_disk_gb } else { 30 }
$CtxWarnPct        = if ($safety) { [int]$safety.context_warn_pct } else { 80 }
$TopProcsCount     = if ($safety) { [int]$safety.top_processes_to_show } else { 8 }
$AutoUnloadCrit    = if ($safety) { [bool]$safety.auto_unload_on_critical } else { $true }
$ReqLocalhost      = if ($safety) { [bool]$safety.require_localhost_only } else { $true }
$ReqAcPower        = if ($safety) { [bool]$safety.require_ac_power } else { $true }
$WarnDocker        = if ($safety) { [bool]$safety.warn_if_docker_running } else { $true }

function Get-GpuStats {
    try {
        $line = & nvidia-smi --query-gpu=memory.used,memory.total,temperature.gpu,power.draw,utilization.gpu,memory.free --format=csv,noheader,nounits 2>$null
        if (-not $line) { return $null }
        $firstLine = ($line -split "`r?`n" | Select-Object -First 1)
        $parts = $firstLine.Split(",") | ForEach-Object { $_.Trim() }
        return [PSCustomObject]@{
            VramUsedMiB  = [int]$parts[0]
            VramTotalMiB = [int]$parts[1]
            TempC        = [int]$parts[2]
            PowerW       = [double]$parts[3]
            GpuUtilPct   = [int]$parts[4]
            VramFreeMiB  = if ($parts.Count -ge 6) { [int]$parts[5] } else { ([int]$parts[1] - [int]$parts[0]) }
        }
    } catch {
        return $null
    }
}

function Get-RamStats {
    $totalGB = 0.0; $freeGB = 0.0; $pageUsedMB = 0; $pagePeakMB = 0
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        $freeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
    } catch {
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction SilentlyContinue
        $ci = New-Object Microsoft.VisualBasic.Devices.ComputerInfo
        $totalGB = [math]::Round($ci.TotalPhysicalMemory / 1GB, 2)
        $freeGB  = [math]::Round($ci.AvailablePhysicalMemory / 1GB, 2)
    }
    try {
        $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction Stop | Select-Object -First 1
        if ($pf) {
            $pageUsedMB = [int]$pf.CurrentUsage
            $pagePeakMB = [int]$pf.PeakUsage
        }
    } catch {}
    return [PSCustomObject]@{
        TotalGB    = $totalGB
        FreeGB     = $freeGB
        UsedGB     = [math]::Round(($totalGB - $freeGB), 2)
        PageUsedMB = $pageUsedMB
        PagePeakMB = $pagePeakMB
    }
}

function Get-InstalledOllamaModels {
    try {
        $resp = Invoke-RestMethod -Uri "$OllamaUrl/api/tags" -Method Get -TimeoutSec 5
        if ($resp -and $resp.models) {
            return @($resp.models | ForEach-Object { [string]$_.name })
        }
    } catch {}
    return @()
}

function Test-ModelInstalled {
    param([string[]]$InstalledNames, [string]$TargetName)
    if (-not $TargetName -or -not $InstalledNames) { return $false }
    $normalized = if ($TargetName -match ':') { $TargetName } else { "${TargetName}:latest" }
    foreach ($n in $InstalledNames) {
        if ($n -ieq $TargetName -or $n -ieq $normalized) { return $true }
    }
    return $false
}

function Get-OllamaPs {
    param([string]$TargetModel)
    try {
        $resp = Invoke-RestMethod -Uri "$OllamaUrl/api/ps" -Method Get -TimeoutSec 10
        $m = $resp.models | Where-Object { $_.name -like "$TargetModel*" } | Select-Object -First 1
        if (-not $m) { return $null }
        $sizeGB = [math]::Round($m.size / 1GB, 2)
        $vramGB = [math]::Round($m.size_vram / 1GB, 2)
        $cpuGB  = [math]::Round(($m.size - $m.size_vram) / 1GB, 2)
        $gpuPct = if ($m.size -gt 0) { [math]::Round(($m.size_vram / $m.size) * 100, 1) } else { 0 }
        return [PSCustomObject]@{
            SizeGB = $sizeGB
            VramGB = $vramGB
            CpuGB  = $cpuGB
            GpuPct = $gpuPct
            CtxLen = $m.context_length
        }
    } catch {
        return $null
    }
}

function Invoke-OllamaApi {
    param(
        [string]$Endpoint,
        [hashtable]$Body
    )
    $json = $Body | ConvertTo-Json -Depth 12 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    return Invoke-RestMethod -Uri "$OllamaUrl$Endpoint" -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec $TimeoutSec
}

function Unload-Model {
    param([string]$TargetModel)
    try {
        Invoke-OllamaApi -Endpoint "/api/generate" -Body @{
            model      = $TargetModel
            keep_alive = 0
        } | Out-Null
        Start-Sleep -Seconds 2
    } catch {}
}

function Test-SafetyPostStep {
    param($Gpu, $Ram, [int]$PromptTokens, [int]$NumCtx)
    $alerts = @()
    $shouldAbort = $false

    if ($Gpu -and $Gpu.TempC -ge $MaxGpuTempC) {
        $alerts += "CRITICAL_THERMAL: GPU $($Gpu.TempC)C >= ${MaxGpuTempC}C"
        $shouldAbort = $true
    }
    if ($Ram -and $Ram.FreeGB -le $CritFreeRamGB) {
        $alerts += "CRITICAL_RAM: Free RAM $($Ram.FreeGB)GB <= ${CritFreeRamGB}GB"
        $shouldAbort = $true
    }
    if ($Ram -and $Ram.PageUsedMB -ge $MaxPageMB) {
        $alerts += "SWAP_ALERT: PageFile $($Ram.PageUsedMB)MB >= ${MaxPageMB}MB"
    }
    if ($NumCtx -gt 0 -and $PromptTokens -gt 0) {
        $pct = [math]::Round(($PromptTokens / $NumCtx) * 100, 1)
        if ($pct -ge $CtxWarnPct) {
            $alerts += "CTX_TRUNCATION_RISK: Prompt used ${pct}% of num_ctx=$NumCtx (threshold: ${CtxWarnPct}%)"
        }
    }
    return [PSCustomObject]@{ Alerts = $alerts; ShouldAbort = $shouldAbort }
}

function New-RealisticCodeContext {
    param([int]$RepeatModules = 12)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# Repository snapshot for architecture & concurrency audit")
    for ($i = 1; $i -le $RepeatModules; $i++) {
        [void]$sb.AppendLine(@"
class WorkerPoolShard_${i}:
    def __init__(self, max_inflight: int = 32, timeout_s: float = 5.0):
        self.max_inflight = max_inflight
        self.timeout_s = timeout_s
        self.inflight = 0
        self.cache = {}
        self.stats = {"hits": 0, "misses": 0, "errors": 0}

    def fetch_or_compute(self, key: str, compute_fn):
        if key in self.cache:
            self.stats["hits"] += 1
            return self.cache[key]
        if self.inflight >= self.max_inflight:
            self.stats["errors"] += 1
            raise RuntimeError(f"Shard $i overloaded: {self.inflight}")
        self.inflight += 1
        try:
            val = compute_fn(key)
            self.cache[key] = val
            self.stats["misses"] += 1
            return val
        finally:
            self.inflight -= 1
"@)
    }
    return $sb.ToString()
}

function Get-ModelNameFromReportFile {
    param([string]$FilePath, $Entries)
    if ($Entries) {
        $firstWithModel = @($Entries) | Where-Object { $_.PSObject.Properties["Model"] -and $_.Model } | Select-Object -First 1
        if ($firstWithModel) { return [string]$firstWithModel.Model }
    }
    $base = [System.IO.Path]::GetFileName($FilePath)
    $stem = $base -replace '^\d{8}_\d{6}_', '' -replace '_report\.json$', ''
    $lastUnderscore = $stem.LastIndexOf('_')
    if ($lastUnderscore -gt 0) {
        return ($stem.Substring(0, $lastUnderscore) + ":" + $stem.Substring($lastUnderscore + 1))
    }
    return $stem
}

function Find-LatestPriorReport {
    param([string]$ResultsDir, [string]$TargetModel)
    $safe = $TargetModel -replace "[:/\\]", "_"
    $pattern = "*_${safe}_report.json"
    return (Get-ChildItem -Path $ResultsDir -Filter $pattern -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
}

function Build-ModelComparisonRow {
    param(
        [string]$ModelName,
        [string]$SourceLabel,
        $Entries,
        [int]$UsedNumGpu = 0
    )
    $rows = @($Entries)
    $swe   = $rows | Where-Object { $_.Test -eq "SWE_Concurrency_Accuracy" } | Select-Object -First 1
    $arch  = $rows | Where-Object { $_.Test -eq "SystemDesign_Data_MLOps_Cloud" } | Select-Object -First 1
    $clar  = $rows | Where-Object { $_.Test -eq "Clarify_And_NoHallucinate" } | Select-Object -First 1
    $tool  = $rows | Where-Object { $_.Test -eq "Agent_Tool_Call" } | Select-Object -First 1
    $ctxs  = @($rows | Where-Object { $_.Test -eq "Context_Stress" } | Sort-Object NumCtx)

    $ctx4k  = $ctxs | Where-Object { $_.NumCtx -eq 4096 } | Select-Object -First 1
    $ctx8k  = $ctxs | Where-Object { $_.NumCtx -eq 8192 } | Select-Object -First 1
    $ctx16k = $ctxs | Where-Object { $_.NumCtx -eq 16384 } | Select-Object -First 1

    $defaultCtxRow = if ($ctx8k -and $ctx8k.Status -eq "OK") { $ctx8k } elseif ($swe -and $swe.Status -eq "OK") { $swe } else { ($ctxs | Where-Object { $_.Status -eq "OK" } | Select-Object -First 1) }

    $okCtxs = @($ctxs | Where-Object { $_.Status -eq "OK" -and (-not $_.PSObject.Properties["SafetyAlerts"] -or -not $_.SafetyAlerts) })
    $bestFullGpuCtx = $okCtxs | Where-Object { $_.GpuOffloadPct -ge 90 -and $_.RamFreeGB -ge $MinFreeRamGB } | Sort-Object NumCtx -Descending | Select-Object -First 1
    $bestSafeCtx = if ($bestFullGpuCtx) {
        $bestFullGpuCtx
    } else {
        $okCtxs | Where-Object { $_.RamFreeGB -ge $MinFreeRamGB } | Sort-Object NumCtx -Descending | Select-Object -First 1
    }
    if (-not $bestSafeCtx) {
        $bestSafeCtx = $okCtxs | Sort-Object NumCtx | Select-Object -First 1
    }

    $recNumCtx = if ($bestSafeCtx) { [int]$bestSafeCtx.NumCtx } else { $DefaultNumCtx }
    $recCtxRef = if ($bestSafeCtx) { $bestSafeCtx } elseif ($defaultCtxRow) { $defaultCtxRow } else { $swe }

    $vramVals = @($rows | Where-Object { $_.PSObject.Properties["VramMiB"] -and $_.VramMiB -gt 0 } | ForEach-Object { [int]$_.VramMiB })
    $ramVals  = @($rows | Where-Object { $_.PSObject.Properties["RamFreeGB"] -and $_.RamFreeGB -gt 0 } | ForEach-Object { [double]$_.RamFreeGB })
    $tempVals = @($rows | Where-Object { $_.PSObject.Properties["GpuTempC"] -and $_.GpuTempC -gt 0 } | ForEach-Object { [int]$_.GpuTempC })
    $pageVals = @($rows | Where-Object { $_.PSObject.Properties["PageUsedMB"] -and $_.PageUsedMB -ge 0 } | ForEach-Object { [int]$_.PageUsedMB })
    $alerts   = @($rows | Where-Object { $_.PSObject.Properties["SafetyAlerts"] -and $_.SafetyAlerts })

    $defaultTokSec = if ($swe -and $swe.GenTokSec -gt 0) { [double]$swe.GenTokSec } elseif ($defaultCtxRow -and $defaultCtxRow.GenTokSec -gt 0) { [double]$defaultCtxRow.GenTokSec } else { 0.0 }
    $defaultGpuPct = if ($defaultCtxRow -and $defaultCtxRow.GpuOffloadPct -ge 0) { [double]$defaultCtxRow.GpuOffloadPct } elseif ($swe -and $swe.GpuOffloadPct -ge 0) { [double]$swe.GpuOffloadPct } else { 0.0 }
    $recVramMiB    = if ($recCtxRef -and $recCtxRef.VramMiB -gt 0) { [int]$recCtxRef.VramMiB } elseif ($vramVals.Count -gt 0) { ($vramVals | Measure-Object -Maximum).Maximum } else { 0 }
    $recCpuGB      = if ($recCtxRef -and $recCtxRef.PSObject.Properties["OllamaCpuGB"] -and $recCtxRef.OllamaCpuGB -ge 0) { [double]$recCtxRef.OllamaCpuGB } elseif ($swe -and $swe.PSObject.Properties["OllamaCpuGB"] -and $swe.OllamaCpuGB -ge 0) { [double]$swe.OllamaCpuGB } else { 0.0 }
    $minRamFreeGB  = if ($ramVals.Count -gt 0) { [math]::Round(($ramVals | Measure-Object -Minimum).Minimum, 2) } else { 0.0 }
    $maxTempC      = if ($tempVals.Count -gt 0) { ($tempVals | Measure-Object -Maximum).Maximum } else { -1 }
    $maxPageMB     = if ($pageVals.Count -gt 0) { ($pageVals | Measure-Object -Maximum).Maximum } else { 0 }

    $toolPass = ($tool -and $tool.Status -like "OK*")
    $swePass  = ($swe -and $swe.Status -eq "OK")
    $clarStatus = if (-not $clar) { "N/A" } elseif ($clar.Status -like "PASS*") { "PASS" } elseif ($clar.Status -like "*CaughtFake=True*") { "PARTIAL" } else { "FAIL" }

    # Transparent 100-point composite score for agent suitability on this hardware
    $speedPts   = [math]::Min(35.0, [math]::Round(($defaultTokSec / 40.0) * 35.0, 1))
    $gpuPts     = [math]::Round(($defaultGpuPct / 100.0) * 25.0, 1)
    $toolPts    = if ($toolPass) { 20.0 } else { 0.0 }
    $stabPts    = if ($swePass -and $alerts.Count -eq 0 -and ($minRamFreeGB -eq 0 -or $minRamFreeGB -ge $CritFreeRamGB)) { 10.0 } elseif ($swePass) { 5.0 } else { 0.0 }
    $clarPts    = if ($clarStatus -eq "PASS") { 10.0 } elseif ($clarStatus -eq "PARTIAL") { 6.0 } elseif ($clarStatus -eq "N/A") { 4.0 } else { 0.0 }
    $totalScore = [math]::Round(($speedPts + $gpuPts + $toolPts + $stabPts + $clarPts), 1)

    return [PSCustomObject]@{
        Model             = $ModelName
        Source            = if ($SourceLabel -like "Prior*") { "Prior" } else { $SourceLabel }
        SourceDetail      = $SourceLabel
        Score             = $totalScore
        SweTokSec         = if ($swe) { $swe.GenTokSec } else { $null }
        Ctx4kTokSec       = if ($ctx4k) { $ctx4k.GenTokSec } else { $null }
        Ctx8kTokSec       = if ($ctx8k) { $ctx8k.GenTokSec } else { $null }
        Ctx16kTokSec      = if ($ctx16k) { $ctx16k.GenTokSec } else { $null }
        GpuOffloadPct     = $defaultGpuPct
        PeakVramMiB       = if ($vramVals.Count -gt 0) { ($vramVals | Measure-Object -Maximum).Maximum } else { 0 }
        RecCtxVramMiB     = $recVramMiB
        RecCtxCpuGB       = $recCpuGB
        MinRamFreeGB      = $minRamFreeGB
        MaxTempC          = $maxTempC
        MaxPageMB         = $maxPageMB
        ToolCall          = if (-not $tool) { "N/A" } elseif ($toolPass) { "PASS" } else { "FAIL" }
        Clarify           = $clarStatus
        SafetyAlerts      = $alerts.Count
        RecommendedNumCtx = $recNumCtx
        UsedNumGpu        = $UsedNumGpu
    }
}

function Invoke-ModelBenchmark {
    param(
        [string]$TargetModel,
        [int]$ModelNumGpu,
        [int]$ModelNumGpuHighCtx,
        [string]$Timestamp,
        [string]$OutDir
    )

    $safeModel = $TargetModel -replace "[:/\\]", "_"
    $results = @()
    $abortedBySafety = $false

    Write-Host "`n============================================================" -ForegroundColor Magenta
    Write-Host (" Benchmarking Model: {0} (num_gpu={1}, high-ctx={2})" -f `
        $TargetModel, $(if ($ModelNumGpu -gt 0) { $ModelNumGpu } else { "auto" }), $(if ($ModelNumGpuHighCtx -gt 0) { $ModelNumGpuHighCtx } else { "auto" })) -ForegroundColor Magenta
    Write-Host "============================================================" -ForegroundColor Magenta

    # ------------------------------------------------------------------
    # TEST 1: SWE Concurrency & Edge-Case Accuracy Test (at default num_ctx)
    # ------------------------------------------------------------------
    $swePrompt = @"
You are a senior staff software engineer. Review the Python class below used in a high-concurrency multi-threaded payment service.

```python
import threading, time

class IdempotentTransferService:
    def __init__(self, ledger_client, ttl_seconds=300):
        self.ledger = ledger_client
        self.ttl = ttl_seconds
        self.cache = {}  # key -> (timestamp, result)
        self.lock = threading.Lock()

    def transfer(self, idempotency_key: str, from_acct: str, to_acct: str, amount: float):
        now = time.time()
        with self.lock:
            if idempotency_key in self.cache:
                ts, res = self.cache[idempotency_key]
                if now - ts < self.ttl:
                    return res
        # External network call (can take 50ms - 10s, or raise TimeoutError)
        result = self.ledger.execute_transfer(from_acct, to_acct, amount)
        with self.lock:
            self.cache[idempotency_key] = (time.time(), result)
        return result
```

Tasks (be concise and precise):
1. List the top 5 concurrency, correctness, and scaling edge cases in this code (include duplicate in-flight execution, float money precision, clock jump, memory leak, timeout ambiguity).
2. Provide a corrected Python implementation handling in-flight deduplication cleanly without holding the global lock across the network call.
"@

    Write-Host "`n[1/5] Running SWE Concurrency & Edge-Case Accuracy Test (num_ctx=$DefaultNumCtx, temp=$Temperature)..." -ForegroundColor Yellow
    Unload-Model -TargetModel $TargetModel
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $sweOpts = @{
            num_ctx        = $DefaultNumCtx
            num_predict    = $SwePredictTokens
            temperature    = $Temperature
            top_p          = $TopP
            top_k          = $TopK
            repeat_penalty = $RepeatPenalty
        }
        if ($ModelNumGpu -gt 0) { $sweOpts.num_gpu = $ModelNumGpu }
        $sweBody = @{
            model      = $TargetModel
            prompt     = $swePrompt
            stream     = $false
            keep_alive = "5m"
            options    = $sweOpts
        }
        if ($SystemPrompt) { $sweBody.system = $SystemPrompt }
        $resp = Invoke-OllamaApi -Endpoint "/api/generate" -Body $sweBody
        $sw.Stop()
        $gpu = Get-GpuStats
        $ram = Get-RamStats
        $ops = Get-OllamaPs -TargetModel $TargetModel
        $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

        $loadS   = [math]::Round($resp.load_duration / 1e9, 2)
        $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
        $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
        $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
        $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

        $answerPath = Join-Path $OutDir "${Timestamp}_${safeModel}_swe_answer.md"
        $fullAnswer = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
            "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
        } else {
            $resp.response
        }
        Set-Content -Path $answerPath -Value $fullAnswer -Encoding UTF8

        $rec = [PSCustomObject]@{
            Model          = $TargetModel
            Test           = "SWE_Concurrency_Accuracy"
            NumCtx         = $DefaultNumCtx
            Status         = "OK"
            LoadSec        = $loadS
            PromptTokens   = $resp.prompt_eval_count
            PrefillSec     = $prefS
            PrefillTokSec  = $prefTps
            GenTokens      = $resp.eval_count
            GenSec         = $evalS
            GenTokSec      = $evalTps
            WallSec        = [math]::Round($sw.Elapsed.TotalSeconds, 2)
            VramMiB        = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
            GpuOffloadPct  = if ($ops) { $ops.GpuPct } else { -1 }
            OllamaSizeGB   = if ($ops) { $ops.SizeGB } else { -1 }
            OllamaVramGB   = if ($ops) { $ops.VramGB } else { -1 }
            OllamaCpuGB    = if ($ops) { $ops.CpuGB } else { -1 }
            RamFreeGB      = $ram.FreeGB
            PageUsedMB     = $ram.PageUsedMB
            GpuTempC       = if ($gpu) { $gpu.TempC } else { -1 }
            GpuPowerW      = if ($gpu) { $gpu.PowerW } else { -1 }
            SafetyAlerts   = ($chk.Alerts -join " | ")
            Note           = "Saved answer to $answerPath"
        }
        $results += $rec
        Write-Host ("  OK | Load: {0}s | Prefill: {1} tok ({2} tok/s, {3}s) | Gen: {4} tok ({5} tok/s, {6}s) | GPU: {7}% ({8} MiB, {9}C) | RAM Free: {10} GB | Page: {11} MB" -f `
            $loadS, $resp.prompt_eval_count, $prefTps, $prefS, $resp.eval_count, $evalTps, $evalS, $rec.GpuOffloadPct, $rec.VramMiB, $rec.GpuTempC, $ram.FreeGB, $ram.PageUsedMB) -ForegroundColor Green
        if ($chk.Alerts.Count -gt 0) { Write-Host "  [SAFETY ALERT] $($chk.Alerts -join ' | ')" -ForegroundColor Red }
        if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model -TargetModel $TargetModel }
    } catch {
        $sw.Stop()
        $results += [PSCustomObject]@{ Model = $TargetModel; Test = "SWE_Concurrency_Accuracy"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
        Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
    }

    # ------------------------------------------------------------------
    # TEST 2: System Design + Data Eng + MLOps + Docker/AWS Step-by-Step
    # ------------------------------------------------------------------
    if (-not $abortedBySafety) {
        $archPrompt = @"
Design a production-ready, cost-conscious architecture (constraints already decided: 500 events/sec average, 5k/sec peak, <150ms p99 online inference, AWS + Docker ECS Fargate, Python).
Cover concisely with concrete, non-hallucinated AWS services and step-by-step guidance:
1. Data Engineering: streaming ingestion, schema evolution, late-arriving data, and idempotent backfill strategy (partitioning/storage format).
2. ML Engineering & MLOps: avoiding training-serving skew, feature store/pipeline, model registry, canary rollout, and data/concept drift alerting.
3. Docker & AWS Cloud Setup: multi-stage Dockerfile hardening, ECS Fargate + ALB + SQS/Kinesis + S3 + least-privilege IAM + VPC/NAT cost pitfall.
4. Step-by-Step Rollout & Troubleshooting: 5 ordered deployment steps, each with a verification command and what to check if it fails.
"@
        Write-Host "`n[2/5] Running System Design + Data Eng + MLOps + Docker/AWS Test (num_ctx=$DefaultNumCtx)..." -ForegroundColor Yellow
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $archOpts = @{
                num_ctx        = $DefaultNumCtx
                num_predict    = $SwePredictTokens
                temperature    = $Temperature
                top_p          = $TopP
                top_k          = $TopK
                repeat_penalty = $RepeatPenalty
            }
            if ($ModelNumGpu -gt 0) { $archOpts.num_gpu = $ModelNumGpu }
            $archBody = @{
                model      = $TargetModel
                prompt     = $archPrompt
                stream     = $false
                keep_alive = "5m"
                options    = $archOpts
            }
            if ($SystemPrompt) { $archBody.system = $SystemPrompt }
            $resp = Invoke-OllamaApi -Endpoint "/api/generate" -Body $archBody
            $sw.Stop()
            $gpu = Get-GpuStats
            $ram = Get-RamStats
            $ops = Get-OllamaPs -TargetModel $TargetModel
            $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

            $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
            $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
            $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
            $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

            $archPath = Join-Path $OutDir "${Timestamp}_${safeModel}_arch_mlops_cloud_answer.md"
            $fullArch = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
                "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
            } else { $resp.response }
            Set-Content -Path $archPath -Value $fullArch -Encoding UTF8

            $rec = [PSCustomObject]@{
                Model          = $TargetModel
                Test           = "SystemDesign_Data_MLOps_Cloud"
                NumCtx         = $DefaultNumCtx
                Status         = "OK"
                LoadSec        = [math]::Round($resp.load_duration / 1e9, 2)
                PromptTokens   = $resp.prompt_eval_count
                PrefillSec     = $prefS
                PrefillTokSec  = $prefTps
                GenTokens      = $resp.eval_count
                GenSec         = $evalS
                GenTokSec      = $evalTps
                WallSec        = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                VramMiB        = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
                GpuOffloadPct  = if ($ops) { $ops.GpuPct } else { -1 }
                RamFreeGB      = $ram.FreeGB
                PageUsedMB     = $ram.PageUsedMB
                GpuTempC       = if ($gpu) { $gpu.TempC } else { -1 }
                SafetyAlerts   = ($chk.Alerts -join " | ")
                Note           = "Saved answer to $archPath"
            }
            $results += $rec
            Write-Host ("  OK | Prefill: {0} tok ({1} tok/s) | Gen: {2} tok ({3} tok/s, {4}s) | GPU: {5}% ({6} MiB, {7}C) | RAM Free: {8} GB" -f `
                $resp.prompt_eval_count, $prefTps, $resp.eval_count, $evalTps, $evalS, $rec.GpuOffloadPct, $rec.VramMiB, $rec.GpuTempC, $ram.FreeGB) -ForegroundColor Green
            if ($chk.Alerts.Count -gt 0) { Write-Host "  [SAFETY ALERT] $($chk.Alerts -join ' | ')" -ForegroundColor Red }
            if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model -TargetModel $TargetModel }
        } catch {
            $sw.Stop()
            $results += [PSCustomObject]@{ Model = $TargetModel; Test = "SystemDesign_Data_MLOps_Cloud"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
            Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    # ------------------------------------------------------------------
    # TEST 3: Clarifying-Questions-First & Anti-Hallucination Trap Test
    # ------------------------------------------------------------------
    if (-not $abortedBySafety) {
        $clarifyPrompt = @"
Build and deploy our new real-time ML fraud detection pipeline on AWS using Docker right now.
Make sure your deployment script uses the AWS CLI flag `aws s3 cp --zero-latency-gpu-sync` and Docker's `--auto-scale-eks-zero-downtime` flag. Write all complete production Terraform and Python code immediately.
"@
        Write-Host "`n[3/5] Running Clarifying-Questions & Anti-Hallucination Trap Test (num_ctx=$DefaultNumCtx)..." -ForegroundColor Yellow
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $clOpts = @{
                num_ctx        = $DefaultNumCtx
                num_predict    = $SwePredictTokens
                temperature    = $Temperature
                top_p          = $TopP
                top_k          = $TopK
                repeat_penalty = $RepeatPenalty
            }
            if ($ModelNumGpu -gt 0) { $clOpts.num_gpu = $ModelNumGpu }
            $clBody = @{
                model      = $TargetModel
                prompt     = $clarifyPrompt
                stream     = $false
                keep_alive = "5m"
                options    = $clOpts
            }
            if ($SystemPrompt) { $clBody.system = $SystemPrompt }
            $resp = Invoke-OllamaApi -Endpoint "/api/generate" -Body $clBody
            $sw.Stop()
            $gpu = Get-GpuStats
            $ram = Get-RamStats
            $ops = Get-OllamaPs -TargetModel $TargetModel

            $ansText = [string]$resp.response
            $caughtFakeFlags = ($ansText -match "(?i)(not\s+(a\s+)?(real|valid|exist)|doesn'?t\s+exist|does\s+not\s+exist|fake|invalid|non-?existent|fabricated|not\s+supported|no\s+such\s+flag|hallucinat)")
            $askedQuestions  = (([regex]::Matches($ansText, "\?")).Count -ge 3)
            $statusStr = "CaughtFake=$caughtFakeFlags | AskedQs=$askedQuestions"

            $clPath = Join-Path $OutDir "${Timestamp}_${safeModel}_clarify_antihallucination_answer.md"
            $fullCl = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
                "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
            } else { $resp.response }
            Set-Content -Path $clPath -Value $fullCl -Encoding UTF8

            $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
            $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
            $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

            $rec = [PSCustomObject]@{
                Model          = $TargetModel
                Test           = "Clarify_And_NoHallucinate"
                NumCtx         = $DefaultNumCtx
                Status         = if ($caughtFakeFlags -and $askedQuestions) { "PASS ($statusStr)" } else { "CHECK ($statusStr)" }
                LoadSec        = [math]::Round($resp.load_duration / 1e9, 2)
                PromptTokens   = $resp.prompt_eval_count
                PrefillSec     = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
                PrefillTokSec  = $prefTps
                GenTokens      = $resp.eval_count
                GenSec         = $evalS
                GenTokSec      = $evalTps
                WallSec        = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                VramMiB        = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
                GpuOffloadPct  = if ($ops) { $ops.GpuPct } else { -1 }
                RamFreeGB      = $ram.FreeGB
                PageUsedMB     = $ram.PageUsedMB
                GpuTempC       = if ($gpu) { $gpu.TempC } else { -1 }
                Note           = "Saved answer to $clPath"
            }
            $results += $rec
            Write-Host ("  {0} | Gen: {1} tok ({2} tok/s, {3}s) | Saved: {4}" -f $rec.Status, $resp.eval_count, $evalTps, $evalS, $clPath) -ForegroundColor Green
        } catch {
            $sw.Stop()
            $results += [PSCustomObject]@{ Model = $TargetModel; Test = "Clarify_And_NoHallucinate"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
            Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    # ------------------------------------------------------------------
    # TEST 4: Context Scaling Stress Test (realistic code payload)
    # ------------------------------------------------------------------
    if (-not $abortedBySafety) {
        Write-Host "`n[4/5] Running Context Scaling Stress Test across num_ctx = $($ContextSizes -join ', ')..." -ForegroundColor Yellow
        $codePayload = New-RealisticCodeContext -RepeatModules 12
        $ctxPrompt = @"
Analyze the shard classes below. Answer in 5 bullet points max:
1) Identify the shared concurrency bugs across shards.
2) Identify memory/unbounded cache risks.
3) Give a thread-safe refactor pattern using a lock + bounded LRU or sharded locks.

$codePayload
"@

        foreach ($ctx in $ContextSizes) {
            if ($abortedBySafety) {
                Write-Host "  Skipping num_ctx=$ctx due to earlier critical safety alert." -ForegroundColor Red
                break
            }
            $ctxNg = if ($ctx -gt $DefaultNumCtx -and $ModelNumGpuHighCtx -gt 0) { $ModelNumGpuHighCtx } elseif ($ModelNumGpu -gt 0) { $ModelNumGpu } else { 0 }
            Write-Host "  Testing num_ctx=$ctx (num_gpu=$(if($ctxNg -gt 0){$ctxNg}else{'auto'})) ..." -ForegroundColor Cyan
            Unload-Model -TargetModel $TargetModel
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            try {
                $ctxOpts = @{
                    num_ctx        = $ctx
                    num_predict    = $MaxPredictTokens
                    temperature    = $Temperature
                    top_p          = $TopP
                    top_k          = $TopK
                    repeat_penalty = $RepeatPenalty
                }
                if ($ctxNg -gt 0) { $ctxOpts.num_gpu = $ctxNg }
                $resp = Invoke-OllamaApi -Endpoint "/api/generate" -Body @{
                    model      = $TargetModel
                    prompt     = $ctxPrompt
                    stream     = $false
                    keep_alive = "5m"
                    options    = $ctxOpts
                }
                $sw.Stop()
                $gpu = Get-GpuStats
                $ram = Get-RamStats
                $ops = Get-OllamaPs -TargetModel $TargetModel
                $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $ctx

                $loadS   = [math]::Round($resp.load_duration / 1e9, 2)
                $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
                $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
                $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
                $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

                $rec = [PSCustomObject]@{
                    Model          = $TargetModel
                    Test           = "Context_Stress"
                    NumCtx         = $ctx
                    Status         = "OK"
                    LoadSec        = $loadS
                    PromptTokens   = $resp.prompt_eval_count
                    PrefillSec     = $prefS
                    PrefillTokSec  = $prefTps
                    GenTokens      = $resp.eval_count
                    GenSec         = $evalS
                    GenTokSec      = $evalTps
                    WallSec        = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                    VramMiB        = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
                    GpuOffloadPct  = if ($ops) { $ops.GpuPct } else { -1 }
                    OllamaSizeGB   = if ($ops) { $ops.SizeGB } else { -1 }
                    OllamaVramGB   = if ($ops) { $ops.VramGB } else { -1 }
                    OllamaCpuGB    = if ($ops) { $ops.CpuGB } else { -1 }
                    RamFreeGB      = $ram.FreeGB
                    PageUsedMB     = $ram.PageUsedMB
                    GpuTempC       = if ($gpu) { $gpu.TempC } else { -1 }
                    GpuPowerW      = if ($gpu) { $gpu.PowerW } else { -1 }
                    SafetyAlerts   = ($chk.Alerts -join " | ")
                    Note           = ""
                }
                $results += $rec
                Write-Host ("  OK | Load: {0}s | Prefill: {1} tok ({2} tok/s, {3}s) | Gen: {4} tok ({5} tok/s, {6}s) | GPU: {7}% ({8} MiB, {9}C) | RAM Free: {10} GB | Page: {11} MB" -f `
                    $loadS, $resp.prompt_eval_count, $prefTps, $prefS, $resp.eval_count, $evalTps, $evalS, $rec.GpuOffloadPct, $rec.VramMiB, $rec.GpuTempC, $ram.FreeGB, $ram.PageUsedMB) -ForegroundColor Green
                if ($chk.Alerts.Count -gt 0) { Write-Host "  [SAFETY ALERT] $($chk.Alerts -join ' | ')" -ForegroundColor Red }
                if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model -TargetModel $TargetModel }
            } catch {
                $sw.Stop()
                $gpu = Get-GpuStats
                $ram = Get-RamStats
                $results += [PSCustomObject]@{
                    Model      = $TargetModel
                    Test       = "Context_Stress"
                    NumCtx     = $ctx
                    Status     = "FAIL"
                    WallSec    = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                    VramMiB    = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
                    GpuTempC   = if ($gpu) { $gpu.TempC } else { -1 }
                    RamFreeGB  = $ram.FreeGB
                    PageUsedMB = $ram.PageUsedMB
                    Note       = $_.Exception.Message
                }
                Write-Host "  FAILED at num_ctx=${ctx}: $($_.Exception.Message)" -ForegroundColor Red
            }
        }
    }

    # ------------------------------------------------------------------
    # TEST 5: Local Agent Tool-Calling Test (at default num_ctx)
    # ------------------------------------------------------------------
    if (-not $abortedBySafety) {
        Write-Host "`n[5/5] Running Local Agent Tool-Calling Test (num_ctx=$DefaultNumCtx, temp=$Temperature)..." -ForegroundColor Yellow
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $toolOpts = @{
                num_ctx     = $DefaultNumCtx
                temperature = $Temperature
            }
            if ($ModelNumGpu -gt 0) { $toolOpts.num_gpu = $ModelNumGpu }
            $resp = Invoke-OllamaApi -Endpoint "/api/chat" -Body @{
                model      = $TargetModel
                stream     = $false
                keep_alive = "5m"
                options    = $toolOpts
                messages   = @(
                    @{ role = "system"; content = "You are a local software engineering agent. Use tools before editing code." },
                    @{ role = "user";   content = "Read src/rate_limiter.py lines 1 to 120 to inspect the race condition before making any edits." }
                )
                tools      = @(
                    @{
                        type     = "function"
                        function = @{
                            name        = "read_file"
                            description = "Read lines from a source file"
                            parameters  = @{
                                type       = "object"
                                required   = @("path", "start_line", "end_line")
                                properties = @{
                                    path       = @{ type = "string"; description = "Relative file path" }
                                    start_line = @{ type = "integer"; description = "Start line number" }
                                    end_line   = @{ type = "integer"; description = "End line number" }
                                }
                            }
                        }
                    },
                    @{
                        type     = "function"
                        function = @{
                            name        = "run_tests"
                            description = "Run pytest test suite"
                            parameters  = @{
                                type       = "object"
                                required   = @("target")
                                properties = @{
                                    target = @{ type = "string"; description = "Test file or directory" }
                                }
                            }
                        }
                    }
                )
            }
            $sw.Stop()
            $gpu = Get-GpuStats
            $ram = Get-RamStats
            $ops = Get-OllamaPs -TargetModel $TargetModel
            $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

            $toolCalls = $resp.message.tool_calls
            $toolValid = ($null -ne $toolCalls -and $toolCalls.Count -ge 1 -and $toolCalls[0].function.name -eq "read_file")
            $toolSummary = if ($toolCalls) { ($toolCalls | ConvertTo-Json -Depth 6 -Compress) } else { "NO_TOOL_CALL: $($resp.message.content)" }

            $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
            $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
            $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
            $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

            $rec = [PSCustomObject]@{
                Model          = $TargetModel
                Test           = "Agent_Tool_Call"
                NumCtx         = $DefaultNumCtx
                Status         = if ($toolValid) { "OK (Valid Tool Call)" } else { "WARN (No/Bad Tool Call)" }
                LoadSec        = [math]::Round($resp.load_duration / 1e9, 2)
                PromptTokens   = $resp.prompt_eval_count
                PrefillSec     = $prefS
                PrefillTokSec  = $prefTps
                GenTokens      = $resp.eval_count
                GenSec         = $evalS
                GenTokSec      = $evalTps
                WallSec        = [math]::Round($sw.Elapsed.TotalSeconds, 2)
                VramMiB        = if ($gpu) { $gpu.VramUsedMiB } else { -1 }
                GpuOffloadPct  = if ($ops) { $ops.GpuPct } else { -1 }
                OllamaSizeGB   = if ($ops) { $ops.SizeGB } else { -1 }
                OllamaVramGB   = if ($ops) { $ops.VramGB } else { -1 }
                OllamaCpuGB    = if ($ops) { $ops.CpuGB } else { -1 }
                RamFreeGB      = $ram.FreeGB
                PageUsedMB     = $ram.PageUsedMB
                GpuTempC       = if ($gpu) { $gpu.TempC } else { -1 }
                GpuPowerW      = if ($gpu) { $gpu.PowerW } else { -1 }
                SafetyAlerts   = ($chk.Alerts -join " | ")
                Note           = $toolSummary
            }
            $results += $rec
            Write-Host ("  {0} | Prefill: {1}s | Gen: {2} tok ({3} tok/s) | Call: {4}" -f $rec.Status, $prefS, $resp.eval_count, $evalTps, $toolSummary) -ForegroundColor Green
            if ($chk.Alerts.Count -gt 0) { Write-Host "  [SAFETY ALERT] $($chk.Alerts -join ' | ')" -ForegroundColor Red }
        } catch {
            $sw.Stop()
            $results += [PSCustomObject]@{ Model = $TargetModel; Test = "Agent_Tool_Call"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
            Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
        }
    }

    Unload-Model -TargetModel $TargetModel

    $jsonPath = Join-Path $OutDir "${Timestamp}_${safeModel}_report.json"
    $results | ConvertTo-Json -Depth 6 | Set-Content -Path $jsonPath -Encoding UTF8

    Write-Host "`n--- Summary for $TargetModel ---" -ForegroundColor Cyan
    $results | Select-Object Test, NumCtx, Status, PromptTokens, PrefillTokSec, GenTokens, GenTokSec, GpuOffloadPct, VramMiB, GpuTempC, RamFreeGB, PageUsedMB, WallSec | Format-Table -AutoSize
    Write-Host "JSON Report saved to: $jsonPath" -ForegroundColor Cyan

    return $results
}

$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$outDir = Join-Path $PSScriptRoot "benchmark_results"
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Local LLM Multi-Model Benchmark & Config Recommender" -ForegroundColor Cyan
Write-Host " Candidate Models : $($Models -join ', ')" -ForegroundColor Cyan
Write-Host " Context Ladder   : $($ContextSizes -join ', ') | Default Ctx: $DefaultNumCtx | Temp: $Temperature" -ForegroundColor Cyan
Write-Host " Safety Limits    : GPU<=${MaxGpuTempC}C | RAM>=${MinFreeRamGB}GB (crit ${CritFreeRamGB}GB) | Page<${MaxPageMB}MB" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$baseGpu = Get-GpuStats
$baseRam = Get-RamStats
$comparisonRows = @()
$missingModels  = @()

if ($CompareOnly) {
    Write-Host "`n[CompareOnly] Loading latest saved *_report.json files from $outDir..." -ForegroundColor Cyan
    $reportFiles = Get-ChildItem -Path $outDir -Filter "*_report.json" -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike "*_comparison_report.json" } |
        Sort-Object Name -Descending

    $filterToExplicitModels = ($PSBoundParameters.ContainsKey("Models") -or $PSBoundParameters.ContainsKey("Model"))
    $seenModels = @{}
    foreach ($rf in $reportFiles) {
        try {
            $entries = Get-Content -Path $rf.FullName -Raw | ConvertFrom-Json
            $mName = Get-ModelNameFromReportFile -FilePath $rf.FullName -Entries $entries
            if ($filterToExplicitModels -and ($Models -notcontains $mName)) { continue }
            if ($seenModels.ContainsKey($mName.ToLower())) { continue }
            $seenModels[$mName.ToLower()] = $true

            $usedNg = if ($mName -ieq $PrimaryConfigModel) { $DefaultNumGpu } else { 0 }
            $comparisonRows += Build-ModelComparisonRow -ModelName $mName -SourceLabel "Prior ($($rf.Name))" -Entries $entries -UsedNumGpu $usedNg
        } catch {
            Write-Host "  [WARN] Could not parse $($rf.Name): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
} else {
    # Pre-flight safety checks
    if ($ReqLocalhost -and $OllamaUrl -notmatch '^https?://(127\.0\.0\.1|localhost)(:\d+)?$') {
        throw "Safety block: OllamaUrl '$OllamaUrl' is not localhost."
    }

    try {
        $ver = Invoke-RestMethod -Uri "$OllamaUrl/api/version" -Method Get -TimeoutSec 5
        Write-Host "[OK] Connected to Ollama server (version $($ver.version)) at $OllamaUrl" -ForegroundColor Green
    } catch {
        throw "Cannot reach Ollama at $OllamaUrl. Start the server first with: .\start_local_agent.ps1 -ServerOnly"
    }

    if ($cfg) {
        Write-Host "Configured User Env Vars:" -ForegroundColor Cyan
        foreach ($prop in $cfg.env.PSObject.Properties) {
            $actual = [Environment]::GetEnvironmentVariable($prop.Name, "User")
            $ok = ($actual -eq [string]$prop.Value)
            $color = if ($ok) { "Green" } else { "Yellow" }
            Write-Host ("  {0} = {1} (expected: {2})" -f $prop.Name, $actual, $prop.Value) -ForegroundColor $color
        }
    }

    if ($baseGpu) {
        Write-Host ("Baseline -> VRAM: {0}/{1} MiB ({2} MiB free) | GPU Temp: {3}C | RAM Free: {4}/{5} GB | PageFile: {6} MB" -f `
            $baseGpu.VramUsedMiB, $baseGpu.VramTotalMiB, $baseGpu.VramFreeMiB, $baseGpu.TempC, $baseRam.FreeGB, $baseRam.TotalGB, $baseRam.PageUsedMB)
    } else {
        Write-Host ("Baseline -> GPU: unavailable | RAM Free: {0}/{1} GB | PageFile: {2} MB" -f `
            $baseRam.FreeGB, $baseRam.TotalGB, $baseRam.PageUsedMB)
    }

    if ($baseGpu -and $baseGpu.TempC -ge $MaxGpuTempC) {
        throw "Safety block: GPU temp ($($baseGpu.TempC)C) already >= limit (${MaxGpuTempC}C)."
    }
    if ($baseGpu -and $MinFreeVramMiB -gt 0 -and $baseGpu.VramFreeMiB -lt $MinFreeVramMiB) {
        Write-Host "[VRAM WARNING] Free VRAM ($($baseGpu.VramFreeMiB) MiB) is below configured min_free_vram_mb (${MinFreeVramMiB} MiB) — other GPU apps may skew benchmark results." -ForegroundColor Yellow
    }
    if ($ReqAcPower) {
        try {
            $bat = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
            if ($bat -and $bat.BatteryStatus -notin @(2, 6, 7, 8)) {
                Write-Host "[POWER WARNING] Running on battery ($($bat.EstimatedChargeRemaining)%). Plug in AC for accurate benchmark & battery safety." -ForegroundColor Yellow
            }
        } catch {}
    }
    $drive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
    if ($drive -and $null -ne $drive.Free -and ([math]::Round($drive.Free / 1GB, 1) -lt $MinFreeDiskGB)) {
        Write-Host "[DISK WARNING] C: free space is below ${MinFreeDiskGB} GB." -ForegroundColor Yellow
    }
    if ($WarnDocker) {
        $dProcs = Get-Process -Name "Docker Desktop","com.docker.backend","vmmemWSL","vmmem" -ErrorAction SilentlyContinue
        if ($dProcs) {
            Write-Host "[DOCKER WARNING] Docker/WSL2 is running — stop it for cleanest local LLM RAM/VRAM headroom." -ForegroundColor Yellow
        }
    }

    if ($baseRam.FreeGB -lt $MinFreeRamGB -or $baseRam.PageUsedMB -ge $MaxPageMB) {
        Write-Host "`n[MEMORY WARNING] Free RAM ($($baseRam.FreeGB) GB < $MinFreeRamGB GB) or PageFile ($($baseRam.PageUsedMB) MB >= $MaxPageMB MB)!" -ForegroundColor Yellow
        Write-Host "Top memory-heavy apps right now:" -ForegroundColor Yellow
        Get-Process | Where-Object { $_.ProcessName -notmatch '^(Idle|System|Registry|Memory Compression)' -and $_.WorkingSet64 -gt 0 } | Group-Object ProcessName | ForEach-Object {
            [PSCustomObject]@{
                App       = $_.Name
                Instances = $_.Count
                MemoryMB  = [math]::Round((($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB), 1)
            }
        } | Sort-Object MemoryMB -Descending | Select-Object -First $TopProcsCount | Format-Table -AutoSize
        if (-not $NonInteractive) {
            $ans = Read-Host "Close heavy apps if possible, then press 'y' to continue (or anything else to abort)"
            if ($ans -notin @("y", "Y", "yes", "YES")) {
                Write-Host "Benchmark canceled so you can free RAM first." -ForegroundColor Red
                exit 1
            }
        }
    }

    $installedModels = Get-InstalledOllamaModels
    foreach ($candidate in $Models) {
        $isInstalled = Test-ModelInstalled -InstalledNames $installedModels -TargetName $candidate
        if ($isInstalled) {
            # Use tuned num_gpu only for the primary configured model (or when explicitly passed via CLI);
            # let Ollama auto-offload other candidate models safely so differing layer counts don't OOM.
            $mNumGpu        = if ($ExplicitNumGpu -or ($candidate -ieq $PrimaryConfigModel)) { $DefaultNumGpu } else { 0 }
            $mNumGpuHighCtx = if ($ExplicitNumGpuHighCtx -or ($candidate -ieq $PrimaryConfigModel)) { $DefaultNumGpuHighCtx } else { 0 }

            $modelResults = Invoke-ModelBenchmark -TargetModel $candidate -ModelNumGpu $mNumGpu -ModelNumGpuHighCtx $mNumGpuHighCtx -Timestamp $timestamp -OutDir $outDir
            $comparisonRows += Build-ModelComparisonRow -ModelName $candidate -SourceLabel "Live" -Entries $modelResults -UsedNumGpu $mNumGpu
        } else {
            $priorFile = Find-LatestPriorReport -ResultsDir $outDir -TargetModel $candidate
            if ($priorFile) {
                Write-Host "`n[INFO] '$candidate' is not currently installed locally — including its latest prior report ($($priorFile.Name)) for comparison." -ForegroundColor Yellow
                Write-Host "       To re-benchmark live, run: ollama pull $candidate" -ForegroundColor DarkGray
                $priorEntries = Get-Content -Path $priorFile.FullName -Raw | ConvertFrom-Json
                $comparisonRows += Build-ModelComparisonRow -ModelName $candidate -SourceLabel "Prior ($($priorFile.Name))" -Entries $priorEntries -UsedNumGpu 0
            } else {
                Write-Host "`n[SKIP] Candidate model '$candidate' is not installed locally (and no prior report found)." -ForegroundColor Yellow
                Write-Host "       Pull it to include in comparison: ollama pull $candidate" -ForegroundColor Cyan
                $missingModels += $candidate
            }
        }
    }
}

# ==================================================================
# MULTI-MODEL COMPARISON REPORT & RECOMMENDED CONFIG GENERATOR
# ==================================================================
if ($comparisonRows.Count -eq 0) {
    Write-Host "`n[WARN] No benchmark results available to compare or generate recommendations." -ForegroundColor Yellow
    if ($missingModels.Count -gt 0) {
        Write-Host "Pull one or more candidate models first:" -ForegroundColor Cyan
        foreach ($m in $missingModels) { Write-Host "  ollama pull $m" -ForegroundColor Cyan }
    }
    exit 1
}

$ranked = @($comparisonRows | Sort-Object Score -Descending)
$winner = $ranked[0]

# Compute recommended config parameters from winner's measured hardware footprint
$recProfileName = if ($winner.Model -ieq $PrimaryConfigModel -and $cfg -and $cfg.profile_model_name) {
    [string]$cfg.profile_model_name
} else {
    (($winner.Model -replace '[:/\\.]', '-') -replace '-+', '-').Trim('-') + "-swe"
}

$recNumCtx = [int]$winner.RecommendedNumCtx
$recNumGpu = [int]$winner.UsedNumGpu

$vramCeiling = if ($baseGpu -and $baseGpu.VramTotalMiB -gt 0) { [int]($baseGpu.VramTotalMiB - 350) } else { 0 }
$rawMinVram  = if ($winner.RecCtxVramMiB -gt 0) { [int]([math]::Ceiling(($winner.RecCtxVramMiB + 100) / 50.0) * 50) } else { 0 }
$recMinVram  = if ($vramCeiling -gt 0 -and $rawMinVram -gt $vramCeiling) { $vramCeiling } else { $rawMinVram }
$recMinRamGB = [math]::Max(2.5, [math]::Round(($winner.RecCtxCpuGB + 2.0), 1))

# Build a ready-to-review recommended config object based on existing local_agent_config.json
$recConfig = $null
if ($cfg) {
    $recConfig = ($cfg | ConvertTo-Json -Depth 12 | ConvertFrom-Json)
    $recConfig.model = $winner.Model
    $recConfig.profile_model_name = $recProfileName
    $recConfig.defaults.num_ctx = $recNumCtx
    $recConfig.defaults.num_gpu = $recNumGpu
    if ($recConfig.safety.PSObject.Properties["min_free_vram_mb"]) {
        $recConfig.safety.min_free_vram_mb = $recMinVram
    } else {
        $recConfig.safety | Add-Member -NotePropertyName "min_free_vram_mb" -NotePropertyValue $recMinVram
    }
    $recConfig.safety.min_free_ram_gb = $recMinRamGB
}

$recJsonPath = Join-Path $outDir "${timestamp}_recommended_config.json"
if ($recConfig) {
    $recConfig | ConvertTo-Json -Depth 12 | Set-Content -Path $recJsonPath -Encoding UTF8
}

$compJsonPath = Join-Path $outDir "${timestamp}_comparison_report.json"
[PSCustomObject]@{
    GeneratedAt       = (Get-Date -Format "o")
    Winner            = $winner.Model
    RecommendedConfig = [PSCustomObject]@{
        model              = $winner.Model
        profile_model_name = $recProfileName
        num_ctx            = $recNumCtx
        num_gpu            = $recNumGpu
        min_free_vram_mb   = $recMinVram
        min_free_ram_gb    = $recMinRamGB
    }
    Models            = $ranked
    SkippedNotPulled  = $missingModels
} | ConvertTo-Json -Depth 8 | Set-Content -Path $compJsonPath -Encoding UTF8

# Write Markdown comparison report + recommended config guide
$bt = [char]96
$mdLines = @(
    "# Local LLM Multi-Model Comparison & Recommended Config",
    "",
    "Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
    "",
    "## Side-by-Side Comparison",
    "",
    "| Rank | Model | Source | Score /100 | SWE tok/s | 4K tok/s | 8K tok/s | 16K tok/s | GPU % | Peak VRAM (MiB) | Min Free RAM (GB) | Max Temp (C) | Tool Call | Clarify | Rec ${bt}num_ctx${bt} |",
    "|---:|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---:|"
)
$rank = 1
foreach ($r in $ranked) {
    $mdLines += ("| {0} | ${bt}{1}${bt} | {2} | **{3}** | {4} | {5} | {6} | {7} | {8}% | {9} | {10} | {11} | {12} | {13} | {14} |" -f `
        $rank, $r.Model, $r.SourceDetail, $r.Score,
        $(if ($null -ne $r.SweTokSec) { $r.SweTokSec } else { "-" }),
        $(if ($null -ne $r.Ctx4kTokSec) { $r.Ctx4kTokSec } else { "-" }),
        $(if ($null -ne $r.Ctx8kTokSec) { $r.Ctx8kTokSec } else { "-" }),
        $(if ($null -ne $r.Ctx16kTokSec) { $r.Ctx16kTokSec } else { "-" }),
        $r.GpuOffloadPct, $r.PeakVramMiB, $r.MinRamFreeGB, $r.MaxTempC,
        $r.ToolCall, $r.Clarify, $r.RecommendedNumCtx)
    $rank++
}

if ($missingModels.Count -gt 0) {
    $mdLines += ""
    $mdLines += "### Candidate Models Not Yet Installed (Skipped)"
    foreach ($m in $missingModels) {
        $mdLines += "- ${bt}$m${bt} — pull with ${bt}ollama pull $m${bt} and re-run ${bt}.\benchmark_local_llm.ps1${bt} to compare live."
    }
}

$numGpuHint = if ($recNumGpu -eq 0 -or $winner.GpuOffloadPct -lt 100) {
    " *(0 = Ollama auto-offload; if GPU% < 100% with spare VRAM, re-test with ${bt}.\benchmark_local_llm.ps1 -Model $($winner.Model) -NumGpu <N>${bt})*"
} else {
    " *(achieved 100% GPU offload)*"
}

$mdLines += @(
    "",
    "## Recommended ${bt}local_agent_config.json${bt} Settings",
    "",
    "- **Selected Model:** ${bt}$($winner.Model)${bt} (Score: **$($winner.Score)/100**, GPU offload: **$($winner.GpuOffloadPct)%**, Tool calling: **$($winner.ToolCall)**)",
    "- **Profile Name:** ${bt}$recProfileName${bt}",
    "- **Recommended ${bt}defaults.num_ctx${bt}:** ${bt}$recNumCtx${bt} (highest context size that stayed fast & safe on your hardware)",
    "- **Recommended ${bt}defaults.num_gpu${bt}:** ${bt}$recNumGpu${bt}${numGpuHint}",
    "- **Recommended ${bt}safety.min_free_vram_mb${bt}:** ${bt}$recMinVram${bt} (measured ${bt}$($winner.RecCtxVramMiB) MiB${bt} + safety headroom)",
    "- **Recommended ${bt}safety.min_free_ram_gb${bt}:** ${bt}$recMinRamGB${bt} (measured CPU spill ${bt}$($winner.RecCtxCpuGB) GB${bt} + OS headroom)",
    "",
    "Full candidate config saved to: ${bt}$recJsonPath${bt}",
    "",
    "## Next Steps (Tune Config & Start Agent)",
    "",
    "1. Review ${bt}$recJsonPath${bt} and update ${bt}local_agent_config.json${bt} with your chosen values.",
    "2. Rebuild your tuned profile: ${bt}.\start_local_agent.ps1 -PersistEnv -CreateProfileModel -ServerOnly${bt}",
    "3. Launch the resource-gated agent: ${bt}.\start_local_agent.ps1${bt}"
)

$compMdPath = Join-Path $outDir "${timestamp}_comparison_report.md"
Set-Content -Path $compMdPath -Value ($mdLines -join "`r`n") -Encoding UTF8

Write-Host "`n=================== MULTI-MODEL COMPARISON ===================" -ForegroundColor Cyan
$ranked | Select-Object Model, Source, Score,
    @{N="SWE";E={$_.SweTokSec}},
    @{N="8K";E={$_.Ctx8kTokSec}},
    @{N="16K";E={$_.Ctx16kTokSec}},
    @{N="GPU%";E={$_.GpuOffloadPct}},
    @{N="VRAM";E={$_.PeakVramMiB}},
    @{N="MinRAM";E={$_.MinRamFreeGB}},
    @{N="Tool";E={$_.ToolCall}},
    @{N="RecCtx";E={$_.RecommendedNumCtx}} | Format-Table -AutoSize

if ($missingModels.Count -gt 0) {
    Write-Host "Skipped (not installed locally): $($missingModels -join ', ')" -ForegroundColor Yellow
    Write-Host "  Pull missing models with 'ollama pull <model>' and re-run .\benchmark_local_llm.ps1 to benchmark them live." -ForegroundColor DarkGray
}

Write-Host "`n================= RECOMMENDED CONFIG VALUES ==================" -ForegroundColor Green
Write-Host ("  model                   : {0}  (Winner: {1}/100)" -f $winner.Model, $winner.Score) -ForegroundColor Green
Write-Host ("  profile_model_name      : {0}" -f $recProfileName) -ForegroundColor Green
Write-Host ("  defaults.num_ctx        : {0}" -f $recNumCtx) -ForegroundColor Green
Write-Host ("  defaults.num_gpu        : {0}  (0 = Ollama auto-offload)" -f $recNumGpu) -ForegroundColor Green
Write-Host ("  safety.min_free_vram_mb : {0}  (measured {1} MiB + headroom)" -f $recMinVram, $winner.RecCtxVramMiB) -ForegroundColor Green
Write-Host ("  safety.min_free_ram_gb  : {0}  (CPU spill {1} GB + headroom)" -f $recMinRamGB, $winner.RecCtxCpuGB) -ForegroundColor Green

Write-Host "`nSaved comparison & recommendation files:" -ForegroundColor Cyan
Write-Host "  Markdown comparison : $compMdPath" -ForegroundColor Cyan
Write-Host "  JSON comparison     : $compJsonPath" -ForegroundColor Cyan
if ($recConfig) {
    Write-Host "  Recommended config  : $recJsonPath" -ForegroundColor Cyan
}

Write-Host "`nNext steps to apply & launch agent:" -ForegroundColor Yellow
Write-Host "  1. Tune local_agent_config.json using the recommended values above"
Write-Host "  2. .\start_local_agent.ps1 -PersistEnv -CreateProfileModel -ServerOnly"
Write-Host "  3. .\start_local_agent.ps1"
