# Ollama <-> LM Studio Model Linker v1.0
**One download. Both apps. Zero waste. — PowerShell | Windows · Linux · macOS**

Type a model name, it downloads once through Ollama, and hard-links the weight file into a path LM Studio can read — same bytes on disk, both apps see it, nothing downloaded twice.

---

## Why this exists

Ollama and LM Studio both run GGUF models, but they don't store them the same way:

- **Ollama** stores every model as a hash-named blob (`blobs/sha256-...`, no extension) plus a JSON manifest — great for dedup, unreadable to anything else.
- **LM Studio** expects a normal `publisher\model\file.gguf` layout it can scan and display.

Point both apps at the same folder and they still can't see each other's models — Ollama can't parse LM Studio's files, LM Studio can't parse Ollama's blobs. The usual fix is downloading the same multi-GB file twice. This tool avoids that: it pulls once via Ollama, then creates an **NTFS hard link** — a second filename pointing at the exact same data on disk — in an LM-Studio-readable path. `fsutil hardlink list` on the blob shows both names; disk usage doesn't double.

**One thing linking can't fix:** Ollama's runtime is a private fork of llama.cpp and has shipped architecture support it never upstreamed — most notably vision models (`mllama` / Llama 3.2 Vision). The link will always succeed since it's just a filesystem operation, but LM Studio's own llama.cpp engine can still refuse to load the result with "unknown model architecture." This tool reads each model's GGUF header directly and flags that risk before you go looking for a bug that isn't one — see Options 1, 2, 3, and 4 below.

---

## Requirements

- Ollama installed ([ollama.com/download](https://ollama.com/download)) — used for the actual downloading
- LM Studio installed ([lmstudio.ai](https://lmstudio.ai)) — optional, only needed if you want the link target to be useful
- **Windows**: PowerShell 5.1+ (built-in)
- **Linux / macOS**: PowerShell 7+ (`pwsh`) — script uses `model-linker.sh` to launch it
- Hard links require the Ollama models folder and the LM Studio downloads folder to be **on the same drive/volume**. Different folders are fine; different drives are not.

---

## How to Run

### Windows
```powershell
powershell -ExecutionPolicy Bypass -File ".\model-linker.ps1"
```
or, to allow local scripts permanently for your account:
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
.\model-linker.ps1
```

### Linux / macOS
```bash
bash model-linker.sh
```

---

## Menu Overview

```
  MAIN MENU

    [1]  Pull & Link             Download via Ollama, hard-link for LM Studio
    [2]  Link Existing Model     Already pulled — just create the link
    [3]  List Models & Status    See what's installed and what's linked
    [4]  Repair Links            Re-link anything missing across all models
    [5]  Remove Model            Delete from Ollama + LM Studio, free space
    [6]  Settings Check          Doctor: paths, drives, disk space, GPU
    [0]  Exit
```

Type **Q** at any prompt inside a flow to cancel and return to this menu.

---

## Option Details

---

### [1] Pull & Link — Download once, use in both apps

**What it does:** Downloads a model through `ollama pull`, locates its manifest, identifies the actual weight blob (not the template/license/params/system metadata layers), and hard-links it into an LM-Studio-style path.

**Steps it walks you through:**
1. Model name — accepts Ollama library names (`llama3.2`), tagged versions (`qwen2.5:1.5b`), or any Hugging Face GGUF repo (`hf.co/mradermacher/Foo-GGUF:Q4_K_M`)
2. Confirmation showing exactly where Ollama will pull to and where the LM Studio link will land

**Handles automatically:**
- Starts the Ollama server if it isn't already running
- Low free-space warning before pulling (models are typically 1-8+ GB)
- If the model name doesn't map to the expected manifest path (unusual registry layout), falls back to searching every manifest for a match, and lets you pick if there's more than one candidate
- Multi-part GGUF models (rare, split across several weight-layer blobs) — links all parts, numbered
- Cross-volume detection — refuses to attempt a hard link across drives and tells you why, instead of silently failing
- After linking, reads the GGUF header's `general.architecture` field and flags whether LM Studio's engine is likely to accept it — see the architecture-compatibility note below

**Sample problem it solves:**
> *"I want to try `hf.co/mradermacher/VibeThinker-3B-GGUF:Q4_K_M` in both Ollama (for scripting) and LM Studio (for a GUI), but I don't want to burn my data cap downloading 2GB twice."*
- Run option 1, paste the model name — one download, both apps can load it.

---

### [2] Link Existing Model — No download, just link

**What it does:** For anything already pulled via plain `ollama pull` outside this tool. Skips downloading, jumps straight to picking the model and creating the link.

**Steps it walks you through:**
1. Numbered list of every installed Ollama model
2. Confirmation, then linking

**Sample problem it solves:**
> *"I already had a bunch of models in Ollama before I found this tool. I don't want to re-download any of them just to get LM Studio access."*
- Run option 2 once per model — existing blobs get linked in place, nothing re-downloads.

---

### [3] List Models & Link Status

**What it does:** Shows every installed Ollama model, its size, and whether an LM Studio link currently exists for it.

**Sample problem it solves:**
> *"I've been using both apps for a while and have no idea which models are actually linked vs. Ollama-only."*
- Run option 3 for a one-screen audit.

---

### [4] Repair Links — Fix missing or broken links in bulk

**What it does:** Scans every installed model and creates any LM Studio link that's missing. Already-correct links are left untouched — safe to run repeatedly.

**Sample problems it solves:**
> *"I pulled 5 models straight through `ollama pull` this week and forgot to link any of them."*
- Run option 4 once — all 5 get linked in one pass.

> *"LM Studio's model folder got moved/reinstalled and the old links are gone."*
- Option 4 recreates every link against the current LM Studio downloads folder.

---

### [5] Remove Model — Clean removal from both apps

**What it does:** Because the two copies are hard-linked to the same bytes, deleting only the Ollama side (`ollama rm`) does **not** free any disk space while the LM Studio link file still exists — the data survives until every link to it is gone, same as any hard link. This option removes both sides together so space is actually reclaimed, and requires typing `DELETE` to confirm.

**Sample problem it solves:**
> *"I ran `ollama rm` on a model to free up space and my drive didn't change at all."*
- That's the hard-link behavior working as designed — the LM Studio link was still holding the data alive. Option 5 removes both, verified to actually free the space (tested: blob confirmed gone from disk after both links are removed).

---

### [6] Settings Check — Doctor

**What it does:** A single diagnostics screen: Ollama install/running status and version, resolved models folder (and *how* it was resolved — see note below), LM Studio's configured downloads folder, whether they match, whether they're on the same drive (hard-link viability), free disk space, and the GPU Ollama detected (name + VRAM), if any.

**Note on path resolution:** Ollama's desktop app lets you set a custom "Models Location" in its GUI settings — but that setting is injected directly into the server process it spawns, and is **never written to the Windows registry or any persisted environment variable**. A plain `[Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'User')` check misses it entirely. This tool checks, in order: the current session's env var, persisted User env var, persisted Machine env var, and — if none of those are set — parses the running server's own log for the config it actually started with. Only after all of that fails does it assume the documented default (`~/.ollama/models`). Option 6 shows you exactly which of these it used, so you're never guessing.

**Sample problem it solves:**
> *"Linking keeps failing and I don't know why."*
- Run option 6 first — it'll tell you immediately if the two apps' folders are on different drives (hard links can't cross volumes) or if free space is critically low.

---

## Architecture compatibility check

Options 1, 2, 3, and 4 all read each GGUF's `general.architecture` header directly (a few KB streamed off the front of the file — instant even on a multi-GB model) and sort it into one of three buckets:

| Bucket | Meaning |
|---|---|
| **Good** (green) | On the known-good list (llama, qwen2/3, gemma/2/3, mistral, mixtral, phi2/3, deepseek2, and other mainstream text architectures) — commonly supported by both engines. |
| **Risky** (red) | On the known-risky list (`mllama`, `llava`, `clip`, `llama4`) — confirmed cases of Ollama supporting an architecture that llama.cpp-based engines, including LM Studio, commonly don't. The link is still created — this is a heads-up, not a block. |
| **Unknown** (yellow) | Not on either list. Architecture support shifts on both sides regularly, so this isn't a red flag — it means "verify it loads before relying on it," nothing more. |

This can't be a complete or permanently accurate list — model architectures and engine support both move fast. Treat "Risky"/"Unknown" as "check LM Studio actually opened it," not as "this will definitely fail." "Good" isn't a guarantee either, just the safest bet available.

**Where you'll see it:**
- Options 1 & 2 print it right after a successful link
- Option 3 adds an `ARCH` column to the model list, color-coded
- Option 4 lists any risky architecture found during a bulk repair

---

## Tips

- Hard links only work within the **same drive** — if you ever move LM Studio's downloads folder to a different volume than Ollama's models folder, linking will stop working and Option 6 will tell you exactly that.
- Option 3 is free to run any time — it never modifies anything, just reports.
- Removing a model through Ollama's own CLI/GUI instead of Option 5 will leave the LM Studio link (and the disk space) behind — use Option 5 when you actually want space back.
- The weight blob is identified by manifest `mediaType: application/vnd.ollama.image.model` specifically, not by picking "the biggest file" — this avoids ever linking a license/template/params metadata layer by mistake.
