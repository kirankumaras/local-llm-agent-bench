# Local Offline AI Agent & Hardware Benchmark

A **100% offline, native Windows local AI agent** (`Ollama` + `qwen3:8b`), live hardware safety watchdog, and 5-stage engineering benchmark — tuned for laptops with **6 GiB NVIDIA VRAM** and **16 GB RAM**.

> **Why native Windows (no Docker)?** Running Ollama natively saves ~2–3 GB of RAM vs. Docker/WSL2 and runs **`qwen3:8b` 100% on GPU (~40 tok/s)** even with Chrome + VS Code open.

---

## Scope, Tested System & Disclaimer

### Tested Reference System
All settings and benchmark numbers in this repository were measured on **one specific machine**:
- **OS / Shell:** Windows (PowerShell 5.1)
- **GPU:** NVIDIA GeForce RTX 3060 Laptop GPU (`6,144 MiB` VRAM, Ampere SM 8.6, 65W TGP, Driver `560.70` / CUDA `12.6`), with display driven by the AMD Radeon iGPU (leaving almost the full 6 GiB VRAM free)
- **CPU / RAM:** AMD Ryzen 7 5800H (8C/16T), 16 GB DDR4-3200 single-channel (`13.86 GB` usable)
- **Runtime:** Native Windows Ollama `0.40.21` (no Docker)

### Scope & Assumptions
- **Hardware-specific defaults:** `num_gpu: 37` and `num_ctx: 8192` assume ~5.5 GiB of free NVIDIA VRAM and `nvidia-smi` availability. If Windows shares your NVIDIA GPU for display (single-GPU desktops), or if you have less VRAM, AMD/Intel GPUs, macOS, or Linux, **lower `num_gpu` / `num_ctx`** in `local_agent_config.json` (or set `num_gpu: 0` for Ollama auto-offload) before running.
- **Single-user, localhost-only:** Intended strictly for single-user offline use (`127.0.0.1:11434`, `OLLAMA_NUM_PARALLEL=1`). Do **not** bind to `0.0.0.0` on untrusted networks (Ollama has no built-in auth).
- **Configuration tuning only:** Uses stock `qwen3:8b` weights with tuned Modelfile parameters and system prompt — no model weight fine-tuning (LoRA) is performed.

### Disclaimer
- **Always verify AI outputs:** Local 8B models can still hallucinate CLI flags, cloud/Terraform settings, or introduce subtle concurrency/security bugs. Always work on a clean Git branch, review diffs, run tests, and **never** auto-approve destructive shell commands or apply generated cloud/IAM configs directly to production.
- **Best-effort hardware guardrails:** `start_local_agent.ps1` and `watch_local_agent.ps1` poll GPU temperature, RAM, and swap on a timer (every 5s) and are **not** hardware-level fail-safes. Keep vents clear, plug in AC power, adjust thresholds for your hardware, and use all scripts at your own risk.

---

## Files Included

| File | What It Does |
|---|---|
| `local_agent_config.json` | Single config file for Ollama env vars, GPU layers, context, sampler settings, system prompt, and safety limits. |
| `start_local_agent.ps1` | Runs 7 pre-flight safety checks, applies env vars, starts Ollama, refreshes `PATH`, and builds the tuned model profile. |
| `watch_local_agent.ps1` | Live 5-second monitor (GPU temp, VRAM, RAM, swap, AC power) that auto-unloads models if limits are breached. |
| `benchmark_local_llm.ps1` | Offline 5-stage benchmark (SWE concurrency, System Design/Data/MLOps/AWS, Clarify-First & Anti-Hallucination, `4K/8K/16K` context scaling, native tool calling). |
| `.gitignore` | Keeps generated `benchmark_results/` and `Modelfile.local_agent` out of Git. |

---

## First-Time Setup (Step-by-Step)

### Step 1 — Verify Your NVIDIA GPU
```powershell
nvidia-smi
```
**Check:** Confirm your NVIDIA GPU and VRAM (e.g., `6144 MiB`) appear.

### Step 2 — Install Ollama Natively
```powershell
winget install --id Ollama.Ollama -e --accept-package-agreements --accept-source-agreements
```
*(If `winget` stalls at 0%, download directly: `curl.exe -fL -o "$env:TEMP\OllamaSetup.exe" "https://ollama.com/download/OllamaSetup.exe"` and run it.)*

### Step 3 — Allow Local PowerShell Scripts (One-Time, No Admin Needed)
```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```
*(Or skip this and run any script with `powershell -ExecutionPolicy Bypass -File .\<script>.ps1`.)*

### Step 4 — Clone Repo, Start Server & Pull Model (~5.2 GB)
```powershell
git clone https://github.com/kirankumaras/local-llm-agent-bench.git
cd local-llm-agent-bench

# Persist tuned Ollama env vars and start the local server
.\start_local_agent.ps1 -PersistEnv

# Download base model once (100% offline after this)
ollama pull qwen3:8b
```

### Step 5 — Build Your Tuned Profile (`0 B` Extra Disk Space)
```powershell
.\start_local_agent.ps1 -PersistEnv -CreateProfileModel
```
**Check:** `ollama list` shows `qwen3-8b-swe` sharing the same `5.2 GB` weights as `qwen3:8b`.

---

## Daily Usage: Start, Monitor & Exit Cleanly

### 1. Start the Agent (Terminal 1)
```powershell
cd local-llm-agent-bench
.\start_local_agent.ps1
ollama run qwen3-8b-swe
```

### 2. Monitor System Health (Terminal 2 — Optional)
```powershell
cd local-llm-agent-bench
.\watch_local_agent.ps1
```
Polls every 5 seconds and automatically unloads the model if GPU >= `85°C`, Free RAM <= `1.5 GB`, or PageFile >= `6144 MB`.

### 3. Quick Status Check Anytime
```powershell
ollama ps      # Shows % GPU vs % CPU split and active context window
nvidia-smi     # Shows live VRAM usage, GPU temp, and power draw
```

### 4. Exit & Free RAM/VRAM Cleanly
```powershell
# 1. Inside `ollama run`, type:
/bye

# 2. Immediately unload the model from VRAM/RAM (instead of waiting 5 min)
ollama stop qwen3-8b-swe

# 3. Optional: stop the background Ollama server completely
Get-Process ollama* | Stop-Process -Force
```

---

## Connect to IDEs, Coding Agents & Docker Apps (Offline)

Ollama exposes a local OpenAI-compatible API:
- **IDE / Coding Agents (Cline, Roo Code, Continue, Aider, OpenCode):**
  - Base URL: `http://127.0.0.1:11434/v1` | Model: `qwen3-8b-swe` | API Key: `ollama`
- **From inside a Docker container:**
  - Base URL: `http://host.docker.internal:11434/v1`
- **Before running GPU jobs inside Docker:** Run `ollama stop qwen3-8b-swe` first to free all 6 GiB VRAM.

---

## Key Configurable Settings (`local_agent_config.json`)

Edit `local_agent_config.json`, then run `.\start_local_agent.ps1 -PersistEnv -CreateProfileModel` to apply.

| Category | Key Settings | Why |
|---|---|---|
| **GPU & Context** | `num_gpu: 37`, `num_ctx: 8192`, `OLLAMA_FLASH_ATTENTION: 1`, `OLLAMA_KV_CACHE_TYPE: q8_0` | Fits **100% of `qwen3:8b` on 6 GiB VRAM** (`~5.5 GiB` used) — **4× faster** than Ollama's auto-default (`42.8` vs `10.7 tok/s`). |
| **Anti-Loop & Quality** | `temperature: 0.6`, `top_p: 0.95`, `top_k: 20`, `repeat_penalty: 1.1`, `num_predict: 3072` | Prevents Qwen3 `<think>` loops and avoids mid-sentence truncation. |
| **Agent Behavior** | `system_prompt` | Enforces **clarify-first before implementing**, **zero hallucination** on flags/APIs, SWE/Data/MLOps/Cloud rigor, and step-by-step verification. |
| **Safety Guardrails** | `OLLAMA_HOST: 127.0.0.1:11434`, `max_gpu_temp_c: 85`, `min_free_ram_gb: 2.5`, `critical_free_ram_gb: 1.5`, `max_pagefile_used_mb: 6144`, `context_warn_pct: 80` | Blocks LAN exposure, prevents overheating & SSD swap thrashing, warns before silent context truncation. |

---

## Run the 5-Stage Benchmark

```powershell
.\benchmark_local_llm.ps1
# Or run without interactive low-RAM prompts:
.\benchmark_local_llm.ps1 -NonInteractive
```

Tests: **(1)** SWE Concurrency & Edge Cases, **(2)** System Design + Data Eng + MLOps + Docker/AWS, **(3)** Clarify-First & Anti-Hallucination Trap (2 fake flags), **(4)** Context Scaling (`4096 → 8192 → 16384`), **(5)** Native OpenAI `tool_calls`. Reports and answers save to `benchmark_results\`.

### Reference Results (RTX 3060 Laptop 6 GiB VRAM / Ryzen 7 5800H / 16 GB Single-Channel RAM)

| Metric | `qwen2.5-coder:14b` *(Tested & Removed)* | **`qwen3:8b` (`qwen3-8b-swe`, Selected)** |
|---|---|---|
| **Disk Footprint** | 9.0 GB | **4.87 GB** *(+ 3.36 GB Ollama = 8.23 GB total)* |
| **GPU Offload (`8192` ctx)** | 56.9% (`num_gpu=28`, `5,611 MiB`) | **100% (`num_gpu=37`, `5,533 MiB`)** |
| **With Heavy Chrome (7+ GB RAM)** | Swapped (`0.94 GB` free RAM) | **Smooth (`41.3 tok/s`, 0 MB swap growth)** |
| **Prefill / Decode (`8192` ctx)** | 401 / 3.5–3.9 tok/s | **1,338 / 36.5–41.3 tok/s (~10× faster)** |
| **Decode (`16384` ctx)** | 2.72 tok/s (`1.62 GB` free RAM) | **18.57 tok/s (`84.3%` GPU, `5.78 GB` free RAM)** |
| **GPU Temp** | 55–58°C | **58–65°C** |
| **Native OpenAI `tool_calls`** | Failed (plain text only) | **PASS** (`read_file` in `0.24s`) |
| **SWE Concurrency Code** | Introduced lock deadlock | **No deadlock**, `time.monotonic()`, `Decimal`, bounded `OrderedDict` |
| **Clarify-First & Anti-Hallucination** | — | **PASS** (caught both fake flags, asked 6 Qs, 0 premature code) |

---

## Troubleshooting & Optional Windows Tips

- **`ollama` not recognized in an already-open terminal:** Run `$env:PATH += ";$env:LocalAppData\Programs\Ollama"` once or restart your terminal/VS Code.
- **Watchdog triggers during 7+ GB Chrome sessions:** Lower `critical_free_ram_gb` from `1.5` → `0.8` in `local_agent_config.json` (`max_pagefile_used_mb` still protects against swap).
- **Optional (if you use Docker Desktop / WSL2):** Reclaim unused WSL2 disk space via Docker Desktop → **Troubleshoot → Clean / Purge data → `WSL 2`**; reclaim idle WSL2 RAM after quitting Docker via `wsl --shutdown` *(stops all active WSL sessions)*.
- **Optional (+1.5 GB RAM on AMD APU laptops):** Lower BIOS **UMA Frame Buffer Size** from `2G` → `512M`.

---

## Complete Uninstall (Step-by-Step)

### Option A — Remove Only the Model (Keeps Ollama)
```powershell
ollama rm qwen3-8b-swe
ollama rm qwen3:8b
```

### Option B — Remove Everything (Ollama, Weights, Cache & Env Vars)
```powershell
# 1. Stop Ollama
Get-Process -Name "ollama*" -ErrorAction SilentlyContinue | Stop-Process -Force

# 2. Run Ollama uninstaller (or Windows Settings -> Installed Apps -> Ollama)
& "$env:LocalAppData\Programs\Ollama\unins000.exe"

# 3. Delete model weights and app data (~8.2 GB freed)
Remove-Item "$env:USERPROFILE\.ollama" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "$env:LOCALAPPDATA\Ollama" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "$env:LOCALAPPDATA\Programs\Ollama" -Recurse -Force -ErrorAction SilentlyContinue

# 4. Remove persisted User environment variables
foreach ($v in @("OLLAMA_HOST","OLLAMA_FLASH_ATTENTION","OLLAMA_KV_CACHE_TYPE","OLLAMA_MAX_LOADED_MODELS","OLLAMA_NUM_PARALLEL")) {
    [Environment]::SetEnvironmentVariable($v, $null, "User")
}
```
