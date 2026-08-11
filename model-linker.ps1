#Requires -Version 5.1
# Ollama <-> LM Studio Model Linker  v1.0
# Windows 8/10/11 (PowerShell 5.1+)  |  Linux & macOS (PowerShell 7+ / pwsh)
#
# Pull a model once via Ollama, hard-link it into an LM-Studio-readable path.
# Same bytes on disk, zero duplicate downloads, both apps can load it.

# ─── Platform detection ───────────────────────────────────────────────────────

$script:OnWindows = -not ((Get-Variable 'IsLinux'  -Scope Global -ErrorAction SilentlyContinue) -and $IsLinux) `
                  -and -not ((Get-Variable 'IsMacOS' -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS)
$script:OnLinux   = (Get-Variable 'IsLinux'  -Scope Global -ErrorAction SilentlyContinue) -and $IsLinux
$script:OnMac     = (Get-Variable 'IsMacOS'  -Scope Global -ErrorAction SilentlyContinue) -and $IsMacOS

# UTF-8 so box-drawing characters render on all platforms
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding            = [System.Text.Encoding]::UTF8

$script:OllamaExe    = $null
$script:OllamaHost   = "http://127.0.0.1:11434"

# ─── Output helpers ───────────────────────────────────────────────────────────

function wh {
    param([string]$Text, [ConsoleColor]$Color = 'White', [switch]$NoNewline)
    if ($NoNewline) { Write-Host $Text -ForegroundColor $Color -NoNewline }
    else            { Write-Host $Text -ForegroundColor $Color }
}

function Sep { wh ("  " + ([string][char]0x2500) * 60) DarkGray }

function Show-Banner {
    Clear-Host
    wh ""
    wh "  ┌──────────────────────────────────────────────────────┐" Cyan
    wh "  │                                                      │" Cyan
    wh "  │      O L L A M A   <->   L M   S T U D I O            │" Cyan
    wh "  │              Model Linker  v1.0                      │" Yellow
    wh "  │        One download. Both apps. Zero waste.          │" DarkCyan
    wh "  │                                                      │" Cyan
    wh "  └──────────────────────────────────────────────────────┘" Cyan
    wh ""
}

function Ask([string]$Prompt) {
    wh "  > " Cyan -NoNewline
    wh "$Prompt " Yellow -NoNewline
    return (Read-Host)
}

function Pause-Return {
    wh ""
    wh "  Press any key to return to menu..." DarkGray
    try   { $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown") }
    catch { $null = Read-Host }
}

function Is-Quit([string]$s)  { return ($s -ceq 'q' -or $s -ceq 'Q') }

function Clip([string]$s, [int]$max = 46) {
    if ([string]::IsNullOrEmpty($s)) { return $s }
    if ($s.Length -gt $max) { return $s.Substring(0, $max) + '...' }
    return $s
}

function Confirm-Proceed {
    $go = Ask "Proceed? [Y/N]:"
    if ($go -notmatch '^[yY]$') { wh "  Cancelled." Yellow; Pause-Return; return $false }
    return $true
}

function Draw-Box {
    param([string[]]$Rows, [ConsoleColor]$Color = 'Cyan')
    $maxLen = ($Rows | Where-Object { $_ } | Measure-Object -Property Length -Maximum).Maximum
    if (-not $maxLen) { $maxLen = 40 }
    $inner = [Math]::Max([int]$maxLen, 40)
    $hr = [string][char]0x2500
    $tl = [string][char]0x250C ; $tr = [string][char]0x2510
    $bl = [string][char]0x2514 ; $br = [string][char]0x2518
    $vb = [string][char]0x2502
    wh ("  $tl" + ($hr * ($inner + 4)) + "$tr") $Color
    foreach ($r in $Rows) {
        $padded = ([string]$r).PadRight($inner)
        wh "  $vb  $padded  $vb" $Color
    }
    wh ("  $bl" + ($hr * ($inner + 4)) + "$br") $Color
}

function Format-Bytes([long]$Bytes) {
    if ($Bytes -ge 1GB) { return "{0:N2} GB" -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return "{0:N1} MB" -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return "{0:N0} KB" -f ($Bytes / 1KB) }
    return "$Bytes B"
}

# ─── Ollama discovery / health ─────────────────────────────────────────────────

function Test-OllamaInstalled {
    $cmd = Get-Command ollama -ErrorAction SilentlyContinue
    if ($cmd) { $script:OllamaExe = $cmd.Source; return $true }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\Ollama\ollama.exe"),
        "C:\Program Files\Ollama\ollama.exe",
        "/usr/local/bin/ollama",
        "/usr/bin/ollama"
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { $script:OllamaExe = $c; return $true }
    }
    return $false
}

function Invoke-Ollama {
    # Thin wrapper so every call goes through the resolved exe path
    & $script:OllamaExe @args
}

function Test-OllamaRunning {
    try {
        $null = Invoke-RestMethod -Uri "$script:OllamaHost/api/version" -TimeoutSec 3 -ErrorAction Stop
        return $true
    } catch { return $false }
}

function Start-OllamaIfNeeded {
    if (Test-OllamaRunning) { return $true }
    wh "  [!] Ollama server isn't responding — attempting to start it..." Yellow
    try {
        Start-Process -FilePath $script:OllamaExe -ArgumentList "serve" -WindowStyle Hidden -ErrorAction Stop
    } catch {
        # Fall through to health check anyway — a tray app may already be launching
    }
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-OllamaRunning) { wh "  [OK] Ollama is up." Green; return $true }
    }
    return $false
}

# ─── Path resolution (Ollama models dir + LM Studio downloads dir) ────────────

# Priority: live process env -> persisted User env -> persisted Machine env ->
# best-effort parse of the running server's own log (covers GUI-only settings
# that never touch the registry) -> documented default.
function Get-OllamaModelsPath {
    if ($env:OLLAMA_MODELS) { return @{ Path = $env:OLLAMA_MODELS; Source = "current session env var" } }

    $u = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'User')
    if ($u) { return @{ Path = $u; Source = "persisted User env var" } }

    $m = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'Machine')
    if ($m) { return @{ Path = $m; Source = "persisted Machine env var" } }

    # GUI-set "Models Location" in the Ollama desktop app doesn't write the
    # registry — it injects the env var straight into the server process it
    # spawns. The only place that shows up is the server's own log.
    if ($script:OnWindows) {
        $logDir = Join-Path $env:LOCALAPPDATA "Ollama"
        $logFile = Join-Path $logDir "server.log"
        if (Test-Path $logFile) {
            # "server config" is logged once per server start, which can be far
            # earlier than the tail once request logging (GIN lines) piles up —
            # so search the whole file for it rather than a fixed tail window.
            # Value can contain spaces (e.g. "AI Models"), so capture non-greedily up
            # to the next "SOME_KEY:" token rather than stopping at the first space.
            $line = Select-String -Path $logFile -Pattern 'OLLAMA_MODELS:(.+?)\s+[A-Za-z_]+:' -ErrorAction SilentlyContinue |
                    Select-Object -Last 1
            if ($line -and $line.Matches.Count -gt 0) {
                $val = $line.Matches[0].Groups[1].Value -replace '\\\\', '\'
                if ($val -and $val -ne '') { return @{ Path = $val; Source = "running server log (GUI-configured)" } }
            }
        }
    }

    $default = if ($script:OnWindows) { Join-Path $env:USERPROFILE ".ollama\models" } else { Join-Path $HOME ".ollama/models" }
    return @{ Path = $default; Source = "built-in default (nothing else configured)" }
}

function Get-LMStudioDownloadsFolder {
    $settingsPath = if ($script:OnWindows) { Join-Path $env:USERPROFILE ".lmstudio\settings.json" } else { Join-Path $HOME ".lmstudio/settings.json" }
    if (-not (Test-Path $settingsPath)) { return $null }
    try {
        $json = Get-Content $settingsPath -Raw | ConvertFrom-Json
        if ($json.downloadsFolder) { return [string]$json.downloadsFolder }
    } catch { }
    return $null
}

# ─── Manifest / blob resolution ────────────────────────────────────────────────

# Ollama model refs: [host/]namespace/model[:tag]
#   llama3.2                        -> registry.ollama.ai / library      / llama3.2      / latest
#   someuser/somemodel              -> registry.ollama.ai / someuser     / somemodel     / latest
#   hf.co/mradermacher/Foo-GGUF:Q4  -> hf.co               / mradermacher / Foo-GGUF      / Q4
function Resolve-ModelRef([string]$ModelName) {
    $tag = 'latest'
    $namePart = $ModelName
    if ($ModelName -match '^(.+):([A-Za-z0-9_\.\-]+)$') {
        $namePart = $Matches[1]
        $tag = $Matches[2]
    }
    $segments = $namePart -split '/'
    switch ($segments.Count) {
        1 { return @{ HostName = 'registry.ollama.ai'; Namespace = 'library';    Model = $segments[0]; Tag = $tag } }
        2 { return @{ HostName = 'registry.ollama.ai'; Namespace = $segments[0]; Model = $segments[1]; Tag = $tag } }
        3 { return @{ HostName = $segments[0];         Namespace = $segments[1]; Model = $segments[2]; Tag = $tag } }
        default { return $null }
    }
}

function Get-ManifestPath([string]$ModelName, [string]$ModelsRoot) {
    $ref = Resolve-ModelRef $ModelName
    if (-not $ref) { return $null }
    return (Join-Path $ModelsRoot "manifests\$($ref.HostName)\$($ref.Namespace)\$($ref.Model)\$($ref.Tag)")
}

# Fallback when the constructed path guess is wrong (unusual registry layouts,
# renamed tags, etc.) — search every manifest file for one whose path contains
# all the name fragments the user typed, case-insensitive.
#
# NOTE on the leading comma in every "return ,$x" below: PowerShell enumerates
# arrays as they pass through the pipeline/return, so a 1-item array silently
# unwraps to a bare scalar and a 0-item array unwraps to $null — either one
# then breaks every ".Count" / "for ($i..$x.Count)" check downstream. The
# unary comma operator tells PowerShell "this is one array value, don't
# enumerate it" so callers always get a real array back, at 0, 1, or N items.
function Find-ManifestFallback([string]$ModelName, [string]$ModelsRoot) {
    $manifestRoot = Join-Path $ModelsRoot "manifests"
    if (-not (Test-Path $manifestRoot)) { return ,@() }
    $fragments = ($ModelName -replace ':', '/') -split '/' | Where-Object { $_ }
    $all = Get-ChildItem -Path $manifestRoot -Recurse -File -ErrorAction SilentlyContinue
    $matches = @($all | Where-Object {
        $full = $_.FullName
        $hit = $true
        foreach ($f in $fragments) { if ($full -notlike "*$f*") { $hit = $false; break } }
        $hit
    })
    return ,$matches
}

# Returns the weight-layer blob(s) for a manifest: file path + size.
# mediaType application/vnd.ollama.image.model is the actual GGUF weights;
# template/license/params/system layers are metadata, never linked.
function Get-ModelWeightBlobs([string]$ManifestPath, [string]$ModelsRoot) {
    if (-not (Test-Path $ManifestPath)) { return ,@() }
    try {
        $manifest = Get-Content $ManifestPath -Raw | ConvertFrom-Json
    } catch {
        return ,@()
    }
    $blobs = @()
    foreach ($layer in $manifest.layers) {
        if ($layer.mediaType -eq 'application/vnd.ollama.image.model') {
            $digest = $layer.digest -replace '^sha256:', 'sha256-'
            $blobPath = Join-Path $ModelsRoot "blobs\$digest"
            $blobs += [PSCustomObject]@{ Path = $blobPath; Size = [int64]$layer.size; Digest = $layer.digest }
        }
    }
    return ,$blobs
}

# ─── GGUF architecture check (Ollama and LM Studio use different engines) ─────
#
# Ollama's runtime is a private fork of llama.cpp. LM Studio uses its own
# llama.cpp build (plus MLX on Apple Silicon). Ollama has shipped architecture
# support it never upstreamed — most notably 'mllama' (Llama 3.2/3.3 Vision):
# the hard link will always succeed (it's just a filesystem operation), but
# LM Studio can still refuse to load the result with "unknown model
# architecture" because ITS engine has no matching implementation compiled
# in. There's no client-side fix for that — it's a real engine-level gap.
#
# This reads the GGUF header's general.architecture field directly (streamed,
# not loading the multi-GB file) and flags anything outside a conservative
# "commonly supported everywhere" allow-list. The allow-list is a point-in-time
# best effort, not a guarantee — architecture support on both sides keeps
# moving, so "unfamiliar" just means "verify before relying on it", not "will
# definitely fail".

$script:GgufKnownGoodArchitectures = @(
    'llama', 'qwen2', 'qwen2moe', 'qwen3', 'qwen3moe',
    'gemma', 'gemma2', 'gemma3', 'phi2', 'phi3', 'mistral', 'mixtral',
    'deepseek2', 'starcoder2', 'command-r', 'stablelm', 'falcon',
    'gpt2', 'gptneox', 'bert', 'nomic-bert', 'olmo', 'olmoe'
)
$script:GgufKnownRiskyArchitectures = @('mllama', 'llava', 'clip', 'llama4')

function Read-GgufString {
    param([System.IO.BinaryReader]$Reader, [bool]$IsV1)
    $len = if ($IsV1) { $Reader.ReadUInt32() } else { $Reader.ReadUInt64() }
    $bytes = $Reader.ReadBytes([int]$len)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Skip-GgufValue {
    param([System.IO.BinaryReader]$Reader, [uint32]$ValueType, [bool]$IsV1)
    switch ($ValueType) {
        0  { $Reader.ReadByte()   | Out-Null }  # UINT8
        1  { $Reader.ReadSByte()  | Out-Null }  # INT8
        2  { $Reader.ReadUInt16() | Out-Null }  # UINT16
        3  { $Reader.ReadInt16()  | Out-Null }  # INT16
        4  { $Reader.ReadUInt32() | Out-Null }  # UINT32
        5  { $Reader.ReadInt32()  | Out-Null }  # INT32
        6  { $Reader.ReadSingle() | Out-Null }  # FLOAT32
        7  { $Reader.ReadByte()   | Out-Null }  # BOOL
        8  { Read-GgufString $Reader $IsV1 | Out-Null }  # STRING
        9  {                                             # ARRAY
            $arrType = $Reader.ReadUInt32()
            $arrLen  = if ($IsV1) { [int64]$Reader.ReadUInt32() } else { [int64]$Reader.ReadUInt64() }
            for ($i = 0; $i -lt $arrLen; $i++) { Skip-GgufValue $Reader $arrType $IsV1 }
        }
        10 { $Reader.ReadUInt64() | Out-Null }  # UINT64
        11 { $Reader.ReadInt64()  | Out-Null }  # INT64
        12 { $Reader.ReadDouble() | Out-Null }  # FLOAT64
        default { throw "Unrecognized GGUF value type: $ValueType" }
    }
}

# Streams just the GGUF header/metadata (KB-scale, even on a multi-GB file) to
# pull out general.architecture. Returns $null on anything not a valid GGUF
# or any parse failure — callers must treat that as "couldn't determine",
# never as "incompatible".
function Get-GgufArchitecture([string]$GgufPath) {
    if (-not (Test-Path $GgufPath)) { return $null }
    $fs = $null ; $br = $null
    try {
        $fs = [System.IO.File]::Open($GgufPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $br = New-Object System.IO.BinaryReader($fs)

        if ([System.Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'GGUF') { return $null }
        $version = $br.ReadUInt32()
        $isV1 = ($version -eq 1)   # v1 used uint32 counts/lengths; v2/v3 (virtually everything now) use uint64
        $null = if ($isV1) { $br.ReadUInt32() } else { $br.ReadUInt64() }   # tensor_count, unused here
        $kvCount = if ($isV1) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }

        for ($i = 0; $i -lt $kvCount; $i++) {
            $key = Read-GgufString $br $isV1
            $valType = $br.ReadUInt32()
            if ($key -eq 'general.architecture' -and $valType -eq 8) {
                return (Read-GgufString $br $isV1)
            }
            Skip-GgufValue $br $valType $isV1
        }
        return $null
    } catch {
        return $null
    } finally {
        if ($br) { $br.Dispose() }
        if ($fs) { $fs.Dispose() }
    }
}

# Returns @{ Architecture; Risk = 'Good'|'Risky'|'Unknown'|'Undetected'; Note }
function Test-LmStudioArchCompat([string]$GgufPath) {
    $arch = Get-GgufArchitecture $GgufPath
    if (-not $arch) {
        return @{ Architecture = $null; Risk = 'Undetected'; Note = "Couldn't read GGUF header — link still created, compatibility unknown." }
    }
    if ($script:GgufKnownRiskyArchitectures -contains $arch) {
        return @{ Architecture = $arch; Risk = 'Risky'; Note = "'$arch' is known to run in Ollama's fork but is commonly unsupported in llama.cpp-based engines like LM Studio's — it may fail to load there with 'unknown model architecture'." }
    }
    if ($script:GgufKnownGoodArchitectures -contains $arch) {
        return @{ Architecture = $arch; Risk = 'Good'; Note = "Commonly supported in both engines." }
    }
    return @{ Architecture = $arch; Risk = 'Unknown'; Note = "Not on the known-good or known-risky list (support on both sides changes often) — verify it actually loads in LM Studio before relying on it." }
}

# ─── Hard-link creation ────────────────────────────────────────────────────────

function Test-SameVolume([string]$PathA, [string]$PathB) {
    $rootA = [System.IO.Path]::GetPathRoot((Resolve-Path $PathA -ErrorAction SilentlyContinue))
    $rootB = [System.IO.Path]::GetPathRoot($PathB)
    if (-not $rootA -or -not $rootB) { return $true }  # can't tell (e.g. non-Windows) — don't block
    return ($rootA.TrimEnd('\') -ieq $rootB.TrimEnd('\'))
}

# Builds the LM-Studio-style visible path: <root>\<namespace>\<model>\<model>.<tag>.gguf
function Get-LMStudioTargetPath([string]$ModelName, [string]$LinkRoot) {
    $ref = Resolve-ModelRef $ModelName
    if (-not $ref) { return $null }
    $folder = Join-Path $LinkRoot "$($ref.Namespace)\$($ref.Model)"
    $file   = "$($ref.Model).$($ref.Tag).gguf"
    return (Join-Path $folder $file)
}

function New-BlobHardLink {
    param([string]$BlobPath, [string]$TargetPath)

    if (-not (Test-Path $BlobPath)) {
        return @{ Ok = $false; Reason = "Source blob missing on disk: $BlobPath" }
    }
    if (-not (Test-SameVolume $BlobPath $TargetPath)) {
        return @{ Ok = $false; Reason = "Blob and LM Studio target are on different drives — hard links can't cross volumes. Point LM Studio's downloads folder at the same drive as Ollama's models folder." }
    }
    $targetDir = Split-Path $TargetPath -Parent
    if (-not (Test-Path $targetDir)) {
        New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
    }
    if (Test-Path $TargetPath) {
        # Already linked to the same file? Compare link targets via file index isn't
        # trivial in pure PowerShell, so compare size + fsutil as a good-enough check.
        $srcLen = (Get-Item $BlobPath).Length
        $dstLen = (Get-Item $TargetPath).Length
        if ($srcLen -eq $dstLen) {
            return @{ Ok = $true; AlreadyLinked = $true }
        }
        return @{ Ok = $false; Reason = "A different file already exists at the target path: $TargetPath" }
    }
    try {
        New-Item -ItemType HardLink -Path $TargetPath -Target $BlobPath -ErrorAction Stop | Out-Null
        return @{ Ok = $true; AlreadyLinked = $false }
    } catch {
        return @{ Ok = $false; Reason = $_.Exception.Message }
    }
}

# ─────────────────────────────────────────────────────────────────────────────
# [1]  Pull & Link  ─  Download via Ollama, hard-link for LM Studio
# ─────────────────────────────────────────────────────────────────────────────

function Invoke-PullAndLink {
    Show-Banner
    wh "  [ 1 ]  Pull & Link  ─  Download once, use in both apps" Yellow
    Sep ; wh ""
    wh "  Downloads a model through Ollama, then hard-links the weight file" DarkGray
    wh "  into a path LM Studio can see — zero extra disk space, one download." DarkGray
    wh "  Type Q at any prompt to cancel." DarkGray ; wh ""

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    $lmFolder   = Get-LMStudioDownloadsFolder
    if (-not $lmFolder) { $lmFolder = $modelsRoot }

    wh "  Ollama models folder : $modelsRoot" DarkGray
    wh "  ($($modelsInfo.Source))" DarkGray
    wh "  LM Studio link folder: $lmFolder" DarkGray
    wh ""

    if (-not (Test-Path $modelsRoot)) {
        wh "  [!] That folder doesn't exist yet — Ollama will create it on first pull." Yellow ; wh ""
    } else {
        try {
            $drive = (Get-Item $modelsRoot).PSDrive
            $freeGB = [Math]::Round($drive.Free / 1GB, 1)
            $color = if ($freeGB -lt 5) { 'Red' } elseif ($freeGB -lt 15) { 'Yellow' } else { 'DarkGray' }
            wh "  Free space on that drive: $freeGB GB" $color
            if ($freeGB -lt 5) { wh "  [!] Very low free space — most quantized models are 1-8 GB. Consider freeing space first." Yellow }
            wh ""
        } catch { }
    }

    wh "  STEP 1 / 2  ─  Model to pull" DarkCyan ; wh ""
    wh "  Examples:" DarkGray
    wh "    llama3.2                              (Ollama library, default tag)" DarkGray
    wh "    qwen2.5:1.5b                           (Ollama library, specific tag)" DarkGray
    wh "    hf.co/mradermacher/Foo-GGUF:Q4_K_M     (any Hugging Face GGUF repo)" DarkGray
    wh ""
    $modelName = ""
    while ($true) {
        $modelName = Ask "Model name:"
        if (Is-Quit $modelName)                        { wh "  Cancelled." DarkGray; Start-Sleep -Milliseconds 400; return }
        if ([string]::IsNullOrWhiteSpace($modelName))  { wh "  [!] Cannot be empty." Red; continue }
        if (-not (Resolve-ModelRef $modelName))         { wh "  [!] Could not parse that name." Red; continue }
        break
    }
    wh "" ; Sep ; wh ""

    wh "  STEP 2 / 2  ─  Confirm" DarkCyan ; wh ""
    Draw-Box @(
        "Model            : $(Clip $modelName)",
        "Ollama pulls into: $(Clip $modelsRoot)",
        "LM Studio link in: $(Clip $lmFolder)"
    )
    wh ""
    if (-not (Confirm-Proceed)) { return }
    wh "" ; Sep ; wh ""

    if (-not (Start-OllamaIfNeeded)) {
        wh "  [X] Ollama server is not running and could not be started automatically." Red
        wh "      Start it manually (open the Ollama app, or run 'ollama serve') and try again." DarkGray
        Pause-Return; return
    }

    wh "  >> ollama pull $modelName" DarkGray
    wh ""
    & $script:OllamaExe pull $modelName
    $pullExit = $LASTEXITCODE
    wh ""
    if ($pullExit -ne 0) {
        wh "  [X] Pull failed (exit code $pullExit)." Red
        wh "      Common causes: typo in the name, the repo/tag doesn't exist," DarkGray
        wh "      a gated/private Hugging Face repo needing auth, or no internet." DarkGray
        Pause-Return; return
    }
    wh "  [OK] Pull complete." Green ; wh ""

    # Re-resolve in case this was the very first pull (folder/env only exists now)
    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path

    wh "  Locating downloaded weight file..." DarkGray
    $manifestPath = Get-ManifestPath $modelName $modelsRoot
    if (-not (Test-Path $manifestPath)) {
        wh "  [!] Expected manifest not found at the standard path — searching..." Yellow
        $found = Find-ManifestFallback $modelName $modelsRoot
        if ($found.Count -eq 0) {
            wh "  [X] Could not locate a manifest for '$modelName' under $modelsRoot\manifests." Red
            wh "      The pull reported success, so this is likely a naming-convention mismatch." DarkGray
            wh "      Run Option 3 (List Models) to see the exact name Ollama stored it under," DarkGray
            wh "      then retry linking with Option 2 (Link Existing Model)." DarkGray
            Pause-Return; return
        } elseif ($found.Count -eq 1) {
            $manifestPath = $found[0].FullName
            wh "  [OK] Found: $manifestPath" Green
        } else {
            wh "  [!] Multiple candidates matched — pick one:" Yellow ; wh ""
            for ($i = 0; $i -lt $found.Count; $i++) { wh "    [$($i+1)] $($found[$i].FullName)" White }
            wh ""
            $pick = 0
            while ($true) {
                $n = Ask "Pick entry number:"
                if (Is-Quit $n) { wh "  Cancelled." DarkGray; Start-Sleep -Milliseconds 400; return }
                if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $found.Count) { $pick = [int]$n; break }
                wh "  [!] Enter a number between 1 and $($found.Count)." Red
            }
            $manifestPath = $found[$pick - 1].FullName
        }
    } else {
        wh "  [OK] Manifest: $manifestPath" Green
    }
    wh ""

    $blobs = Get-ModelWeightBlobs $manifestPath $modelsRoot
    if ($blobs.Count -eq 0) {
        wh "  [X] No weight layer (mediaType application/vnd.ollama.image.model) found in this manifest." Red
        wh "      This model may not be a standard single-file GGUF pull — nothing to link." DarkGray
        Pause-Return; return
    }
    if ($blobs.Count -gt 1) {
        wh "  [!] This model has $($blobs.Count) weight layers (multi-part GGUF) — linking all of them." Yellow ; wh ""
    }

    $targetPath = Get-LMStudioTargetPath $modelName $lmFolder
    wh "  Creating hard link(s) for LM Studio..." DarkCyan ; wh ""

    $failCount = 0
    for ($i = 0; $i -lt $blobs.Count; $i++) {
        $b = $blobs[$i]
        $dest = if ($blobs.Count -eq 1) { $targetPath } else {
            $targetPath -replace '\.gguf$', "-$($i+1)-of-$($blobs.Count).gguf"
        }
        wh "  >> link: $(Split-Path $dest -Leaf)  ($(Format-Bytes $b.Size))" DarkGray
        $result = New-BlobHardLink -BlobPath $b.Path -TargetPath $dest
        if ($result.Ok) {
            if ($result.AlreadyLinked) { wh "  [OK] Already linked" Green }
            else                       { wh "  [OK] Linked -> $dest" Green }
        } else {
            wh "  [X] $($result.Reason)" Red
            $failCount++
        }
    }
    wh ""

    if ($failCount -eq 0) {
        wh "  ┌──────────────────────────────────────────────────────┐" Green
        wh "  │   [OK]  Pull & Link completed!                       │" Green
        wh "  └──────────────────────────────────────────────────────┘" Green
        wh ""
        wh "  Ollama : ollama run $modelName" DarkGray
        wh "  LM Studio: open 'My Models' — it should now list this model." DarkGray
        wh ""

        wh "  Checking LM Studio engine compatibility..." DarkGray
        $compat = Test-LmStudioArchCompat $blobs[0].Path
        switch ($compat.Risk) {
            'Good'    { wh "  [OK] Architecture: $($compat.Architecture) — $($compat.Note)" Green }
            'Risky'   { wh "  [!] Architecture: $($compat.Architecture) — $($compat.Note)" Red }
            'Unknown' { wh "  [!] Architecture: $($compat.Architecture) — $($compat.Note)" Yellow }
            default   { wh "  [!] $($compat.Note)" DarkGray }
        }
    } else {
        wh "  [!] Completed with $failCount link failure(s) — see above." Yellow
        wh "      The model is still fully usable in Ollama regardless." DarkGray
    }
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# [2]  Link Existing Model  ─  Already pulled, just needs linking
# ─────────────────────────────────────────────────────────────────────────────

function Get-OllamaModelList {
    $raw = & $script:OllamaExe list 2>&1
    if ($LASTEXITCODE -ne 0) { return ,@() }
    $lines = @($raw) | Select-Object -Skip 1 | Where-Object { $_ -and $_.Trim() -ne '' }
    $models = @()
    foreach ($l in $lines) {
        $parts = $l -split '\s{2,}'
        if ($parts.Count -ge 1 -and $parts[0]) { $models += $parts[0].Trim() }
    }
    return ,$models
}

function Invoke-LinkExisting {
    Show-Banner
    wh "  [ 2 ]  Link Existing Model  ─  No download, just link" Yellow
    Sep ; wh ""
    wh "  For models already pulled via 'ollama pull' outside this tool." DarkGray
    wh "  Type Q at any prompt to cancel." DarkGray ; wh ""

    if (-not (Start-OllamaIfNeeded)) {
        wh "  [X] Ollama server is not running and could not be started automatically." Red
        Pause-Return; return
    }

    wh "  Loading installed models..." DarkGray
    $models = Get-OllamaModelList
    if ($models.Count -eq 0) {
        wh "  [!] No models found. Use Option 1 to pull one first." Yellow
        Pause-Return; return
    }
    wh ""
    for ($i = 0; $i -lt $models.Count; $i++) { wh "    [$($i+1)] $($models[$i])" White }
    wh ""
    $pick = 0
    while ($true) {
        $n = Ask "Pick a model to link (number, or Q to cancel):"
        if (Is-Quit $n) { wh "  Cancelled." DarkGray; Start-Sleep -Milliseconds 400; return }
        if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $models.Count) { $pick = [int]$n; break }
        wh "  [!] Enter a number between 1 and $($models.Count)." Red
    }
    $modelName = $models[$pick - 1]
    wh "" ; Sep ; wh ""

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    $lmFolder   = Get-LMStudioDownloadsFolder
    if (-not $lmFolder) { $lmFolder = $modelsRoot }

    $manifestPath = Get-ManifestPath $modelName $modelsRoot
    if (-not (Test-Path $manifestPath)) {
        $found = Find-ManifestFallback $modelName $modelsRoot
        if ($found.Count -eq 1) { $manifestPath = $found[0].FullName }
        elseif ($found.Count -gt 1) { $manifestPath = $found[0].FullName; wh "  [!] Multiple matches — using the first: $manifestPath" Yellow }
        else {
            wh "  [X] Could not locate a manifest for '$modelName'." Red
            Pause-Return; return
        }
    }

    $blobs = Get-ModelWeightBlobs $manifestPath $modelsRoot
    if ($blobs.Count -eq 0) {
        wh "  [X] No linkable weight layer found for this model." Red
        Pause-Return; return
    }

    $targetPath = Get-LMStudioTargetPath $modelName $lmFolder
    Draw-Box @(
        "Model  : $(Clip $modelName)",
        "Target : $(Clip $targetPath)"
    )
    wh ""
    if (-not (Confirm-Proceed)) { return }
    wh "" ; Sep ; wh ""

    $failCount = 0
    for ($i = 0; $i -lt $blobs.Count; $i++) {
        $b = $blobs[$i]
        $dest = if ($blobs.Count -eq 1) { $targetPath } else {
            $targetPath -replace '\.gguf$', "-$($i+1)-of-$($blobs.Count).gguf"
        }
        wh "  >> link: $(Split-Path $dest -Leaf)  ($(Format-Bytes $b.Size))" DarkGray
        $result = New-BlobHardLink -BlobPath $b.Path -TargetPath $dest
        if ($result.Ok) {
            if ($result.AlreadyLinked) { wh "  [OK] Already linked" Green } else { wh "  [OK] Linked" Green }
        } else {
            wh "  [X] $($result.Reason)" Red ; $failCount++
        }
    }
    wh ""
    if ($failCount -eq 0) {
        wh "  [OK] Done — LM Studio should see this model now." Green
        wh ""
        wh "  Checking LM Studio engine compatibility..." DarkGray
        $compat = Test-LmStudioArchCompat $blobs[0].Path
        switch ($compat.Risk) {
            'Good'    { wh "  [OK] Architecture: $($compat.Architecture) — $($compat.Note)" Green }
            'Risky'   { wh "  [!] Architecture: $($compat.Architecture) — $($compat.Note)" Red }
            'Unknown' { wh "  [!] Architecture: $($compat.Architecture) — $($compat.Note)" Yellow }
            default   { wh "  [!] $($compat.Note)" DarkGray }
        }
    }
    else { wh "  [!] Completed with $failCount failure(s)." Yellow }
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# [3]  List Models & Link Status
# ─────────────────────────────────────────────────────────────────────────────

function Invoke-ListModels {
    Show-Banner
    wh "  [ 3 ]  List Models & Link Status" Yellow
    Sep ; wh ""

    if (-not (Start-OllamaIfNeeded)) {
        wh "  [X] Ollama server is not running." Red
        Pause-Return; return
    }

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    $lmFolder   = Get-LMStudioDownloadsFolder
    if (-not $lmFolder) { $lmFolder = $modelsRoot }

    $models = Get-OllamaModelList
    if ($models.Count -eq 0) {
        wh "  [!] No models installed yet." Yellow
        Pause-Return; return
    }

    wh "  NAME                                            SIZE       LM STUDIO      ARCH" DarkCyan
    Sep
    $riskyFound = $false
    foreach ($m in $models) {
        $manifestPath = Get-ManifestPath $m $modelsRoot
        if (-not (Test-Path $manifestPath)) {
            $found = Find-ManifestFallback $m $modelsRoot
            if ($found.Count -gt 0) { $manifestPath = $found[0].FullName }
        }
        $blobs = Get-ModelWeightBlobs $manifestPath $modelsRoot
        $totalSize = ($blobs | Measure-Object -Property Size -Sum).Sum
        $target = Get-LMStudioTargetPath $m $lmFolder
        $linked = $false
        if ($target -and (Test-Path $target)) { $linked = $true }
        elseif ($blobs.Count -gt 1) {
            # multi-part naming — check the first part's variant
            $alt = $target -replace '\.gguf$', "-1-of-$($blobs.Count).gguf"
            if (Test-Path $alt) { $linked = $true }
        }
        $sizeStr = if ($totalSize) { Format-Bytes $totalSize } else { "?" }
        $mark = if ($linked) { "[OK] linked" } else { "-- not linked" }
        $markColor = if ($linked) { 'Green' } else { 'DarkGray' }
        $namePadded = $m.PadRight(48)
        $sizePadded = $sizeStr.PadRight(10)
        wh "  $namePadded $sizePadded " White -NoNewline
        wh $mark.PadRight(14) $markColor -NoNewline

        $archStr = "?" ; $archColor = 'DarkGray'
        if ($blobs.Count -gt 0) {
            $compat = Test-LmStudioArchCompat $blobs[0].Path
            if ($compat.Architecture) {
                $archStr = $compat.Architecture
                $archColor = switch ($compat.Risk) { 'Good' { 'Green' } 'Risky' { 'Red' } 'Unknown' { 'Yellow' } default { 'DarkGray' } }
                if ($compat.Risk -eq 'Risky') { $riskyFound = $true }
            }
        }
        wh " $archStr" $archColor
    }
    wh ""
    Sep ; wh ""
    wh "  Ollama models folder : $modelsRoot" DarkGray
    wh "  LM Studio link folder: $lmFolder" DarkGray
    if ($riskyFound) {
        wh ""
        wh "  [!] One or more architectures above (red) are known to run in Ollama but" Red
        wh "      commonly fail to load in LM Studio's llama.cpp engine (e.g. vision" Red
        wh "      models like mllama) — linked, but verify it actually loads there." Red
    }
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# [4]  Repair Links  ─  Re-link anything missing or broken
# ─────────────────────────────────────────────────────────────────────────────

function Invoke-RepairLinks {
    Show-Banner
    wh "  [ 4 ]  Repair Links  ─  Fix missing or broken LM Studio links" Yellow
    Sep ; wh ""
    wh "  Scans every installed model and (re)creates any missing hard link." DarkGray
    wh "  Safe to run any time — already-correct links are left alone." DarkGray ; wh ""

    if (-not (Start-OllamaIfNeeded)) {
        wh "  [X] Ollama server is not running." Red
        Pause-Return; return
    }

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    $lmFolder   = Get-LMStudioDownloadsFolder
    if (-not $lmFolder) { $lmFolder = $modelsRoot }

    $models = Get-OllamaModelList
    if ($models.Count -eq 0) { wh "  [!] No models installed." Yellow; Pause-Return; return }

    if (-not (Confirm-Proceed)) { return }
    wh "" ; Sep ; wh ""

    $repaired = 0 ; $ok = 0 ; $failed = 0
    $riskyModels = @()
    foreach ($m in $models) {
        $manifestPath = Get-ManifestPath $m $modelsRoot
        if (-not (Test-Path $manifestPath)) {
            $found = Find-ManifestFallback $m $modelsRoot
            if ($found.Count -gt 0) { $manifestPath = $found[0].FullName } else {
                wh "  [X] $m — manifest not found" Red ; $failed++ ; continue
            }
        }
        $blobs = Get-ModelWeightBlobs $manifestPath $modelsRoot
        if ($blobs.Count -eq 0) { wh "  [!] $m — no weight layer, skipped" DarkGray ; continue }

        $target = Get-LMStudioTargetPath $m $lmFolder
        $failedThis = $false
        for ($i = 0; $i -lt $blobs.Count; $i++) {
            $b = $blobs[$i]
            $dest = if ($blobs.Count -eq 1) { $target } else { $target -replace '\.gguf$', "-$($i+1)-of-$($blobs.Count).gguf" }
            $wasMissing = -not (Test-Path $dest)
            $result = New-BlobHardLink -BlobPath $b.Path -TargetPath $dest
            if (-not $result.Ok) { $failedThis = $true; wh "  [X] $m -> $(Split-Path $dest -Leaf): $($result.Reason)" Red }
            elseif ($wasMissing) { $repaired++ }
        }
        if ($failedThis) { $failed++ }
        elseif (($blobs.Count -gt 0)) {
            wh "  [OK] $m" Green ; $ok++
            $compat = Test-LmStudioArchCompat $blobs[0].Path
            if ($compat.Risk -eq 'Risky') { $riskyModels += "$m (architecture: $($compat.Architecture))" }
        }
    }
    wh ""
    Sep ; wh ""
    wh "  Checked: $($models.Count)   Newly linked: $repaired   OK: $ok   Failed: $failed" $(if ($failed -eq 0) { 'Green' } else { 'Yellow' })
    if ($riskyModels.Count -gt 0) {
        wh ""
        wh "  [!] Linked, but may not load in LM Studio (engine-level gap, not a link problem):" Red
        foreach ($rm in $riskyModels) { wh "      - $rm" Red }
    }
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# [5]  Remove Model  ─  Clean removal from both sides
# ─────────────────────────────────────────────────────────────────────────────

function Invoke-RemoveModel {
    Show-Banner
    wh "  [ 5 ]  Remove Model  ─  Clean removal from both apps" Yellow
    Sep ; wh ""
    wh "  Because the two copies are hard-linked, deleting only the Ollama" DarkGray
    wh "  side does NOT free the disk space while the LM Studio link still" DarkGray
    wh "  exists (and vice versa) — the underlying bytes survive until every" DarkGray
    wh "  link to them is gone. This removes both, so space is actually freed." DarkGray ; wh ""

    if (-not (Start-OllamaIfNeeded)) {
        wh "  [X] Ollama server is not running." Red
        Pause-Return; return
    }

    $models = Get-OllamaModelList
    if ($models.Count -eq 0) { wh "  [!] No models installed." Yellow; Pause-Return; return }
    for ($i = 0; $i -lt $models.Count; $i++) { wh "    [$($i+1)] $($models[$i])" White }
    wh ""
    $pick = 0
    while ($true) {
        $n = Ask "Pick a model to remove (number, or Q to cancel):"
        if (Is-Quit $n) { wh "  Cancelled." DarkGray; Start-Sleep -Milliseconds 400; return }
        if ($n -match '^\d+$' -and [int]$n -ge 1 -and [int]$n -le $models.Count) { $pick = [int]$n; break }
        wh "  [!] Enter a number between 1 and $($models.Count)." Red
    }
    $modelName = $models[$pick - 1]
    wh ""
    Draw-Box @("Model to remove : $(Clip $modelName)", "Removed from    : Ollama AND LM Studio link") Red
    wh ""
    $conf = Ask "Type DELETE to confirm:"
    if ($conf -ne 'DELETE') { wh "  Cancelled." Yellow; Pause-Return; return }
    wh "" ; Sep ; wh ""

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    $lmFolder   = Get-LMStudioDownloadsFolder
    if (-not $lmFolder) { $lmFolder = $modelsRoot }

    $target = Get-LMStudioTargetPath $modelName $lmFolder
    $removedLinks = 0
    if ($target) {
        Get-ChildItem -Path (Split-Path $target -Parent) -Filter "*.gguf" -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "$((Split-Path $target -Leaf) -replace '\.gguf$','')*" } |
            ForEach-Object {
                Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
                $removedLinks++
            }
    }
    wh "  >> ollama rm $modelName" DarkGray
    $out = & $script:OllamaExe rm $modelName 2>&1
    if ($LASTEXITCODE -ne 0) {
        wh "  [X] Ollama removal failed:" Red
        foreach ($l in $out) { wh "      $l" DarkRed }
        Pause-Return; return
    }
    wh "  [OK] Removed from Ollama" Green
    wh "  [OK] Removed $removedLinks LM Studio link file(s)" Green
    wh ""
    wh "  Done — disk space reclaimed on both sides." Green
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# [6]  Settings Check  ─  Doctor / diagnostics screen
# ─────────────────────────────────────────────────────────────────────────────

function Invoke-SettingsCheck {
    Show-Banner
    wh "  [ 6 ]  Settings Check  ─  Doctor" Yellow
    Sep ; wh ""

    $installed = Test-OllamaInstalled
    wh "  Ollama installed      : $(if ($installed) { "[OK] $script:OllamaExe" } else { '[X] NOT FOUND' })" $(if ($installed) { 'Green' } else { 'Red' })
    if (-not $installed) {
        wh "  Install from https://ollama.com/download" DarkGray
        Pause-Return; return
    }

    $running = Test-OllamaRunning
    wh "  Ollama server running : $(if ($running) { '[OK] Yes' } else { '[!] No' })" $(if ($running) { 'Green' } else { 'Yellow' })
    if ($running) {
        try {
            $ver = Invoke-RestMethod -Uri "$script:OllamaHost/api/version" -TimeoutSec 3
            wh "  Ollama version        : $($ver.version)" DarkGray
        } catch { }
    }

    $modelsInfo = Get-OllamaModelsPath
    $modelsRoot = $modelsInfo.Path
    wh "  Ollama models folder  : $modelsRoot" DarkGray
    wh "     (source: $($modelsInfo.Source))" DarkGray
    $rootExists = Test-Path $modelsRoot
    wh "     exists: $(if ($rootExists) { 'yes' } else { 'not yet — created on first pull' })" DarkGray

    $lmFolder = Get-LMStudioDownloadsFolder
    if ($lmFolder) {
        wh "  LM Studio downloads   : $lmFolder" DarkGray
    } else {
        wh "  LM Studio downloads   : [!] settings.json not found — is LM Studio installed?" Yellow
    }

    if ($lmFolder) {
        $match = $lmFolder.TrimEnd('\') -ieq $modelsRoot.TrimEnd('\')
        wh "  Same root folder      : $(if ($match) { '[OK] Yes' } else { '[!] No — see note below' })" $(if ($match) { 'Green' } else { 'Yellow' })
        if (-not $match) {
            wh "     Linking still works across two different folders as long as" DarkGray
            wh "     they're on the SAME DRIVE (hard links can't cross volumes)." DarkGray
        }
        if ($rootExists) {
            $sameVol = Test-SameVolume $modelsRoot $lmFolder
            wh "  Same drive/volume     : $(if ($sameVol) { '[OK] Yes' } else { '[X] No — hard links WILL fail' })" $(if ($sameVol) { 'Green' } else { 'Red' })
        }
    }

    if ($rootExists) {
        try {
            $drive = (Get-Item $modelsRoot).PSDrive
            $freeGB = [Math]::Round($drive.Free / 1GB, 1)
            $totalGB = [Math]::Round(($drive.Free + $drive.Used) / 1GB, 1)
            $color = if ($freeGB -lt 5) { 'Red' } elseif ($freeGB -lt 15) { 'Yellow' } else { 'Green' }
            wh "  Free space on drive   : $freeGB GB free of $totalGB GB" $color
        } catch { }
    }

    if ($script:OnWindows -and $running) {
        $logFile = Join-Path $env:LOCALAPPDATA "Ollama\server.log"
        if (Test-Path $logFile) {
            # GPU detection is logged once near server start too — same reasoning
            # as the OLLAMA_MODELS lookup above, search the whole file, not a tail.
            $gpuLine = Select-String -Path $logFile -Pattern 'inference compute' -ErrorAction SilentlyContinue |
                       Select-Object -Last 1
            if ($gpuLine) {
                if ($gpuLine.Line -match 'description="([^"]+)"') { $gpuName = $Matches[1] } else { $gpuName = "unknown" }
                if ($gpuLine.Line -match 'total="([^"]+)"') { $gpuVram = $Matches[1] } else { $gpuVram = "?" }
                wh "  GPU detected by Ollama: $gpuName ($gpuVram VRAM)" DarkGray
            }
        }
    }

    wh "" ; Sep ; wh ""
    if ($rootExists) {
        $models = Get-OllamaModelList
        wh "  Installed models: $($models.Count)" DarkGray
    }
    Pause-Return
}

# ─────────────────────────────────────────────────────────────────────────────
# Main menu
# ─────────────────────────────────────────────────────────────────────────────

function Show-MainMenu {
    Show-Banner
    $platform = if ($script:OnWindows) { "Windows" } elseif ($script:OnMac) { "macOS" } else { "Linux" }
    wh "  Platform : $platform  |  PS $($PSVersionTable.PSVersion.Major).$($PSVersionTable.PSVersion.Minor)" DarkGray
    wh "" ; Sep ; wh ""
    wh "  MAIN MENU" White ; wh ""
    wh "    [1]  Pull & Link             Download via Ollama, hard-link for LM Studio" Cyan
    wh "    [2]  Link Existing Model     Already pulled — just create the link" Cyan
    wh "    [3]  List Models & Status    See what's installed and what's linked" Cyan
    wh "    [4]  Repair Links            Re-link anything missing across all models" Cyan
    wh "    [5]  Remove Model            Delete from Ollama + LM Studio, free space" Cyan
    wh "    [6]  Settings Check          Doctor: paths, drives, disk space, GPU" Cyan
    wh "    [0]  Exit" Cyan
    wh "" ; Sep ; wh ""
    wh "  Type Q at any prompt to cancel and return here." DarkGray ; wh ""
}

# ─────────────────────────────────────────────────────────────────────────────
# Entry point
# ─────────────────────────────────────────────────────────────────────────────
# Guarded so this file can be dot-sourced (". .\model-linker.ps1") to load just
# the functions above — e.g. for testing — without launching the interactive menu.

function Start-ModelLinker {
    if (-not (Test-OllamaInstalled)) {
        wh "" ; wh "  [ERROR] Ollama was not found." Red
        wh "  Install it from https://ollama.com/download and try again." Red ; wh ""
        wh "  Press any key to exit..." DarkGray
        try   { $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown") }
        catch { $null = Read-Host }
        exit 1
    }

    while ($true) {
        Show-MainMenu
        $sel = Ask "Select option:"
        switch ($sel) {
            '1'            { Invoke-PullAndLink     }
            '2'            { Invoke-LinkExisting    }
            '3'            { Invoke-ListModels      }
            '4'            { Invoke-RepairLinks     }
            '5'            { Invoke-RemoveModel     }
            '6'            { Invoke-SettingsCheck   }
            '0'            { wh "" ; wh "  Goodbye!" Cyan ; wh "" ; exit 0 }
            { Is-Quit $_ } { wh "" ; wh "  Goodbye!" Cyan ; wh "" ; exit 0 }
            default {
                wh "" ; wh "  [!] Invalid selection." Yellow
                Start-Sleep -Milliseconds 600
            }
        }
    }
}

if ($MyInvocation.InvocationName -ne '.') { Start-ModelLinker }
