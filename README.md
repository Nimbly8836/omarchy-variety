# Omarchy Variety

A **Variety-inspired** multi-source wallpaper rotator, gallery browser, and fullscreen lightbox for the [Omarchy](https://omarchy.org) desktop shell (Quickshell).

一款面向 [Omarchy](https://omarchy.org) 桌面的 **Variety 风格**多图源壁纸插件：支持快捷轮换、图库缩略图浏览、全屏高清预览与图形化配置。

![Omarchy Variety Demo](preview.gif)

## Features / 功能特性

- **Bar Quick Panel / 状态栏快捷面板**
  - Left-click: compact quick-control popup with centered transport controls (`Favorite / Prev / Pause / Next / Block`), interval presets (`5m / 15m / 30m / 1h / 3h`), random/sequential order, random interval toggle, and source toggles.
  - Right-click: next wallpaper immediately · Middle-click: pause/resume rotation.
- **Standalone Gallery, Settings & Fullscreen Lightbox / 独立图库、设置与全屏预览**
  - Regular Hyprland window for the 3-column thumbnail grid with infinite scroll, search, source filtering (`All`, `Local`, `Immich`, `Wallhaven`, `Bing`, `Favorites`), and on-demand high-res preview when clicking any image.
  - Centered Settings modal with draggable interval slider (`1–180m`), hidden click-to-type custom minutes input (`1–1440m`), preset buttons, and a Random time toggle.
  - **Fullscreen Lightbox** (`Space` or click preview): loads full resolution on demand with `←` / `→` / `Enter` / `Esc` navigation.
- **Multi-Source Support / 多图源支持**
  - **Local folders** (current Omarchy theme backgrounds + custom directories)
  - **Immich** (API key stored in a dedicated `0600` file via `stdin`, or album shared links; optional landscape-only & preview/original toggle)
  - **Wallhaven** (sorting + custom search query)
  - **Bing Daily** (UHD wallpapers)
- **Safe & Native / 原生安全集成**
  - Applies wallpapers via `omarchy-theme-bg-set`, follows Omarchy themes and languages (`en`, `zh-CN`).
  - Blocking a wallpaper only adds it to the local blocklist — original local files and remote Immich assets are never deleted.

## Dependencies / 依赖

- **Omarchy** desktop shell (`omarchy-shell` / Quickshell, `omarchy-theme-bg-set`)
- **Python 3** (`/usr/bin/python3`, standard library only — no third-party Python packages or elevated privileges required)

## Install / 安装

```bash
omarchy plugin add https://github.com/Nimbly8836/omarchy-variety.git --enable
```

If updating an already-loaded copy, restart the shell so QML picks up fresh components:

```bash
omarchy plugin update wallflow.wallpaper --yes
omarchy restart shell
```

## Uninstall / 卸载

```bash
omarchy plugin remove wallflow.wallpaper
```

Optionally remove saved configuration, state, and image cache (favorites under `~/Pictures/Wallpapers/Favorites/` are left untouched):

```bash
rm -rf ~/.config/omarchy-variety ~/.local/state/omarchy-variety ~/.cache/omarchy-variety
```

## Optional Hyprland Keybinding / 可选快捷键

Add to `~/.config/hypr/bindings.lua`:

```lua
o.bind("SUPER + ALT + W", "Next wallpaper", "/usr/bin/python3 ~/.config/omarchy/plugins/wallflow.wallpaper/scripts/variety.py next")
```

## Data Paths / 数据目录

| Purpose | Path |
| --- | --- |
| User configuration | `~/.config/omarchy-variety/config.json` |
| Immich API key (`0600`) | `~/.local/state/omarchy-variety/immich.key` |
| Runtime state & blocklist | `~/.local/state/omarchy-variety/state.json` |
| Image & thumbnail cache | `~/.cache/omarchy-variety/` |
| Favorites | `~/Pictures/Wallpapers/Favorites/` |

## License

[MIT](LICENSE)
