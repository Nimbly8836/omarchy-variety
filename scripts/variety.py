#!/usr/bin/env python3
"""Variety-style multi-source wallpaper manager backend for Omarchy 4."""

import argparse
import copy
import fcntl
import getpass
import hashlib
import http.client
import json
import os
import random
import re
import shutil
import ssl
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlencode, urljoin, urlparse

APP_NAME = "omarchy-variety"
CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / APP_NAME
STATE_DIR = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / APP_NAME
CACHE_DIR = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / APP_NAME

CONFIG_PATH = CONFIG_DIR / "config.json"
STATE_PATH = STATE_DIR / "state.json"
CATALOG_PATH = STATE_DIR / "catalog.json"
IMMICH_KEY_PATH = STATE_DIR / "immich.key"
LOCK_PATH = STATE_DIR / "variety.lock"
IMAGES_CACHE_DIR = CACHE_DIR / "images"
THUMBS_CACHE_DIR = CACHE_DIR / "thumbs"

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".bmp", ".gif"}
MAX_JSON_BYTES = 2 * 1024 * 1024
MAX_IMAGE_BYTES = 25 * 1024 * 1024
MAX_THUMB_BYTES = 4 * 1024 * 1024
MAX_IMAGE_DIM = 12000
MAX_IMAGE_PIXELS = 40_000_000
MAX_THUMB_DIM = 4096
MAX_THUMB_PIXELS = 8_000_000
MAX_HISTORY = 100
MAX_CACHED_IMAGES = 60
MAX_CACHED_THUMBS = 600
CATALOG_TTL_SECONDS = 6 * 3600
RANDOM_INTERVAL_MIN = 5
RANDOM_INTERVAL_MAX = 60

DEFAULT_CONFIG = {
    "paused": False,
    "interval_minutes": 30,
    "random_interval": False,
    "random_order": True,
    "favorites_dir": str(Path.home() / "Pictures/Wallpapers/Favorites"),
    "sources": {
        "local": {
            "enabled": True,
            "include_theme_backgrounds": True,
            "folders": [str(Path.home() / "Pictures/Wallpapers")],
        },
        "immich": {
            "enabled": False,
            "url": "",
            "albums": [],
            "shared_links": [],
            "landscape_only": True,
            "use_original": False,
        },
        "wallhaven": {
            "enabled": False,
            "sorting": "toplist",
            "categories": "110",
            "purity": "100",
            "atleast": "1920x1080",
            "ratios": "16x9,16x10,21x9",
            "query": "",
        },
        "bing": {
            "enabled": True,
            "market": "zh-CN",
            "count": 8,
        },
    },
}

DEFAULT_STATE = {
    "history": [],
    "history_index": -1,
    "seq_cursor": 0,
    "blocked": [],
    "favorites": {},
    "next_switch_at": 0,
    "active_interval_minutes": 30,
    "last_error": "",
}


class HttpStatusError(RuntimeError):
    def __init__(self, code, message=""):
        super().__init__(message or f"HTTP {code}")
        self.code = code


def sanitize_text(value, limit=160):
    text = str(value or "")
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", text)
    text = text.replace("<", " ").replace(">", " ").strip()
    return text[:limit]


def atomic_write_json(path: Path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
        os.replace(tmp_path, path)
    finally:
        tmp_path.unlink(missing_ok=True)


def deep_merge(base, override):
    result = copy.deepcopy(base)
    if not isinstance(override, dict):
        return result
    for k, v in override.items():
        if isinstance(v, dict) and isinstance(result.get(k), dict):
            result[k] = deep_merge(result[k], v)
        else:
            result[k] = v
    return result


def load_config():
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    if not CONFIG_PATH.is_file():
        atomic_write_json(CONFIG_PATH, DEFAULT_CONFIG, mode=0o600)
        return copy.deepcopy(DEFAULT_CONFIG)
    try:
        loaded = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        return deep_merge(DEFAULT_CONFIG, loaded)
    except (OSError, ValueError):
        return copy.deepcopy(DEFAULT_CONFIG)


def save_config(cfg):
    atomic_write_json(CONFIG_PATH, cfg, mode=0o600)


def load_state():
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    if not STATE_PATH.is_file():
        return copy.deepcopy(DEFAULT_STATE)
    try:
        loaded = json.loads(STATE_PATH.read_text(encoding="utf-8"))
        return deep_merge(DEFAULT_STATE, loaded)
    except (OSError, ValueError):
        return copy.deepcopy(DEFAULT_STATE)


def save_state(state):
    atomic_write_json(STATE_PATH, state, mode=0o600)


def load_catalog():
    if not CATALOG_PATH.is_file():
        return {"fetched_at": {}, "items": {}}
    try:
        data = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
        if isinstance(data, dict) and isinstance(data.get("items"), dict):
            return data
    except (OSError, ValueError):
        pass
    return {"fetched_at": {}, "items": {}}


def save_catalog(catalog):
    atomic_write_json(CATALOG_PATH, catalog, mode=0o600)


def read_immich_key():
    if not IMMICH_KEY_PATH.is_file():
        return ""
    try:
        return IMMICH_KEY_PATH.read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def validate_https_url(url: str):
    parsed = urlparse(str(url or "").strip())
    if parsed.scheme != "https" or not parsed.hostname:
        raise ValueError("URL must use https://")
    return parsed


def http_fetch_bytes(url, headers=None, method="GET", body=None, timeout=15, max_bytes=MAX_JSON_BYTES, allow_redirects=False):
    current_url = url
    max_hops = 3 if allow_redirects else 0
    for hop in range(max_hops + 1):
        parsed = validate_https_url(current_url)
        port = parsed.port or 443
        target = parsed.path or "/"
        if parsed.query:
            target = f"{target}?{parsed.query}"
        req_headers = {"User-Agent": "OmarchyVariety/1.0"}
        if headers and hop == 0:
            req_headers.update(headers)
        conn = http.client.HTTPSConnection(parsed.hostname, port, timeout=timeout, context=ssl.create_default_context())
        try:
            conn.request(method, target, body=body, headers=req_headers)
            resp = conn.getresponse()
            if resp.status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                if not allow_redirects or not loc or hop >= max_hops:
                    raise HttpStatusError(resp.status, f"Redirect blocked ({resp.status})")
                next_url = urljoin(current_url, loc)
                validate_https_url(next_url)
                current_url = next_url
                continue
            if resp.status < 200 or resp.status >= 300:
                raise HttpStatusError(resp.status, f"HTTP {resp.status}")
            content_length = resp.getheader("Content-Length")
            if content_length is not None:
                try:
                    if int(content_length) > max_bytes:
                        raise ValueError(f"Response exceeds {max_bytes} bytes")
                except ValueError as exc:
                    if "exceeds" in str(exc):
                        raise
            chunks = []
            total = 0
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    raise ValueError(f"Response exceeds {max_bytes} bytes")
                chunks.append(chunk)
            return b"".join(chunks)
        finally:
            conn.close()
    raise RuntimeError("Too many redirects")


def http_fetch_json(url, headers=None, method="GET", payload=None, timeout=12, allow_redirects=False):
    req_headers = {"Accept": "application/json"}
    if headers:
        req_headers.update(headers)
    body = None
    if payload is not None:
        req_headers["Content-Type"] = "application/json"
        body = json.dumps(payload).encode("utf-8")
    raw = http_fetch_bytes(
        url,
        headers=req_headers,
        method=method,
        body=body,
        timeout=timeout,
        max_bytes=MAX_JSON_BYTES,
        allow_redirects=allow_redirects,
    )
    try:
        return json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise ValueError("Invalid JSON response") from exc


def detect_image_ext(data: bytes):
    if data.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return ".webp"
    if data.startswith((b"GIF87a", b"GIF89a")):
        return ".gif"
    if data.startswith(b"BM"):
        return ".bmp"
    return None


def parse_image_dimensions(data: bytes):
    ext = detect_image_ext(data)
    if ext == ".png":
        if len(data) < 24 or data[12:16] != b"IHDR":
            return None
        w, h = struct.unpack(">II", data[16:24])
        return (w, h) if w > 0 and h > 0 else None
    if ext == ".gif":
        if len(data) < 10:
            return None
        w, h = struct.unpack("<HH", data[6:10])
        return (w, h) if w > 0 and h > 0 else None
    if ext == ".bmp":
        if len(data) < 26:
            return None
        dib_size = struct.unpack("<I", data[14:18])[0]
        if dib_size == 12:
            w, h = struct.unpack("<HH", data[18:22])
        else:
            w, h = struct.unpack("<ii", data[18:26])
            h = abs(h)
        return (w, h) if w > 0 and h > 0 else None
    if ext == ".webp":
        if len(data) < 30:
            return None
        chunk_id = data[12:16]
        if chunk_id == b"VP8X" and len(data) >= 30:
            w = 1 + int.from_bytes(data[24:27], "little")
            h = 1 + int.from_bytes(data[27:30], "little")
            return (w, h) if w > 0 and h > 0 else None
        if chunk_id == b"VP8 " and len(data) >= 30:
            if data[23:26] != b"\x9d\x01\x2a":
                return None
            raw_w, raw_h = struct.unpack("<HH", data[26:30])
            w, h = raw_w & 0x3FFF, raw_h & 0x3FFF
            return (w, h) if w > 0 and h > 0 else None
        if chunk_id == b"VP8L" and len(data) >= 25:
            if data[20] != 0x2F:
                return None
            bits = struct.unpack("<I", data[21:25])[0]
            w = 1 + (bits & 0x3FFF)
            h = 1 + ((bits >> 14) & 0x3FFF)
            return (w, h) if w > 0 and h > 0 else None
        return None
    if ext == ".jpg":
        i = 2
        n = len(data)
        sof_markers = {
            0xC0, 0xC1, 0xC2, 0xC3,
            0xC5, 0xC6, 0xC7,
            0xC9, 0xCA, 0xCB,
            0xCD, 0xCE, 0xCF,
        }
        while i + 3 < n:
            if data[i] != 0xFF:
                return None
            while i < n and data[i] == 0xFF:
                i += 1
            if i >= n:
                return None
            marker = data[i]
            i += 1
            if marker in (0xD8, 0xD9, 0x01) or (0xD0 <= marker <= 0xD7):
                continue
            if i + 2 > n:
                return None
            seg_len = struct.unpack(">H", data[i:i + 2])[0]
            if seg_len < 2 or i + seg_len > n:
                return None
            if marker in sof_markers:
                if seg_len < 7:
                    return None
                h, w = struct.unpack(">HH", data[i + 3:i + 7])
                return (w, h) if w > 0 and h > 0 else None
            i += seg_len
        return None
    return None


def validate_downloaded_image(data: bytes, max_dim=MAX_IMAGE_DIM, max_pixels=MAX_IMAGE_PIXELS):
    ext = detect_image_ext(data)
    if not ext:
        raise ValueError("Downloaded payload is not a supported image")
    dims = parse_image_dimensions(data)
    if not dims:
        raise ValueError("Could not read image dimensions")
    w, h = dims
    if w > max_dim or h > max_dim or (w * h) > max_pixels:
        raise ValueError(f"Image dimensions {w}x{h} exceed safety limit")
    return ext


def validate_image_file(path: Path, max_bytes=MAX_IMAGE_BYTES, max_dim=MAX_IMAGE_DIM, max_pixels=MAX_IMAGE_PIXELS):
    try:
        if not path.is_file():
            return False
        size = path.stat().st_size
        if size <= 0 or size > max_bytes:
            return False
        with path.open("rb") as handle:
            head = handle.read(131072)
            dims = parse_image_dimensions(head)
            if not dims and detect_image_ext(head) == ".jpg" and size > len(head):
                rest = handle.read(max_bytes - len(head))
                dims = parse_image_dimensions(head + rest)
    except OSError:
        return False
    if not dims:
        return False
    w, h = dims
    return w <= max_dim and h <= max_dim and (w * h) <= max_pixels


def prune_image_cache():
    if not IMAGES_CACHE_DIR.is_dir():
        return
    files = sorted(
        (p for p in IMAGES_CACHE_DIR.iterdir() if p.is_file() and not p.name.startswith(".")),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    for stale in files[MAX_CACHED_IMAGES:]:
        stale.unlink(missing_ok=True)


def list_local_items(local_cfg):
    dirs = []
    if local_cfg.get("include_theme_backgrounds", True):
        theme_file = Path.home() / ".local/state/omarchy/current/theme.name"
        theme_name = theme_file.read_text(encoding="utf-8").strip() if theme_file.is_file() else ""
        if theme_name:
            dirs.append(Path.home() / ".config/omarchy/backgrounds" / theme_name)
        dirs.append(Path.home() / ".local/state/omarchy/current/theme/backgrounds")
    for folder in local_cfg.get("folders", []):
        if isinstance(folder, str) and folder.strip():
            dirs.append(Path(os.path.expanduser(folder.strip())))

    seen = set()
    items = []
    for directory in dirs:
        if not directory.is_dir():
            continue
        try:
            entries = sorted(directory.iterdir())
        except OSError:
            continue
        for entry in entries:
            if not entry.is_file() or entry.suffix.lower() not in IMAGE_EXTS:
                continue
            resolved = str(entry.resolve())
            if resolved in seen:
                continue
            seen.add(resolved)
            items.append({
                "id": "local:" + hashlib.sha256(resolved.encode("utf-8")).hexdigest()[:20],
                "source": "local",
                "title": sanitize_text(entry.stem, 100),
                "path": resolved,
            })
    return items


def fetch_immich_catalog(immich_cfg):
    base = str(immich_cfg.get("url") or "").rstrip("/")
    if not base:
        return [], "Immich URL is empty"
    try:
        validate_https_url(base)
    except ValueError:
        return [], "Immich URL must use https://"
    api_key = read_immich_key()
    shared_links = [s.strip() for s in immich_cfg.get("shared_links", []) if isinstance(s, str) and s.strip()]
    landscape_only = bool(immich_cfg.get("landscape_only", True))
    wanted_albums = {a.strip() for a in immich_cfg.get("albums", []) if isinstance(a, str) and a.strip()}

    items = []
    seen_ids = set()
    errors = []

    def add_asset(asset, album_label, share_key=None):
        aid = asset.get("id")
        if not aid or aid in seen_ids:
            return
        if asset.get("type") not in (None, "IMAGE"):
            return
        exif = asset.get("exifInfo") or {}
        w = exif.get("exifImageWidth") or 0
        h = exif.get("exifImageHeight") or 0
        if landscape_only and w and h and h > w:
            return
        seen_ids.add(aid)
        filename = asset.get("originalFileName") or aid
        items.append({
            "id": f"immich:{aid}",
            "source": "immich",
            "title": sanitize_text(Path(filename).stem, 100),
            "album": sanitize_text(album_label, 60),
            "asset_id": aid,
            "share_key": share_key or "",
        })

    if api_key:
        headers = {"x-api-key": api_key}
        try:
            albums = http_fetch_json(f"{base}/api/albums", headers=headers)
            for album in albums:
                aname = album.get("albumName", "")
                aid = album.get("id", "")
                if wanted_albums and aname not in wanted_albums and aid not in wanted_albums:
                    continue
                page = 1
                while page <= 40:
                    res = http_fetch_json(
                        f"{base}/api/search/metadata",
                        headers=headers,
                        method="POST",
                        payload={"albumIds": [aid], "type": "IMAGE", "size": 250, "page": page, "withExif": True},
                    )
                    assets = (res.get("assets") or {}).get("items") or []
                    for asset in assets:
                        add_asset(asset, aname)
                    nxt = (res.get("assets") or {}).get("nextPage")
                    if not nxt or not assets:
                        break
                    page = int(nxt)
        except Exception as exc:
            errors.append(f"Immich API: {sanitize_text(exc, 120)}")

    for link in shared_links:
        share_key = link.rstrip("/").split("/")[-1] if "/share/" in link else link
        try:
            info = http_fetch_json(f"{base}/api/shared-links/me?{urlencode({'key': share_key})}")
            album_obj = info.get("album") or {}
            aname = album_obj.get("albumName") or "Shared"
            assets = album_obj.get("assets") or info.get("assets") or []
            for asset in assets:
                add_asset(asset, aname, share_key=share_key)
        except Exception as exc:
            errors.append(f"Immich share: {sanitize_text(exc, 120)}")

    if not api_key and not shared_links:
        return [], "Immich key or shared_links not configured"
    return items, "; ".join(errors)


def fetch_wallhaven_catalog(wh_cfg):
    params = {
        "sorting": wh_cfg.get("sorting", "toplist"),
        "categories": wh_cfg.get("categories", "110"),
        "purity": wh_cfg.get("purity", "100"),
        "atleast": wh_cfg.get("atleast", "1920x1080"),
        "ratios": wh_cfg.get("ratios", "16x9,16x10,21x9"),
    }
    if wh_cfg.get("query"):
        params["q"] = str(wh_cfg["query"])
    url = f"https://wallhaven.cc/api/v1/search?{urlencode(params)}"
    data = http_fetch_json(url, timeout=15, allow_redirects=True)
    items = []
    for entry in (data.get("data") or [])[:48]:
        wid = entry.get("id")
        img_url = entry.get("path")
        if not wid or not img_url:
            continue
        thumbs = entry.get("thumbs") or {}
        items.append({
            "id": f"wallhaven:{wid}",
            "source": "wallhaven",
            "title": sanitize_text(f"Wallhaven {wid} ({entry.get('resolution', '')})", 100),
            "url": img_url,
            "thumb_url": thumbs.get("small") or thumbs.get("large") or img_url,
        })
    return items, ""


def fetch_bing_catalog(bing_cfg):
    count = max(1, min(8, int(bing_cfg.get("count", 8))))
    mkt = str(bing_cfg.get("market", "zh-CN"))
    url = f"https://www.bing.com/HPImageArchive.aspx?{urlencode({'format': 'js', 'idx': 0, 'n': count, 'mkt': mkt})}"
    data = http_fetch_json(url, timeout=12, allow_redirects=True)
    items = []
    for img in data.get("images") or []:
        urlbase = img.get("urlbase")
        if not urlbase:
            continue
        full_url = f"https://www.bing.com{urlbase}_UHD.jpg"
        thumb_url = f"https://www.bing.com{urlbase}_800x480.jpg"
        bid = img.get("hsh") or hashlib.sha256(full_url.encode()).hexdigest()[:16]
        title = img.get("title") or img.get("copyright") or "Bing Daily"
        items.append({
            "id": f"bing:{bid}",
            "source": "bing",
            "title": sanitize_text(title, 100),
            "url": full_url,
            "thumb_url": thumb_url,
        })
    return items, ""


REMOTE_FETCHERS = {
    "immich": fetch_immich_catalog,
    "wallhaven": fetch_wallhaven_catalog,
    "bing": fetch_bing_catalog,
}


def refresh_single_source(name, cfg, catalog, force=False):
    fn = REMOTE_FETCHERS.get(name)
    if not fn:
        return ""
    now = int(time.time())
    scfg = cfg["sources"].get(name, {})
    last = int((catalog.get("fetched_at") or {}).get(name, 0))
    if not force and catalog.get("items", {}).get(name) and (now - last) < CATALOG_TTL_SECONDS:
        return ""
    try:
        items, err = fn(scfg)
        if items:
            catalog.setdefault("items", {})[name] = items
            catalog.setdefault("fetched_at", {})[name] = now
            save_catalog(catalog)
        return err
    except Exception as exc:
        return f"{name}: {sanitize_text(exc, 120)}"


def refresh_catalogs(cfg, catalog, force=False):
    errors = []
    for name in REMOTE_FETCHERS:
        if not cfg["sources"].get(name, {}).get("enabled"):
            continue
        err = refresh_single_source(name, cfg, catalog, force=force)
        if err:
            errors.append(err)
    return "; ".join(errors)


def materialize_item(item, cfg):
    if item["source"] == "local":
        p = Path(item["path"])
        if not p.is_file():
            raise FileNotFoundError("Local wallpaper missing")
        if not validate_image_file(p, max_bytes=MAX_IMAGE_BYTES, max_dim=MAX_IMAGE_DIM, max_pixels=MAX_IMAGE_PIXELS):
            raise ValueError("Local wallpaper exceeds safety limit")
        return str(p)

    IMAGES_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cached = find_cached_file(IMAGES_CACHE_DIR, item["id"])
    if cached:
        try:
            Path(cached).touch()
        except OSError:
            pass
        return cached
    digest = hashlib.sha256(item["id"].encode("utf-8")).hexdigest()[:24]

    headers = {}
    if item["source"] == "immich":
        base = str(cfg["sources"]["immich"].get("url") or "").rstrip("/")
        validate_https_url(base)
        aid = item["asset_id"]
        use_orig = bool(cfg["sources"]["immich"].get("use_original", False))
        endpoint = f"/api/assets/{aid}/original" if use_orig else f"/api/assets/{aid}/thumbnail?size=preview"
        share_key = item.get("share_key")
        if share_key:
            sep = "&" if "?" in endpoint else "?"
            url = f"{base}{endpoint}{sep}{urlencode({'key': share_key})}"
        else:
            api_key = read_immich_key()
            if not api_key:
                raise RuntimeError("Immich API key missing")
            headers["x-api-key"] = api_key
            url = f"{base}{endpoint}"
        allow_redirects = False
    else:
        url = item["url"]
        allow_redirects = True

    raw = http_fetch_bytes(url, headers=headers, timeout=25, max_bytes=MAX_IMAGE_BYTES, allow_redirects=allow_redirects)
    ext = validate_downloaded_image(raw, max_dim=MAX_IMAGE_DIM, max_pixels=MAX_IMAGE_PIXELS)

    target = IMAGES_CACHE_DIR / f"{digest}{ext}"
    fd, tmp_name = tempfile.mkstemp(prefix=".img.", dir=IMAGES_CACHE_DIR)
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
        os.replace(tmp_path, target)
    finally:
        tmp_path.unlink(missing_ok=True)
    prune_image_cache()
    return str(target)


def apply_background(path: str, no_apply=False):
    if no_apply:
        return
    binary = shutil.which("omarchy-theme-bg-set") or "/usr/bin/omarchy-theme-bg-set"
    res = subprocess.run([binary, path], capture_output=True, text=True, timeout=15)
    if res.returncode != 0:
        raise RuntimeError(sanitize_text(res.stderr or res.stdout or "omarchy-theme-bg-set failed", 140))


def collect_pool(cfg, catalog, state):
    blocked = set(state.get("blocked", []))
    pool = []
    counts = {}
    if cfg["sources"]["local"].get("enabled"):
        local_items = [i for i in list_local_items(cfg["sources"]["local"]) if i["id"] not in blocked]
        counts["local"] = len(local_items)
        pool.extend(local_items)
    else:
        counts["local"] = 0

    for name in ("immich", "wallhaven", "bing"):
        if cfg["sources"][name].get("enabled"):
            items = [i for i in catalog.get("items", {}).get(name, []) if i["id"] not in blocked]
            counts[name] = len(items)
            pool.extend(items)
        else:
            counts[name] = 0
    return pool, counts


def current_entry(state):
    history = state.get("history", [])
    idx = state.get("history_index", -1)
    if 0 <= idx < len(history):
        return history[idx]
    return None


def schedule_next(cfg, state):
    if cfg.get("random_interval"):
        interval = random.randint(RANDOM_INTERVAL_MIN, RANDOM_INTERVAL_MAX)
    else:
        interval = max(1, min(1440, int(cfg.get("interval_minutes", 30))))
    state["active_interval_minutes"] = interval
    state["next_switch_at"] = int(time.time()) + interval * 60


def build_status(cfg, state, catalog):
    _, counts = collect_pool(cfg, catalog, state)
    entry = current_entry(state)
    current_path = entry.get("cached_path", "") if entry else ""
    if current_path and not validate_image_file(Path(current_path)):
        current_path = ""
    if not current_path:
        link = Path.home() / ".local/state/omarchy/current/background"
        if link.is_symlink() or link.is_file():
            try:
                resolved = link.resolve()
                if validate_image_file(resolved):
                    current_path = str(resolved)
            except OSError:
                current_path = ""
    current_title = (
        entry.get("title", "")
        if (entry and entry.get("cached_path") == current_path)
        else (Path(current_path).stem if current_path else "")
    )
    current_source = (
        entry.get("source", "")
        if (entry and entry.get("cached_path") == current_path)
        else ("local" if current_path else "")
    )
    current_id = entry.get("id", "") if (entry and entry.get("cached_path") == current_path) else ""
    favorites = state.get("favorites", {})
    immich_cfg = cfg["sources"]["immich"]
    local_cfg = cfg["sources"]["local"]
    wh_cfg = cfg["sources"]["wallhaven"]
    has_api_key = bool(read_immich_key())
    return {
        "ok": True,
        "paused": bool(cfg.get("paused", False)),
        "interval_minutes": int(cfg.get("interval_minutes", 30)),
        "random_interval": bool(cfg.get("random_interval", False)),
        "active_interval_minutes": int(state.get("active_interval_minutes") or cfg.get("interval_minutes", 30)),
        "random_order": bool(cfg.get("random_order", True)),
        "next_switch_at": int(state.get("next_switch_at", 0)),
        "current": {
            "id": sanitize_text(current_id, 120),
            "title": sanitize_text(current_title, 120),
            "source": sanitize_text(current_source, 24),
            "album": sanitize_text((entry or {}).get("album", ""), 60),
            "path": current_path if (current_path and validate_image_file(Path(current_path))) else "",
            "is_favorite": bool(current_id and current_id in favorites),
        },
        "history": {
            "index": int(state.get("history_index", -1)),
            "length": len(state.get("history", [])),
            "can_prev": int(state.get("history_index", -1)) > 0,
        },
        "sources": {
            name: bool(cfg["sources"][name].get("enabled", False))
            for name in ("local", "immich", "wallhaven", "bing")
        },
        "config": {
            "immich_url": sanitize_text(immich_cfg.get("url", ""), 200),
            "immich_albums": ", ".join(sanitize_text(x, 80) for x in immich_cfg.get("albums", []) if str(x).strip()),
            "immich_shared_links": ", ".join(sanitize_text(x, 200) for x in immich_cfg.get("shared_links", []) if str(x).strip()),
            "immich_landscape_only": bool(immich_cfg.get("landscape_only", True)),
            "immich_use_original": bool(immich_cfg.get("use_original", False)),
            "local_folders": ", ".join(sanitize_text(x, 200) for x in local_cfg.get("folders", []) if str(x).strip()),
            "local_include_theme": bool(local_cfg.get("include_theme_backgrounds", True)),
            "favorites_dir": sanitize_text(cfg.get("favorites_dir", ""), 200),
            "wallhaven_query": sanitize_text(wh_cfg.get("query", ""), 120),
            "wallhaven_sorting": sanitize_text(wh_cfg.get("sorting", "toplist"), 24),
        },
        "pool_counts": counts,
        "has_immich_key": has_api_key or bool(immich_cfg.get("shared_links")),
        "has_immich_api_key": has_api_key,
        "blocked_count": len(state.get("blocked", [])),
        "favorites_count": len(favorites),
        "last_error": sanitize_text(state.get("last_error", ""), 160),
    }


def do_next(cfg, state, catalog, no_apply=False):
    history = state.setdefault("history", [])
    idx = int(state.get("history_index", -1))
    blocked = set(state.get("blocked", []))

    # Step forward through existing history if the user previously pressed prev.
    history_err = ""
    while idx + 1 < len(history):
        idx += 1
        candidate = history[idx]
        if candidate.get("id") in blocked:
            continue
        try:
            path = materialize_item(candidate, cfg)
            candidate["cached_path"] = path
            apply_background(path, no_apply=no_apply)
            state["history_index"] = idx
            state["last_error"] = ""
            schedule_next(cfg, state)
            save_state(state)
            return build_status(cfg, state, catalog)
        except Exception as exc:
            history_err = sanitize_text(exc, 150)

    refresh_err = refresh_catalogs(cfg, catalog, force=False) or history_err
    pool, _ = collect_pool(cfg, catalog, state)
    if not pool:
        state["last_error"] = refresh_err or "No wallpapers available in enabled sources"
        save_state(state)
        return build_status(cfg, state, catalog)

    cur = current_entry(state)
    cur_id = cur.get("id") if cur else None
    candidates = [i for i in pool if i["id"] != cur_id] or pool

    if cfg.get("random_order", True):
        order = list(candidates)
        random.shuffle(order)
    else:
        cursor = int(state.get("seq_cursor", 0)) % len(pool)
        order = pool[cursor:] + pool[:cursor]

    last_err = refresh_err
    for attempt in order[:6]:
        try:
            path = materialize_item(attempt, cfg)
            apply_background(path, no_apply=no_apply)
            record = copy.deepcopy(attempt)
            record["cached_path"] = path
            history = history[: max(0, int(state.get("history_index", -1)) + 1)]
            history.append(record)
            if len(history) > MAX_HISTORY:
                history = history[-MAX_HISTORY:]
            state["history"] = history
            state["history_index"] = len(history) - 1
            if not cfg.get("random_order", True):
                try:
                    pos = next(i for i, x in enumerate(pool) if x["id"] == attempt["id"])
                    state["seq_cursor"] = (pos + 1) % len(pool)
                except StopIteration:
                    state["seq_cursor"] = (int(state.get("seq_cursor", 0)) + 1) % len(pool)
            state["last_error"] = ""
            schedule_next(cfg, state)
            save_state(state)
            return build_status(cfg, state, catalog)
        except Exception as exc:
            last_err = sanitize_text(exc, 150)

    state["last_error"] = last_err or "Failed to load wallpaper"
    save_state(state)
    return build_status(cfg, state, catalog)


def do_prev(cfg, state, catalog, no_apply=False):
    history = state.get("history", [])
    idx = int(state.get("history_index", -1))
    blocked = set(state.get("blocked", []))
    while idx > 0:
        idx -= 1
        candidate = history[idx]
        if candidate.get("id") in blocked:
            continue
        try:
            path = materialize_item(candidate, cfg)
            candidate["cached_path"] = path
            apply_background(path, no_apply=no_apply)
            state["history_index"] = idx
            state["last_error"] = ""
            schedule_next(cfg, state)
            save_state(state)
            return build_status(cfg, state, catalog)
        except Exception as exc:
            state["last_error"] = sanitize_text(exc, 150)
    save_state(state)
    return build_status(cfg, state, catalog)


def do_favorite(cfg, state, catalog):
    entry = current_entry(state)
    if not entry:
        state["last_error"] = "No current wallpaper to favorite"
        save_state(state)
        return build_status(cfg, state, catalog)
    favorites = state.setdefault("favorites", {})
    eid = entry["id"]
    if eid in favorites:
        favorites.pop(eid, None)
        state["last_error"] = ""
        save_state(state)
        return build_status(cfg, state, catalog)
    src = Path(entry.get("cached_path") or entry.get("path") or "")
    if not src.is_file():
        state["last_error"] = "Current wallpaper file missing"
        save_state(state)
        return build_status(cfg, state, catalog)
    fav_dir = Path(os.path.expanduser(cfg.get("favorites_dir") or str(Path.home() / "Pictures/Wallpapers/Favorites")))
    fav_dir.mkdir(parents=True, exist_ok=True)
    safe_stem = re.sub(r"[^A-Za-z0-9._\-\u4e00-\u9fff]+", "_", entry.get("title") or "wallpaper").strip("_")[:64] or "wallpaper"
    short_hash = hashlib.sha256(eid.encode("utf-8")).hexdigest()[:8]
    dst = fav_dir / f"{safe_stem}_{short_hash}{src.suffix.lower() or '.jpg'}"
    if not dst.exists():
        shutil.copy2(src, dst)
    favorites[eid] = str(dst)
    state["last_error"] = ""
    save_state(state)
    return build_status(cfg, state, catalog)


def do_trash(cfg, state, catalog, no_apply=False):
    entry = current_entry(state)
    if entry:
        blocked = state.setdefault("blocked", [])
        if entry["id"] not in blocked:
            blocked.append(entry["id"])
        state.get("favorites", {}).pop(entry["id"], None)
        save_state(state)
    return do_next(cfg, state, catalog, no_apply=no_apply)


def write_immich_key(key: str):
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".immich.key.", dir=STATE_DIR)
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(key + "\n")
        os.replace(tmp_path, IMMICH_KEY_PATH)
    finally:
        tmp_path.unlink(missing_ok=True)


def split_csv_list(raw):
    if isinstance(raw, list):
        return [str(x).strip() for x in raw if str(x).strip()]
    return [part.strip() for part in str(raw or "").split(",") if part.strip()]


def do_save_settings(cfg, state, catalog, no_refresh=False):
    raw_line = sys.stdin.readline()
    try:
        payload = json.loads(raw_line)
    except ValueError:
        state["last_error"] = "Invalid settings payload"
        save_state(state)
        return build_status(cfg, state, catalog)
    if not isinstance(payload, dict):
        state["last_error"] = "Settings payload must be an object"
        save_state(state)
        return build_status(cfg, state, catalog)

    immich = cfg["sources"]["immich"]
    local = cfg["sources"]["local"]
    wh = cfg["sources"]["wallhaven"]

    schedule_changed = False
    if "interval_minutes" in payload:
        try:
            minutes = max(1, min(1440, int(payload["interval_minutes"])))
        except (TypeError, ValueError):
            minutes = int(cfg.get("interval_minutes", 30))
        if minutes != int(cfg.get("interval_minutes", 30)):
            cfg["interval_minutes"] = minutes
            schedule_changed = True
    if "random_interval" in payload:
        rand_iv = bool(payload["random_interval"])
        if rand_iv != bool(cfg.get("random_interval", False)):
            cfg["random_interval"] = rand_iv
            schedule_changed = True

    if "immich_url" in payload:
        url = str(payload["immich_url"] or "").strip().rstrip("/")
        if url:
            try:
                validate_https_url(url)
            except ValueError:
                state["last_error"] = "Immich URL must start with https://"
                save_state(state)
                return build_status(cfg, state, catalog)
        immich["url"] = url
    if "immich_albums" in payload:
        immich["albums"] = split_csv_list(payload["immich_albums"])
    if "immich_shared_links" in payload:
        immich["shared_links"] = split_csv_list(payload["immich_shared_links"])
    if "immich_landscape_only" in payload:
        immich["landscape_only"] = bool(payload["immich_landscape_only"])
    if "immich_use_original" in payload:
        immich["use_original"] = bool(payload["immich_use_original"])
    if "local_folders" in payload:
        local["folders"] = split_csv_list(payload["local_folders"])
    if "local_include_theme" in payload:
        local["include_theme_backgrounds"] = bool(payload["local_include_theme"])
    if "favorites_dir" in payload:
        fav = str(payload["favorites_dir"] or "").strip()
        if fav:
            cfg["favorites_dir"] = fav
    if "wallhaven_query" in payload:
        wh["query"] = str(payload["wallhaven_query"] or "").strip()[:120]
    if "wallhaven_sorting" in payload:
        sorting = str(payload["wallhaven_sorting"] or "").strip()
        if sorting in ("toplist", "hot", "random", "date_added", "favorites"):
            wh["sorting"] = sorting

    if payload.get("clear_immich_key"):
        IMMICH_KEY_PATH.unlink(missing_ok=True)
    else:
        new_key = str(payload.get("immich_api_key") or "").strip()
        if new_key:
            write_immich_key(new_key)

    save_config(cfg)
    if schedule_changed:
        schedule_next(cfg, state)
    err = "" if no_refresh else refresh_catalogs(cfg, catalog, force=True)
    state["last_error"] = err
    save_state(state)
    return build_status(cfg, state, catalog)


def prune_dir_cache(directory: Path, limit: int):
    if not directory.is_dir():
        return
    files = sorted(
        (p for p in directory.iterdir() if p.is_file() and not p.name.startswith(".")),
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    for stale in files[limit:]:
        stale.unlink(missing_ok=True)


def find_cached_file(directory: Path, item_id: str):
    if not directory.is_dir():
        return ""
    if directory == THUMBS_CACHE_DIR:
        max_bytes, max_dim, max_pixels = MAX_THUMB_BYTES, MAX_THUMB_DIM, MAX_THUMB_PIXELS
    else:
        max_bytes, max_dim, max_pixels = MAX_IMAGE_BYTES, MAX_IMAGE_DIM, MAX_IMAGE_PIXELS
    digest = hashlib.sha256(item_id.encode("utf-8")).hexdigest()[:24]
    for ext in IMAGE_EXTS:
        candidate = directory / f"{digest}{ext}"
        if not candidate.is_file():
            continue
        if candidate.stat().st_size > 0 and validate_image_file(
            candidate, max_bytes=max_bytes, max_dim=max_dim, max_pixels=max_pixels
        ):
            return str(candidate)
        candidate.unlink(missing_ok=True)
    return ""


def materialize_thumb(item, cfg):
    if item["source"] == "local":
        p = Path(item.get("path") or "")
        return str(p) if validate_image_file(p) else ""
    existing = find_cached_file(THUMBS_CACHE_DIR, item["id"])
    if existing:
        return existing
    cached_full = find_cached_file(IMAGES_CACHE_DIR, item["id"])
    if cached_full:
        return cached_full

    headers = {}
    if item["source"] == "immich":
        base = str(cfg["sources"]["immich"].get("url") or "").rstrip("/")
        try:
            validate_https_url(base)
        except ValueError:
            return ""
        aid = item["asset_id"]
        endpoint = f"/api/assets/{aid}/thumbnail?size=thumbnail"
        share_key = item.get("share_key")
        if share_key:
            url = f"{base}{endpoint}&{urlencode({'key': share_key})}"
        else:
            api_key = read_immich_key()
            if not api_key:
                return ""
            headers["x-api-key"] = api_key
            url = f"{base}{endpoint}"
        allow_redirects = False
    else:
        url = item.get("thumb_url") or item.get("url") or ""
        if not url:
            return ""
        allow_redirects = True

    raw = http_fetch_bytes(url, headers=headers, timeout=15, max_bytes=MAX_THUMB_BYTES, allow_redirects=allow_redirects)
    try:
        ext = validate_downloaded_image(raw, max_dim=MAX_THUMB_DIM, max_pixels=MAX_THUMB_PIXELS)
    except ValueError:
        return ""
    THUMBS_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256(item["id"].encode("utf-8")).hexdigest()[:24]
    target = THUMBS_CACHE_DIR / f"{digest}{ext}"
    fd, tmp_name = tempfile.mkstemp(prefix=".thumb.", dir=THUMBS_CACHE_DIR)
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
        os.replace(tmp_path, target)
    finally:
        tmp_path.unlink(missing_ok=True)
    return str(target)


def index_all_items(cfg, catalog, state, include_disabled=False):
    blocked = set(state.get("blocked", []))
    by_id = {}
    ordered = []

    def add(item):
        iid = item.get("id")
        if not iid or iid in blocked or iid in by_id:
            return
        by_id[iid] = item
        ordered.append(item)

    if include_disabled or cfg["sources"]["local"].get("enabled"):
        for it in list_local_items(cfg["sources"]["local"]):
            add(it)
    for name in ("immich", "wallhaven", "bing"):
        if include_disabled or cfg["sources"][name].get("enabled"):
            for it in catalog.get("items", {}).get(name, []):
                add(it)
    for hist_item in reversed(state.get("history", [])):
        if hist_item.get("id") and hist_item["id"] not in blocked and hist_item["id"] not in by_id:
            by_id[hist_item["id"]] = hist_item
    return ordered, by_id


def do_list(cfg, state, catalog, source_filter="all", query="", limit=60, offset=0, force_refresh=False):
    fetch_err = ""
    if source_filter in REMOTE_FETCHERS:
        # Browsing a specific remote tab fetches it on demand even if auto-rotation is off.
        fetch_err = refresh_single_source(source_filter, cfg, catalog, force=force_refresh)
    elif source_filter in ("", "all"):
        fetch_err = refresh_catalogs(cfg, catalog, force=force_refresh)

    include_disabled = source_filter in ("local", "immich", "wallhaven", "bing", "favorites")
    ordered, by_id = index_all_items(cfg, catalog, state, include_disabled=include_disabled)
    cur = current_entry(state)
    cur_id = cur.get("id") if cur else ""
    favorites = state.get("favorites", {})
    q = sanitize_text(query, 80).lower()

    if source_filter == "favorites":
        source_items = []
        for fid, fpath in favorites.items():
            if fid in by_id:
                source_items.append(by_id[fid])
            elif Path(fpath).is_file():
                source_items.append({
                    "id": fid,
                    "source": "local",
                    "title": sanitize_text(Path(fpath).stem, 100),
                    "path": fpath,
                })
    else:
        source_items = [
            it for it in ordered
            if source_filter in ("", "all") or it.get("source") == source_filter
        ]

    rows = []
    matched_total = 0
    start = max(0, int(offset))
    cap = max(1, min(240, int(limit)))
    for item in source_items:
        hay = f"{item.get('title', '')} {item.get('album', '')} {item.get('source', '')}".lower()
        if q and q not in hay:
            continue
        idx = matched_total
        matched_total += 1
        if idx < start or len(rows) >= cap:
            continue
        if item["source"] == "local":
            local_p = Path(item.get("path", ""))
            preview = str(local_p) if validate_image_file(local_p) else ""
            full_path = preview
            needs_thumb = False
        else:
            full_path = find_cached_file(IMAGES_CACHE_DIR, item["id"])
            preview = find_cached_file(THUMBS_CACHE_DIR, item["id"]) or full_path
            needs_thumb = not bool(preview)
        rows.append({
            "id": item["id"],
            "title": sanitize_text(item.get("title", ""), 100),
            "source": sanitize_text(item.get("source", ""), 24),
            "album": sanitize_text(item.get("album", ""), 60),
            "preview_path": preview,
            "full_path": full_path,
            "needs_thumb": needs_thumb,
            "is_current": item["id"] == cur_id,
            "is_favorite": item["id"] in favorites,
        })
    source_enabled = (
        bool(cfg["sources"][source_filter].get("enabled", False))
        if source_filter in cfg["sources"]
        else True
    )
    return {
        "ok": True,
        "total": matched_total,
        "offset": start,
        "shown": len(rows),
        "has_more": (start + len(rows)) < matched_total,
        "source_enabled": source_enabled,
        "error": sanitize_text(fetch_err, 160),
        "items": rows,
    }


def do_thumbs(cfg, state, catalog):
    raw_line = sys.stdin.readline()
    try:
        wanted_ids = json.loads(raw_line)
    except ValueError:
        return {"ok": False, "thumbs": {}}
    if not isinstance(wanted_ids, list):
        return {"ok": False, "thumbs": {}}
    _, by_id = index_all_items(cfg, catalog, state, include_disabled=True)
    targets = [by_id[i] for i in wanted_ids[:18] if isinstance(i, str) and i in by_id]
    results = {}

    def fetch_one(item):
        try:
            p = materialize_thumb(item, cfg)
            return item["id"], p
        except Exception:
            return item["id"], ""

    if targets:
        with ThreadPoolExecutor(max_workers=4) as pool:
            for iid, path in pool.map(fetch_one, targets):
                if path:
                    results[iid] = path
        prune_dir_cache(THUMBS_CACHE_DIR, MAX_CACHED_THUMBS)
    return {"ok": True, "thumbs": results}


def do_preview(cfg, state, catalog, item_id):
    _, by_id = index_all_items(cfg, catalog, state, include_disabled=True)
    item = by_id.get(item_id)
    if not item:
        fav_path = state.get("favorites", {}).get(item_id)
        if fav_path and validate_image_file(Path(fav_path)):
            return {"ok": True, "id": item_id, "path": fav_path, "error": ""}
        return {"ok": False, "id": item_id, "path": "", "error": "Wallpaper not found"}
    try:
        path = materialize_item(item, cfg)
        return {"ok": True, "id": item_id, "path": path, "error": ""}
    except Exception as exc:
        return {"ok": False, "id": item_id, "path": "", "error": sanitize_text(exc, 150)}


def do_select(cfg, state, catalog, item_id, no_apply=False):
    _, by_id = index_all_items(cfg, catalog, state, include_disabled=True)
    item = by_id.get(item_id)
    if not item:
        fav_path = state.get("favorites", {}).get(item_id)
        if fav_path and Path(fav_path).is_file():
            item = {
                "id": item_id,
                "source": "local",
                "title": sanitize_text(Path(fav_path).stem, 100),
                "path": fav_path,
            }
    if not item:
        state["last_error"] = "Selected wallpaper not found"
        save_state(state)
        return build_status(cfg, state, catalog)
    try:
        path = materialize_item(item, cfg)
        apply_background(path, no_apply=no_apply)
        record = copy.deepcopy(item)
        record["cached_path"] = path
        history = state.setdefault("history", [])
        history = history[: max(0, int(state.get("history_index", -1)) + 1)]
        history.append(record)
        if len(history) > MAX_HISTORY:
            history = history[-MAX_HISTORY:]
        state["history"] = history
        state["history_index"] = len(history) - 1
        state["last_error"] = ""
        schedule_next(cfg, state)
        save_state(state)
    except Exception as exc:
        state["last_error"] = sanitize_text(exc, 150)
        save_state(state)
    return build_status(cfg, state, catalog)


def do_favorite_by_id(cfg, state, catalog, item_id):
    if not item_id:
        return do_favorite(cfg, state, catalog)
    favorites = state.setdefault("favorites", {})
    if item_id in favorites:
        favorites.pop(item_id, None)
        state["last_error"] = ""
        save_state(state)
        return build_status(cfg, state, catalog)
    _, by_id = index_all_items(cfg, catalog, state, include_disabled=True)
    item = by_id.get(item_id)
    if not item:
        state["last_error"] = "Wallpaper not found"
        save_state(state)
        return build_status(cfg, state, catalog)
    try:
        src = Path(materialize_item(item, cfg))
    except Exception as exc:
        state["last_error"] = sanitize_text(exc, 150)
        save_state(state)
        return build_status(cfg, state, catalog)
    fav_dir = Path(os.path.expanduser(cfg.get("favorites_dir") or str(Path.home() / "Pictures/Wallpapers/Favorites")))
    fav_dir.mkdir(parents=True, exist_ok=True)
    safe_stem = re.sub(r"[^A-Za-z0-9._\-\u4e00-\u9fff]+", "_", item.get("title") or "wallpaper").strip("_")[:64] or "wallpaper"
    short_hash = hashlib.sha256(item_id.encode("utf-8")).hexdigest()[:8]
    dst = fav_dir / f"{safe_stem}_{short_hash}{src.suffix.lower() or '.jpg'}"
    if not dst.exists():
        shutil.copy2(src, dst)
    favorites[item_id] = str(dst)
    state["last_error"] = ""
    save_state(state)
    return build_status(cfg, state, catalog)


def do_block_by_id(cfg, state, catalog, item_id, no_apply=False):
    if not item_id:
        return do_trash(cfg, state, catalog, no_apply=no_apply)
    blocked = state.setdefault("blocked", [])
    if item_id not in blocked:
        blocked.append(item_id)
    state.get("favorites", {}).pop(item_id, None)
    save_state(state)
    cur = current_entry(state)
    if cur and cur.get("id") == item_id:
        return do_next(cfg, state, catalog, no_apply=no_apply)
    return build_status(cfg, state, catalog)


def do_set_immich_key(cfg):
    if not sys.stdin.isatty():
        raise SystemExit("Run in an interactive terminal.")
    url = str(cfg["sources"]["immich"].get("url") or "").rstrip("/")
    print(f"Immich server: {url}")
    key = getpass.getpass("Immich API Key (hidden): ").strip()
    if not key:
        raise SystemExit("Empty key; nothing saved.")
    try:
        albums = http_fetch_json(f"{url}/api/albums", headers={"x-api-key": key})
    except HttpStatusError as err:
        raise SystemExit(f"Immich rejected key (HTTP {err.code}); nothing saved.") from None
    except Exception as err:
        raise SystemExit(f"Cannot reach Immich ({err}); nothing saved.") from None
    write_immich_key(key)
    names = [a.get("albumName", "") for a in albums]
    print(f"Saved Immich API key to {IMMICH_KEY_PATH} (mode 600). Found {len(names)} album(s).")
    wanted = cfg["sources"]["immich"].get("albums", [])
    matched = [w for w in wanted if w in names]
    print(f"Configured albums: {wanted} | Matched: {matched}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-apply", action="store_true", help="Do not invoke omarchy-theme-bg-set (testing)")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    sub.add_parser("next")
    sub.add_parser("prev")
    sub.add_parser("tick")
    sub.add_parser("toggle-pause")
    sub.add_parser("toggle-order")
    sub.add_parser("toggle-random-interval")
    sub.add_parser("favorite")
    sub.add_parser("trash")
    sub.add_parser("refresh")
    sub.add_parser("save-settings")
    sub.add_parser("clear-blocked")
    sub.add_parser("thumbs")
    sub.add_parser("set-immich-key")

    p_list = sub.add_parser("list")
    p_list.add_argument("--source", default="all")
    p_list.add_argument("--query", default="")
    p_list.add_argument("--limit", type=int, default=60)
    p_list.add_argument("--offset", type=int, default=0)
    p_list.add_argument("--force", action="store_true")

    p_prev_id = sub.add_parser("preview")
    p_prev_id.add_argument("item_id")

    p_sel = sub.add_parser("select")
    p_sel.add_argument("item_id")

    p_fav_id = sub.add_parser("favorite-item")
    p_fav_id.add_argument("item_id")

    p_blk_id = sub.add_parser("block-item")
    p_blk_id.add_argument("item_id")

    p_src = sub.add_parser("toggle-source")
    p_src.add_argument("source", choices=["local", "immich", "wallhaven", "bing"])

    p_int = sub.add_parser("set-interval")
    p_int.add_argument("minutes", type=int)

    args = parser.parse_args()
    cfg = load_config()
    if args.cmd == "set-immich-key":
        do_set_immich_key(cfg)
        return

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with LOCK_PATH.open("w", encoding="utf-8") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        state = load_state()
        catalog = load_catalog()

        if args.cmd == "status":
            if not state.get("next_switch_at"):
                schedule_next(cfg, state)
                save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "next":
            result = do_next(cfg, state, catalog, no_apply=args.no_apply)
        elif args.cmd == "prev":
            result = do_prev(cfg, state, catalog, no_apply=args.no_apply)
        elif args.cmd == "tick":
            now = int(time.time())
            if not cfg.get("paused") and now >= int(state.get("next_switch_at", 0)):
                result = do_next(cfg, state, catalog, no_apply=args.no_apply)
            else:
                result = build_status(cfg, state, catalog)
        elif args.cmd == "toggle-pause":
            cfg["paused"] = not bool(cfg.get("paused", False))
            save_config(cfg)
            if not cfg["paused"]:
                schedule_next(cfg, state)
                save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "toggle-order":
            cfg["random_order"] = not bool(cfg.get("random_order", True))
            save_config(cfg)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "toggle-random-interval":
            cfg["random_interval"] = not bool(cfg.get("random_interval", False))
            save_config(cfg)
            schedule_next(cfg, state)
            save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "set-interval":
            minutes = max(1, min(1440, args.minutes))
            cfg["interval_minutes"] = minutes
            cfg["random_interval"] = False
            save_config(cfg)
            schedule_next(cfg, state)
            save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "toggle-source":
            cur = bool(cfg["sources"][args.source].get("enabled", False))
            cfg["sources"][args.source]["enabled"] = not cur
            save_config(cfg)
            if not cur:
                err = refresh_catalogs(cfg, catalog, force=True)
                state["last_error"] = err
                save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "favorite":
            result = do_favorite(cfg, state, catalog)
        elif args.cmd == "trash":
            result = do_trash(cfg, state, catalog, no_apply=args.no_apply)
        elif args.cmd == "refresh":
            err = refresh_catalogs(cfg, catalog, force=True)
            state["last_error"] = err
            save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "save-settings":
            result = do_save_settings(cfg, state, catalog, no_refresh=args.no_apply)
        elif args.cmd == "clear-blocked":
            state["blocked"] = []
            state["last_error"] = ""
            save_state(state)
            result = build_status(cfg, state, catalog)
        elif args.cmd == "list":
            result = do_list(
                cfg,
                state,
                catalog,
                source_filter=args.source,
                query=args.query,
                limit=args.limit,
                offset=args.offset,
                force_refresh=args.force,
            )
        elif args.cmd == "preview":
            result = do_preview(cfg, state, catalog, args.item_id)
        elif args.cmd == "thumbs":
            result = do_thumbs(cfg, state, catalog)
        elif args.cmd == "select":
            result = do_select(cfg, state, catalog, args.item_id, no_apply=args.no_apply)
        elif args.cmd == "favorite-item":
            result = do_favorite_by_id(cfg, state, catalog, args.item_id)
        elif args.cmd == "block-item":
            result = do_block_by_id(cfg, state, catalog, args.item_id, no_apply=args.no_apply)
        else:
            result = build_status(cfg, state, catalog)

    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
