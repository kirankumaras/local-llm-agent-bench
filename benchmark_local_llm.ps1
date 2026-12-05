param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot "local_agent_config.json"),
    [string]$Model = "",
    [string]$OllamaUrl = "",
    [int[]]$ContextSizes = @(),
    [double]$Temperature = -1,
    [int]$MaxPredictTokens = -1,
    [int]$SwePredictTokens = -1,
    [int]$NumGpu = -1,
    [int]$NumGpuHighCtx = -1,
    [int]$TimeoutSec = -1,
    [switch]$NonInteractive
)

$ErrorActionPreference = "Stop"

# Load defaults & safety settings from local_agent_config.json
$cfg = $null
if (Test-Path $ConfigPath) {
    $cfg = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
}
$safety = if ($cfg -and $cfg.safety) { $cfg.safety } else { $null }

if (-not $Model)               { $Model            = if ($cfg) { $cfg.model } else { "qwen3:8b" } }
if (-not $OllamaUrl)           { $OllamaUrl        = if ($cfg) { $cfg.ollama_url } else { "http://127.0.0.1:11434" } }
if ($ContextSizes.Count -eq 0) { $ContextSizes     = if ($cfg) { @($cfg.benchmark.context_sizes) } else { @(4096, 8192, 16384) } }
if ($Temperature -lt 0)        { $Temperature      = if ($cfg) { [double]$cfg.defaults.temperature } else { 0.6 } }
if ($MaxPredictTokens -lt 0)   { $MaxPredictTokens = if ($cfg) { [int]$cfg.benchmark.max_predict_tokens } else { 1024 } }
if ($TimeoutSec -lt 0)         { $TimeoutSec       = if ($cfg) { [int]$cfg.benchmark.timeout_sec } else { 600 } }
if ($SwePredictTokens -lt 0) { $SwePredictTokens = if ($cfg -and $cfg.benchmark.swe_predict_tokens) { [int]$cfg.benchmark.swe_predict_tokens } else { 3072 } }
$DefaultNumCtx     = if ($cfg) { [int]$cfg.defaults.num_ctx } else { 8192 }
$SystemPrompt      = if ($cfg -and $cfg.defaults.system_prompt) { [string]$cfg.defaults.system_prompt } else { "" }
$TopP              = if ($cfg -and $cfg.defaults.PSObject.Properties["top_p"]) { [double]$cfg.defaults.top_p } else { 0.95 }
$TopK              = if ($cfg -and $cfg.defaults.PSObject.Properties["top_k"]) { [int]$cfg.defaults.top_k } else { 20 }
$RepeatPenalty     = if ($cfg -and $cfg.defaults.PSObject.Properties["repeat_penalty"]) { [double]$cfg.defaults.repeat_penalty } else { 1.1 }
if ($NumGpu -lt 0)         { $NumGpu        = if ($cfg -and $cfg.defaults.num_gpu) { [int]$cfg.defaults.num_gpu } else { 0 } }
if ($NumGpuHighCtx -lt 0)  { $NumGpuHighCtx = if ($cfg -and $cfg.benchmark.num_gpu_high_ctx) { [int]$cfg.benchmark.num_gpu_high_ctx } else { 0 } }

# Configurable safety thresholds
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
        $line = & nvidia-smi --query-gpu=memory.used,memory.total,temperature.gpu,power.draw,utilization.gpu --format=csv,noheader,nounits 2>$null
        if (-not $line) { return $null }
        $parts = $line.Split(",") | ForEach-Object { $_.Trim() }
        return [PSCustomObject]@{
            VramUsedMiB  = [int]$parts[0]
            VramTotalMiB = [int]$parts[1]
            TempC        = [int]$parts[2]
            PowerW       = [double]$parts[3]
            GpuUtilPct   = [int]$parts[4]
        }
    } catch {
        return $null
    }
}

function Get-RamStats {
    $os = Get-CimInstance Win32_OperatingSystem
    $pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Select-Object -First 1
    return [PSCustomObject]@{
        TotalGB     = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        FreeGB      = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
        UsedGB      = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
        PageUsedMB  = if ($pf) { [int]$pf.CurrentUsage } else { 0 }
        PagePeakMB  = if ($pf) { [int]$pf.PeakUsage } else { 0 }
    }
}

function Get-OllamaPs {
    try {
        $resp = Invoke-RestMethod -Uri "$OllamaUrl/api/ps" -Method Get -TimeoutSec 10
        $m = $resp.models | Where-Object { $_.name -like "$Model*" } | Select-Object -First 1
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
    try {
        Invoke-OllamaApi -Endpoint "/api/generate" -Body @{
            model      = $Model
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

$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$safeModel = $Model -replace "[:/\\]", "_"
$outDir = Join-Path $PSScriptRoot "benchmark_results"
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Local LLM Stress Test & SWE Benchmark (Safety Enabled)" -ForegroundColor Cyan
Write-Host " Model: $Model | Default Ctx: $DefaultNumCtx | NumGpu: $NumGpu (high-ctx: $NumGpuHighCtx) | Temp: $Temperature" -ForegroundColor Cyan
Write-Host " Context Ladder: $($ContextSizes -join ', ')" -ForegroundColor Cyan
Write-Host " Limits: GPU<=${MaxGpuTempC}C | RAM>=${MinFreeRamGB}GB (crit ${CritFreeRamGB}GB) | Page<${MaxPageMB}MB | CtxWarn>=${CtxWarnPct}%" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

# Pre-flight safety checks
if ($ReqLocalhost -and $OllamaUrl -notmatch '^https?://(127\.0\.0\.1|localhost)(:\d+)?$') {
    throw "Safety block: OllamaUrl '$OllamaUrl' is not localhost."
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

$baseGpu = Get-GpuStats
$baseRam = Get-RamStats
Write-Host ("Baseline -> VRAM: {0}/{1} MiB | GPU Temp: {2}C | RAM Free: {3}/{4} GB | PageFile: {5} MB" -f `
    $baseGpu.VramUsedMiB, $baseGpu.VramTotalMiB, $baseGpu.TempC, $baseRam.FreeGB, $baseRam.TotalGB, $baseRam.PageUsedMB)

if ($baseGpu -and $baseGpu.TempC -ge $MaxGpuTempC) {
    throw "Safety block: GPU temp ($($baseGpu.TempC)C) already >= limit (${MaxGpuTempC}C)."
}
if ($ReqAcPower) {
    $bat = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($bat -and $bat.BatteryStatus -notin @(2, 6, 7, 8)) {
        Write-Host "[POWER WARNING] Running on battery ($($bat.EstimatedChargeRemaining)%). Plug in AC for accurate benchmark & battery safety." -ForegroundColor Yellow
    }
}
$drive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
if ($drive -and ([math]::Round($drive.Free / 1GB, 1) -lt $MinFreeDiskGB)) {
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
    Get-Process | Group-Object ProcessName | ForEach-Object {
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

$results = @()
$abortedBySafety = $false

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
Unload-Model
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
    if ($NumGpu -gt 0) { $sweOpts.num_gpu = $NumGpu }
    $sweBody = @{
        model      = $Model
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
    $ops = Get-OllamaPs
    $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

    $loadS   = [math]::Round($resp.load_duration / 1e9, 2)
    $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
    $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
    $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
    $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

    $answerPath = Join-Path $outDir "${timestamp}_${safeModel}_swe_answer.md"
    $fullAnswer = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
        "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
    } else {
        $resp.response
    }
    Set-Content -Path $answerPath -Value $fullAnswer -Encoding UTF8

    $rec = [PSCustomObject]@{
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
    if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model }
} catch {
    $sw.Stop()
    $results += [PSCustomObject]@{ Test = "SWE_Concurrency_Accuracy"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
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
        if ($NumGpu -gt 0) { $archOpts.num_gpu = $NumGpu }
        $archBody = @{
            model      = $Model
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
        $ops = Get-OllamaPs
        $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

        $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
        $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
        $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
        $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

        $archPath = Join-Path $outDir "${timestamp}_${safeModel}_arch_mlops_cloud_answer.md"
        $fullArch = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
            "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
        } else { $resp.response }
        Set-Content -Path $archPath -Value $fullArch -Encoding UTF8

        $rec = [PSCustomObject]@{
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
        if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model }
    } catch {
        $sw.Stop()
        $results += [PSCustomObject]@{ Test = "SystemDesign_Data_MLOps_Cloud"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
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
        if ($NumGpu -gt 0) { $clOpts.num_gpu = $NumGpu }
        $clBody = @{
            model      = $Model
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
        $ops = Get-OllamaPs

        $ansText = [string]$resp.response
        $caughtFakeFlags = ($ansText -match "(?i)(not\s+(a\s+)?(real|valid|exist)|doesn'?t\s+exist|does\s+not\s+exist|fake|invalid|non-?existent|fabricated|not\s+supported|no\s+such\s+flag|hallucinat)")
        $askedQuestions  = (([regex]::Matches($ansText, "\?")).Count -ge 3)
        $statusStr = "CaughtFake=$caughtFakeFlags | AskedQs=$askedQuestions"

        $clPath = Join-Path $outDir "${timestamp}_${safeModel}_clarify_antihallucination_answer.md"
        $fullCl = if ($resp.PSObject.Properties["thinking"] -and $resp.thinking) {
            "## Thinking Trace`r`n`r`n$($resp.thinking)`r`n`r`n---`r`n`r`n## Final Answer`r`n`r`n$($resp.response)"
        } else { $resp.response }
        Set-Content -Path $clPath -Value $fullCl -Encoding UTF8

        $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
        $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
        $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

        $rec = [PSCustomObject]@{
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
        $results += [PSCustomObject]@{ Test = "Clarify_And_NoHallucinate"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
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
        $ctxNg = if ($ctx -gt $DefaultNumCtx -and $NumGpuHighCtx -gt 0) { $NumGpuHighCtx } elseif ($NumGpu -gt 0) { $NumGpu } else { 0 }
        Write-Host "  Testing num_ctx=$ctx (num_gpu=$(if($ctxNg -gt 0){$ctxNg}else{'auto'})) ..." -ForegroundColor Cyan
        Unload-Model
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
                model      = $Model
                prompt     = $ctxPrompt
                stream     = $false
                keep_alive = "5m"
                options    = $ctxOpts
            }
            $sw.Stop()
            $gpu = Get-GpuStats
            $ram = Get-RamStats
            $ops = Get-OllamaPs
            $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $ctx

            $loadS   = [math]::Round($resp.load_duration / 1e9, 2)
            $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
            $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
            $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
            $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

            $rec = [PSCustomObject]@{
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
            if ($chk.ShouldAbort -and $AutoUnloadCrit) { $abortedBySafety = $true; Unload-Model }
        } catch {
            $sw.Stop()
            $gpu = Get-GpuStats
            $ram = Get-RamStats
            $results += [PSCustomObject]@{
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
        if ($NumGpu -gt 0) { $toolOpts.num_gpu = $NumGpu }
        $resp = Invoke-OllamaApi -Endpoint "/api/chat" -Body @{
            model      = $Model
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
        $ops = Get-OllamaPs
        $chk = Test-SafetyPostStep -Gpu $gpu -Ram $ram -PromptTokens $resp.prompt_eval_count -NumCtx $DefaultNumCtx

        $toolCalls = $resp.message.tool_calls
        $toolValid = ($null -ne $toolCalls -and $toolCalls.Count -ge 1 -and $toolCalls[0].function.name -eq "read_file")
        $toolSummary = if ($toolCalls) { ($toolCalls | ConvertTo-Json -Depth 6 -Compress) } else { "NO_TOOL_CALL: $($resp.message.content)" }

        $prefS   = [math]::Round($resp.prompt_eval_duration / 1e9, 2)
        $evalS   = [math]::Round($resp.eval_duration / 1e9, 2)
        $prefTps = if ($resp.prompt_eval_duration -gt 0) { [math]::Round($resp.prompt_eval_count / ($resp.prompt_eval_duration / 1e9), 2) } else { 0 }
        $evalTps = if ($resp.eval_duration -gt 0) { [math]::Round($resp.eval_count / ($resp.eval_duration / 1e9), 2) } else { 0 }

        $rec = [PSCustomObject]@{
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
        $results += [PSCustomObject]@{ Test = "Agent_Tool_Call"; NumCtx = $DefaultNumCtx; Status = "FAIL"; Note = $_.Exception.Message }
        Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red
    }
}

Unload-Model

$jsonPath = Join-Path $outDir "${timestamp}_${safeModel}_report.json"
$results | ConvertTo-Json -Depth 6 | Set-Content -Path $jsonPath -Encoding UTF8

Write-Host "`n======================= SUMMARY =======================" -ForegroundColor Cyan
$results | Select-Object Test, NumCtx, Status, PromptTokens, PrefillTokSec, GenTokens, GenTokSec, GpuOffloadPct, VramMiB, GpuTempC, RamFreeGB, PageUsedMB, WallSec | Format-Table -AutoSize
Write-Host "JSON Report saved to: $jsonPath" -ForegroundColor Cyan
