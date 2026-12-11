# mpv configuration

> The macOS configuration is the base, with portable Windows features adapted for Apple M4, 16 GiB, 4K/60 Hz displays, and mpv 0.42+.
>
> 中文版： [README.md](README.md)

---

## ✨ Features

| Area | Details |
|---|---|
| **Renderer** | `gpu-next`, using Vulkan via Metal on macOS; high-quality scaling, automatic SDR 8-bit debanding, and display-dependent HDR output |
| **HW decode** | VideoToolbox first on macOS; safe automatic selection on other platforms |
| **Fonts** | Subtitles / danmaku / stats use **LXGW WenKai Mono Medium**; UI & menus use **Source Han Sans SC Medium** (uosc reads `osd-font`) |
| **Subtitles** | Warm white `#FFF1E6` text + moderate dark outline, readability first |
| **OSC** | [uosc](https://github.com/tomasklaen/uosc) modern control bar + context menu, Simplified Chinese UI |
| **Danmaku** | [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku), DanDanPlay source |
| **Online subs** | [sub-assrt](https://github.com/Sorrow446/mpv-sub-assrt) subtitle search |
| **Upscaling** | The 12 original Anime4K shortcuts plus on-demand FSR, FSRCNNX, NNEDI3, ACNet, RAVU, ArtCNN and SSIM |
| **Interpolation** | Off / Film / Anime / Ultra-smooth; off by default |
| **Bookmarks and previews** | [Visual Bookmark v0.2.1](https://github.com/PiliPili-Squad/mpv-visual-bookmark/releases/tag/v0.2.1) and [Stream Cache v0.2.0](https://github.com/PiliPili-Squad/mpv-stream-cache/releases/tag/v0.2.0) provide timeline bookmarks, local/shared-cache thumbnails and next-episode prefetch |
| **Utilities** | History, recent files, auto-loading, clipboard, native open dialogs, a floating window, network speed, embedded subtitle export and subtitle synchronization |
| **Local state** | History and bookmarks in `files/`, resume positions under `watch_later/`; opt in to verbose logs with `--profile=debug-log` |

---

## 📁 Layout

```
mpv/
├── mpv.conf / profiles.conf  # main settings, automatic and manual rendering presets
├── input.conf              # key & mouse bindings
├── script-opts/            # per-script options
│   ├── uosc.conf            # OSC / UI (danmaku buttons)
│   ├── console.conf         # command console font (Source Han Sans SC Medium)
│   ├── stats.conf           # stats overlay font (LXGW Medium)
│   ├── uosc_danmaku.conf    # danmaku
│   └── thumbfast.conf       # thumbnails
├── scripts/                # Lua scripts
│   ├── interp_switch.lua    # interpolation toggle (custom)
│   ├── uosc/                # OSC control bar (upstream, don't hand-edit)
│   ├── uosc_danmaku/        # danmaku script (upstream, don't hand-edit)
│   └── visual_bookmark/ / stream-cache-proxy.lua / thumbfast.lua / utilities
├── bin/                    # ff2mpv native host; the cache daemon is installed locally
├── bootstrap-stream-cache.sh
├── shaders/                # Anime4K and portable GLSL shaders
├── fonts/                  # uosc icon / texture fonts
└── log/                    # runtime logs (git-ignored)
```

The two plugins are pinned to the releases linked above; see `licenses/`. Only the enhanced Thumbfast is loaded.

---

## ⌨️ Keybindings

### Playback
| Key | Action |
|---|---|
| `Space` / middle click | Play / pause |
| `→` / `←` | Seek ±5s |
| `Shift+→` / `Shift+←` | Seek ±60s |
| `.` / `,` | Step frame forward / back |
| `[` / `]` | Slower / faster |
| `Backspace` | Reset speed |
| `PageUp` / `PageDown` | Next / previous chapter |
| `<` / `>` | Previous / next file |

### Volume
| Key | Action |
|---|---|
| `↑` / `↓` | Volume +5 / -5 |
| `m` | Toggle mute |

### Picture / window
| Key | Action |
|---|---|
| `Ctrl+=` / `Ctrl+-` | Zoom in / out |
| `Ctrl+0` | Reset zoom |
| `Ctrl+r` | Rotate (0/90/180/270) |
| `a` | Cycle aspect ratio |
| `f` / `Enter` / double click | Toggle fullscreen |
| `Esc` | Leave fullscreen |
| `Ctrl+t` | Keep window on top |
| `Alt+z` | Cycle OSD verbosity |

### Subtitle / audio
| Key | Action |
|---|---|
| `v` | Show / hide subtitles |
| `j` / `J` | Next / previous subtitle track |
| `z` / `Z` | Subtitle earlier / later 0.1s |
| `Ctrl+←` / `Ctrl+→` | Audio earlier / later 0.1s |
| `Alt+a` | Cycle audio track |
| `Alt+f` | Search subtitles online |

### Danmaku
| Key | Action |
|---|---|
| `Ctrl+d` | Search danmaku |
| `d` | Toggle danmaku |
| `Alt+d` | Danmaku master switch |

### Screenshot / info / menu
| Key | Action |
|---|---|
| `s` | Screenshot (with subs) |
| `S` | Screenshot (no subs/OSD) |
| `i` | Toggle statistics overlay |
| Right click | Context menu |

### Anime4K / interpolation
| Key | Action |
|---|---|
| `Alt+F1`–`Alt+F6` | HQ modes A/B/C/A+A/B+B/C+A |
| `Alt+F7`–`Alt+F12` | Fast modes A/B/C/A+A/B+B/C+A |
| `Alt+Del` | Clear all shaders |
| `n` | Cycle interpolation: Off → Film → Anime → Ultra-smooth |

### Bookmarks, cache and utilities

| Key | Action |
|---|---|
| `h` / `g` / `Ctrl+g` | Bookmark grid / bookmark current position / bookmark file only |
| Right-click timeline | Add or remove a bookmark at the pointer; right-click elsewhere opens the menu |
| `Ctrl+Shift+s` / `Ctrl+Shift+t` | Shared cache stats / toggle cached-only and on-demand thumbnail fetch |
| `H` / `r` / `c` | History / recent files / clipboard menu |
| `Cmd+o` / `Cmd+Shift+o` | macOS file / folder picker |
| `F9` / `N` / `p` | Switch context menu / network speed details / floating player window |
| `Ctrl+Shift+m` | Subtitle synchronization with `alass-cli` or `ffsubsync` |
| `Cmd+s` / `Cmd+Shift+s` | Copy screenshot with / without subtitles |

mpv uses up to 256 MiB forward and 96 MiB backward demuxer cache, with a 45-second network target and 3 seconds of local read-ahead. The proxy uses up to 1 GiB of temporary disk space and prefetches the next item in two stages (16 MiB, then up to 192 MiB). Cached-only thumbnail misses do not normally fetch data, but [v0.2.0 can fetch missing edge chunks for container indexes](https://github.com/PiliPili-Squad/mpv-stream-cache/blob/v0.2.0/src/session.rs#L855-L878). Episode prefetch also requests data; `prefetch_deny_hosts` disables it for selected hosts. HLS/DASH and unproxied network streams do not produce cached-only thumbnails.

On macOS, install `mpv ffmpeg yt-dlp alass` with Homebrew; install the alternative sync engine with `uv tool install --python 3.12 ffsubsync`. For your own ASSRT API token, set `api_token` in the ignored `script-opts/sub_assrt.conf` file. Browser handoff requires the [ff2mpv extension](https://chromewebstore.google.com/detail/ff2mpv/ephjcajbkgplkjmelpglennepbpmdpjg) or a link/user script using `mpv-handler://`. The default media player is not changed.

On a fresh checkout, run `sh mpv/bootstrap-stream-cache.sh` to install the pinned, SHA-256-verified macOS cache daemon without overwriting Lua scripts or settings.
To enable local overrides, create `mpv_user.conf` and uncomment the final two lines in `mpv.conf`. Use a `[macos]` section there to override automatic hardware decoding.

Use `mpv --no-config <file>` for a clean run, `mpv --profile=benchmark <file>` to test rendering, or `mpv --profile=debug-log <file>` to write `log/mpv.log`. Compiled shaders and ICC data use the OS cache; existing playback state stays in place.

---

## 🔤 Font dependencies

| Font | Used for | Install |
|---|---|---|
| LXGW WenKai Mono | Subtitles / OSD / danmaku / stats | [LXGW/LxgwWenKai](https://github.com/lxgw/LxgwWenKai) |
| Source Han Sans SC Medium | uosc UI / menus (`osd-font`) | `brew install --cask font-source-han-sans-vf` (then instance Medium, see below) |

> Source Han Sans ships only as a variable font (VF); libass cannot select the Medium weight directly, so a static `Source Han Sans SC Medium` is instanced from the VF into `~/Library/Fonts`. To rebuild:
> ```bash
> python3 -c "from fontTools.ttLib import TTCollection; from fontTools.varLib.instancer import instantiateVariableFont as I; \
> c=TTCollection('~/Library/Fonts/SourceHanSans-VF.otf.ttc'); f=c.fonts[2]; I(f,{'wght':500},inplace=True); f.save('out.otf')"
> ```

---

## 🐧 Linux (experimental)

The base config is cross-platform thanks to `auto` detection. On Linux, apply the extra profile:

```bash
mpv --profile=linux <file>
```

For explicit hardware decoding, try `--hwdec=nvdec-copy` on NVIDIA or `--hwdec=vaapi` on Intel/AMD. The `[linux]` profile is in `profiles.conf`.

---

## 🙏 Credits

[mpv](https://mpv.io) · [uosc](https://github.com/tomasklaen/uosc) · [uosc_danmaku](https://github.com/Tony15246/uosc_danmaku) · [thumbfast](https://github.com/po5/thumbfast) · [Anime4K](https://github.com/bloc97/Anime4K) · [mpv-sub-assrt](https://github.com/Sorrow446/mpv-sub-assrt)
