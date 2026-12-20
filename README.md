# DataLayer-CLI

**English** · [简体中文](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.zh-CN.md) · [繁體中文](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.zh-TW.md) · [日本語](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.ja.md) · [한국어](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.ko.md) · [Español](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.es.md) · [Français](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.fr.md) · [Deutsch](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.de.md) · [Português (Brasil)](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.pt-BR.md) · [Русский](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.ru.md) · [العربية](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.ar.md) · [हिन्दी](https://github.com/leeeboo/DataLayer-CLI/blob/main/README.hi.md)

Turn FIT/GPX activity data into transparent telemetry overlays or finished videos. Export DataLayer Studio `.dlsproj` projects from your terminal. The command is `overlay`.

**[Open the data overlay editor](https://leeeboo.github.io/DataLayer-CLI/?lang=en)** — Create, import and edit layouts in your browser; preview them with your own FIT/GPX activity, trim the range on a timeline and export a silent transparent HEVC video (up to 4K landscape or portrait, 23.976–60 fps). You can also download a layout preset `.dlspreset` for `--layout-preset`. Files stay in your browser.

## Install

Download the matching archive and its `.sha256` checksum from [Releases](https://github.com/leeeboo/DataLayer-CLI/releases/latest), verify the checksum, then extract.

| System | Archive ending |
| --- | --- |
| macOS 13+ / Apple Silicon | [macOS-arm64.zip](https://github.com/leeeboo/DataLayer-CLI/releases/download/v0.1.3/DataLayer-CLI-v0.1.3-macOS-arm64.zip) |
| Windows 10 1903+ / Windows 11 / x86_64 | [Windows-x86_64.zip](https://github.com/leeeboo/DataLayer-CLI/releases/download/v0.1.3/DataLayer-CLI-v0.1.3-Windows-x86_64.zip) |
| Ubuntu 24.04 / x86_64 | [Linux-x86_64.tar.gz](https://github.com/leeeboo/DataLayer-CLI/releases/download/v0.1.3/DataLayer-CLI-v0.1.3-Linux-x86_64.tar.gz) |

The macOS binary is signed and notarized. No extra runtime installation is needed.

From **v0.1.1**, Windows/Linux archives include Swift, FFmpeg, Cairo/Pango and DejaVu fonts. **No compiler or runtime installation is required.** [Setup guide](https://github.com/leeeboo/DataLayer-CLI/blob/main/docs/INSTALL.md)

Add the executable’s folder to `PATH`. Without that, replace `overlay` below with `./overlay` on macOS/Linux or `.\overlay.exe` in Windows PowerShell.

```sh
overlay --help
```

## Help language

`-h` and `--help` support all 12 documentation languages. Help follows the system or terminal language and falls back to English. Use `--language CODE` (or `--language=CODE`) to override it; the option may appear before or after `--help`. Runtime logs and error summaries remain English.

```sh
overlay --help
overlay --language en -h
```

`en, zh-CN, zh-TW, ja, ko, es, fr, de, pt-BR, ru, ar, hi`

## Quick start

Create a transparent overlay from an activity:

```sh
overlay --fit "activity.fit" --codec prores-4444 --output "overlay.mov"
```

Burn telemetry into a video, keeping its audio:

```sh
overlay --fit "activity.gpx" --video "video.mov" --export-mode video --codec h264 --output "finished.mov"
```

Export a saved GUI project using its export settings:

```sh
overlay --timeline-project "project.dlsproj" --output "result.mov"
```

## Useful options

- `--sync-video 12 --sync-fit 45` (FIT/GPX): align video 12s with activity 45s.
- `--width 1920 --height 1080 --fps 30`: set output dimensions and frame rate; dimensions must be even, from 2 to 16384.
- `--layout-preset "layout.dlspreset"`: use a `.dlspreset` layout preset with FIT/GPX input.
- `--force`: replace existing outputs; input files are always protected.

Run `overlay --help` for bitrate, units, time zones, trimming and `--inspect` (metadata without rendering).

## Codecs

- **H.264 / HEVC** (`h264`, `hevc`): finished video with source audio.
- **ProRes 4444** (`prores-4444`): transparent overlays on all three platforms.
- **HEVC Alpha** (`hevc-alpha`): macOS only, when supported by the system/encoder. Windows/Linux reject it without falling back to an opaque format.

Transparent overlays have no audio track.

## Good to know

- Projects restore saved export settings. Explicit CLI options override the corresponding settings.
- When moving a project, keep its media in the same relative folder layout. Apple bookmarks still depend on macOS file-access permissions.
- Saved weather is restored from the project cache; the CLI does not fetch new weather.
- Windows/Linux use software encoding and substitute fonts. Text, shadows, antialiasing and Alpha edges can differ from macOS.

## Build and contribute

[Development guide (English)](https://github.com/leeeboo/DataLayer-CLI/blob/main/CONTRIBUTING.md)

MITNC-1.0 — see [license text](https://github.com/the-shop/mitnc/blob/main/LICENSE) and third-party notices in [NOTICE.md](NOTICE.md).

The macOS/iOS apps and CLI share one Core. The GUI is maintained separately under its existing license.
