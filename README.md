<div align="center">

# 🎧 Pinku Audio Ripper

**Scan every sound in any Roblox game. Preview it. Export the real audio files — in one click.**

Pinku Audio Ripper by MikePinku (github.com/pinkythegawd) — *based on Roblox Audio Logger by Edge*

[![Version](https://img.shields.io/badge/version-1.0.0-FF4FA3?style=for-the-badge&labelColor=1a1a22)](#)
[![Platform](https://img.shields.io/badge/platform-Roblox-232530?style=for-the-badge&logo=roblox&logoColor=white&labelColor=1a1a22)](#)
[![Language](https://img.shields.io/badge/language-Luau-2b6cb0?style=for-the-badge&logo=lua&logoColor=white&labelColor=1a1a22)](#)
[![License](https://img.shields.io/badge/license-MIT-3ddc84?style=for-the-badge&labelColor=1a1a22)](#LICENSE)
[![No API Key](https://img.shields.io/badge/external%20API-none-success?style=for-the-badge&labelColor=1a1a22)](#)

</div>

---

## ✨ What is it?

Pinku Audio Ripper is a single-file Luau script that scans a running Roblox place for **every Sound asset** — including streamed-in content and hidden `StringValue`/attribute carriers — lists them in a sleek draggable GUI, and exports the **actual binary audio files** (`.ogg`, `.mp3`, `.wav`) straight to your device. No external service, no API key, no accounts, no cost.

It is a modern rewrite of Edge's proven *Roblox Audio Logger*: same detection logic, same ignore list, same hash handling, same UI DNA — plus a real export pipeline the original never had.

## 🆚 Two modes, zero configuration

| | 🟣 Executor Mode | 🔵 Studio Mode |
|---|---|---|
| **Detects automatically** | `writefile` + `makefolder` + HTTP present | Missing filesystem globals |
| **Exports** | Real binary files (magic-byte detected: `OggS` → .ogg, `ID3`/`FF FB` → .mp3, `RIFF` → .wav) | URL list + `manifest.json` text to clipboard/console |
| **Output** | `workspace/PinkuAudioRipper/<placeId>/` | Console + clipboard |

The script picks its mode at startup and tells you in a toast. Nothing to configure.

## 📥 Installation

### Executor (getgenv-style environment)
1. Open your executor, attach to any Roblox game.
2. Paste the contents of [`PinkuAudioRipper.lua`](PinkuAudioRipper.lua) and **Execute**.
3. Done — the GUI mounts into CoreGui (or your executor's protected UI host).

### Roblox Studio
1. Open **Command Bar** or insert a **LocalScript** in `StarterPlayerScripts`.
2. Paste the script and run.
3. You'll get full scanning/preview/listing; export degrades to Studio Mode automatically.

> 💡 **Studio + HTTP:** if you want to test the export pipeline on a live server, enable **Game Settings → Security → Allow HTTP Requests**.

## 🕹️ Usage

| Control | What it does |
|---|---|
| **Scan All / Workspace / Lighting / SoundService** | One-shot sweeps of each scope |
| **Auto-Scan** | Live `DescendantAdded` listeners — rips sounds as they stream in |
| **Filter box** | Instant filter by name or path (250 ms debounce) |
| **☑ checkbox** | Select a row (accent = selected) |
| **Info** | Per-sound panel: Name / ID / Path + **Copy** + **Listen/Stop** (looped preview, Vol. 5) |
| **Export Sel / Export All** | Export selected or every found sound |
| **Stop** | Halt the export queue cleanly at the next job boundary |
| **Copy URLs** | Copy `assetdelivery` URLs for everything found |
| **Clear Sel / Clear All** | Trim the list |
| **Log tab** | Live activity + error stream |

### Where do my files go?

```
workspace/
└── PinkuAudioRipper/
    └── <placeId>/
        ├── 9118823108_lobby_theme.ogg
        ├── 1837879082_victory_jingle.mp3
        ├── ...                     ← one file per sound, id-prefixed (no collisions)
        ├── manifest.json           ← id, soundId, path, filename, bytes, status
        └── urls.txt                ← direct assetdelivery URLs
```

## 🛠️ Features

- 🔍 **Deep collection** — `Sound` instances, `StringValue`/`AudioId` carriers, attribute-based IDs, `SoundGroup` attributes; `rbxassetid://`, bare-numeric, and `?id=` URL formats; dedupe by raw `SoundId`; engine default sounds ignored.
- 🧠 **Smart hash handling** — `&hash=` / `&0hash=` entries are flagged with a fallback icon and recorded in the manifest as `"hash-only"` (they're not fetchable by numeric ID).
- 🚦 **Polite metadata** — `GetProductInfo` lookups are cached, throttled (≤3 in flight, 200 ms spacing) and retried with backoff before falling back to instance names.
- ⚡ **Parallel export** — 4 concurrent workers (configurable), 250 ms → 4 s backoff ladder on 429/5xx, live progress bar with `done / total / failed`, and a clean **Stop**.
- 🛡️ **Bulletproofing** — `pcall` around every yield, HTTP call, filesystem and API call; full connection cleanup on close; no globals.
- 🎛️ **Tunable** — every knob lives in the `CONFIG` table at the top of the file.

## ⚙️ Configuration highlights

```lua
local CONFIG = {
    DownloadConcurrency = 4,     -- parallel export workers
    MaxEntries          = 5000,  -- list cap (one-time warning toast)
    ProductInfoMaxInFlight = 3,  -- metadata throttle
    NameTruncateLen     = 60,    -- filename basename cap
    RetryBackoffMs      = { 250, 500, 1000, 2000, 4000 },
    OutputRoot          = "PinkuAudioRipper",
    -- …and more — see the CONFIG banner in the source
}
```

## ❓ FAQ

<details>
<summary><b>Is this an exploit?</b></summary>
The script only reads asset IDs that the game client already has and downloads them from Roblox's own public asset-delivery endpoint — the same request your client makes when playing the sound. It does not bypass any access control. Respect Roblox's ToS and creators' copyright: don't redistribute audio you don't own.
</details>

<details>
<summary><b>Why do some entries show the fallback icon?</b></summary>
Those are hash-based IDs (<code>&amp;hash=…</code>). Roblox doesn't resolve them through the numeric asset API, so they're kept in the list and manifest as <code>"hash-only"</code> instead of failing silently.
</details>

<details>
<summary><b>Export stopped halfway — what now?</b></summary>
Everything already downloaded is on disk and the manifest reflects exactly what was processed. Hit <b>Export All</b> again; id-prefixed filenames never overwrite your previous files.
</details>

<details>
<summary><b>A .dat file appeared in my export folder</b></summary>
The server returned bytes with an unrecognized container header. The data is still saved — rename the extension manually if you can identify it.
</details>

## 📜 Credits & lineage

> **Pinku Audio Ripper** by [MikePinku](https://github.com/pinkythegawd) — based on **Roblox Audio Logger by Edge**.

Edge's original tool pioneered the detection logic, ignore list, hash handling, and UI interaction model that this script preserves and credits. The binary export pipeline, throttled metadata resolution, concurrency control, and robustness work are new in Pinku Audio Ripper.

## 📄 License

Released under the [MIT License](LICENSE). Use responsibly.

<div align="center">
<sub>Made with 💖 by <b>MikePinku</b> — if this tool saved you time, a ⭐ on the repo means a lot.</sub>
</div>
