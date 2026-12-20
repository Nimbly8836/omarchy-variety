#!/usr/bin/env python3
"""Regression tests for Nimbly8836.variety backend."""

import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent.parent / "scripts/variety.py"

PNG_1X1 = (
    b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01"
    b"\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0"
    b"\x00\x00\x03\x01\x01\x00\x18\xdd\x8d\xb0\x00\x00\x00\x00IEND\xaeB`\x82"
)


def load_module():
    spec = importlib.util.spec_from_file_location("variety", SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class VarietyTests(unittest.TestCase):
    def test_sanitize_neutralizes_markup_and_control_chars(self):
        mod = load_module()
        dirty = '<img src="https://example.invalid/x">hello\n\t<b>world</b>'
        clean = mod.sanitize_text(dirty)
        self.assertNotIn("<", clean)
        self.assertNotIn(">", clean)
        self.assertNotIn("\n", clean)
        self.assertIn("hello", clean)

    def test_detect_image_ext(self):
        mod = load_module()
        self.assertEqual(mod.detect_image_ext(PNG_1X1), ".png")
        self.assertEqual(mod.detect_image_ext(b"\xff\xd8\xff\xe0abc"), ".jpg")
        self.assertEqual(mod.detect_image_ext(b"RIFF1234WEBPxxxx"), ".webp")
        self.assertIsNone(mod.detect_image_ext(b"<html>not an image</html>"))

    def test_image_dimensions_and_bomb_rejection(self):
        mod = load_module()
        self.assertEqual(mod.parse_image_dimensions(PNG_1X1), (1, 1))
        self.assertEqual(mod.validate_downloaded_image(PNG_1X1), ".png")

        # Crafted 20000x20000 PNG header (400 MP decompression bomb in tiny byte payload)
        bomb_png = b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">II", 20000, 20000) + b"\x08\x02\x00\x00\x00"
        self.assertEqual(mod.parse_image_dimensions(bomb_png), (20000, 20000))
        with self.assertRaises(ValueError):
            mod.validate_downloaded_image(bomb_png)

        # Valid JPEG SOF0 header (1920x1080)
        jpeg_1080p = b"\xff\xd8\xff\xc0" + struct.pack(">HBHH", 11, 8, 1080, 1920) + b"\x03\x01\x11\x00"
        self.assertEqual(mod.parse_image_dimensions(jpeg_1080p), (1920, 1080))
        self.assertEqual(mod.validate_downloaded_image(jpeg_1080p), ".jpg")

        # Valid GIF header (800x600)
        gif_800 = b"GIF89a" + struct.pack("<HH", 800, 600) + b"\x00\x00"
        self.assertEqual(mod.parse_image_dimensions(gif_800), (800, 600))
        self.assertEqual(mod.validate_downloaded_image(gif_800), ".gif")

    def test_existing_cached_bomb_files_are_rejected_and_evicted(self):
        mod = load_module()
        bomb_png = (
            b"\x89PNG\r\n\x1a\n"
            + struct.pack(">I", 13)
            + b"IHDR"
            + struct.pack(">II", 20000, 20000)
            + b"\x08\x02\x00\x00\x00"
            + b"\x00" * 120
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            img_dir = root / "images"
            thumb_dir = root / "thumbs"
            img_dir.mkdir()
            thumb_dir.mkdir()

            item_id = "immich:legacy-bomb"
            digest = mod.hashlib.sha256(item_id.encode("utf-8")).hexdigest()[:24]
            cached_img = img_dir / f"{digest}.png"
            cached_thumb = thumb_dir / f"{digest}.png"
            cached_img.write_bytes(bomb_png)
            cached_thumb.write_bytes(bomb_png)

            with mock.patch.object(mod, "IMAGES_CACHE_DIR", img_dir), \
                 mock.patch.object(mod, "THUMBS_CACHE_DIR", thumb_dir):
                self.assertEqual(mod.find_cached_file(img_dir, item_id), "")
                self.assertEqual(mod.find_cached_file(thumb_dir, item_id), "")
                self.assertFalse(cached_img.exists())
                self.assertFalse(cached_thumb.exists())

                # Valid cached file passes validation and is preserved
                good_id = "immich:good-item"
                good_digest = mod.hashlib.sha256(good_id.encode("utf-8")).hexdigest()[:24]
                good_img = img_dir / f"{good_digest}.png"
                good_img.write_bytes(PNG_1X1)
                self.assertEqual(mod.find_cached_file(img_dir, good_id), str(good_img))
                self.assertTrue(good_img.exists())

    def test_https_only_and_unbounded_redirect_body_protection(self):
        mod = load_module()

        # Plaintext HTTP URLs must be rejected before any connection is made
        with self.assertRaises(ValueError):
            mod.http_fetch_bytes("http://immich.example.com/api/albums", headers={"x-api-key": "secret"})

        items, err = mod.fetch_immich_catalog({"url": "http://immich.example.com"})
        self.assertEqual(items, [])
        self.assertIn("https://", err)

        # Redirect responses must NOT read body before enforcing redirect policy
        class FakeRedirectResponse:
            status = 302
            def __init__(self, location):
                self._loc = location
                self.read_called = False
            def getheader(self, name):
                return self._loc if name.lower() == "location" else None
            def read(self, *args, **kwargs):
                self.read_called = True
                raise AssertionError("Redirect body must not be read")

        class FakeConn:
            def __init__(self, resp):
                self._resp = resp
                self.closed = False
            def request(self, *args, **kwargs):
                pass
            def getresponse(self):
                return self._resp
            def close(self):
                self.closed = True

        resp_blocked = FakeRedirectResponse("https://evil.example.com/huge")
        conn_blocked = FakeConn(resp_blocked)
        with mock.patch.object(mod.http.client, "HTTPSConnection", return_value=conn_blocked):
            with self.assertRaises(mod.HttpStatusError):
                mod.http_fetch_bytes("https://immich.example.com/api/albums", allow_redirects=False)
        self.assertFalse(resp_blocked.read_called)
        self.assertTrue(conn_blocked.closed)

        # Redirect downgrade from https -> http must also be rejected without reading body
        resp_downgrade = FakeRedirectResponse("http://insecure.example.com/img.png")
        conn_downgrade = FakeConn(resp_downgrade)
        with mock.patch.object(mod.http.client, "HTTPSConnection", return_value=conn_downgrade):
            with self.assertRaises(ValueError):
                mod.http_fetch_bytes("https://example.com/a", allow_redirects=True)
        self.assertFalse(resp_downgrade.read_called)
        self.assertTrue(conn_downgrade.closed)

        # Oversized Content-Length must be rejected before reading body
        class FakeHugeResponse:
            status = 200
            def __init__(self):
                self.read_called = False
            def getheader(self, name):
                return str(mod.MAX_JSON_BYTES + 1) if name.lower() == "content-length" else None
            def read(self, *args, **kwargs):
                self.read_called = True
                return b""

        resp_huge = FakeHugeResponse()
        conn_huge = FakeConn(resp_huge)
        with mock.patch.object(mod.http.client, "HTTPSConnection", return_value=conn_huge):
            with self.assertRaises(ValueError):
                mod.http_fetch_bytes("https://example.com/huge.json")
        self.assertFalse(resp_huge.read_called)
        self.assertTrue(conn_huge.closed)

    def test_rotation_history_favorite_and_blocklist_cli(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            walls = root / "walls"
            favs = root / "favs"
            walls.mkdir()
            for name in ("alpha.png", "beta.png", "gamma.png"):
                (walls / name).write_bytes(PNG_1X1)

            cfg_dir = root / "cfg/omarchy-variety"
            cfg_dir.mkdir(parents=True)
            cfg = {
                "paused": False,
                "interval_minutes": 15,
                "random_order": False,
                "favorites_dir": str(favs),
                "sources": {
                    "local": {
                        "enabled": True,
                        "include_theme_backgrounds": False,
                        "folders": [str(walls)],
                    },
                    "immich": {"enabled": False},
                    "wallhaven": {"enabled": False},
                    "bing": {"enabled": False},
                },
            }
            (cfg_dir / "config.json").write_text(json.dumps(cfg), encoding="utf-8")

            env = os.environ.copy()
            env["XDG_CONFIG_HOME"] = str(root / "cfg")
            env["XDG_STATE_HOME"] = str(root / "state")
            env["XDG_CACHE_HOME"] = str(root / "cache")

            def run_cli(*args, stdin_text=None):
                out = subprocess.check_output(
                    [sys.executable, str(SCRIPT), "--no-apply", *args],
                    env=env,
                    input=stdin_text,
                    text=True,
                )
                return json.loads(out)

            s1 = run_cli("next")
            self.assertEqual(s1["current"]["title"], "alpha")
            self.assertFalse(s1["history"]["can_prev"])

            s2 = run_cli("next")
            self.assertEqual(s2["current"]["title"], "beta")
            self.assertTrue(s2["history"]["can_prev"])

            s3 = run_cli("prev")
            self.assertEqual(s3["current"]["title"], "alpha")

            s4 = run_cli("favorite")
            self.assertTrue(s4["current"]["is_favorite"])
            self.assertEqual(len(list(favs.glob("*.png"))), 1)

            s5 = run_cli("trash")
            self.assertEqual(s5["blocked_count"], 1)
            self.assertNotEqual(s5["current"]["title"], "alpha")
            # Original local file must NEVER be deleted on block/trash.
            self.assertTrue((walls / "alpha.png").is_file())

            s6 = run_cli("toggle-pause")
            self.assertTrue(s6["paused"])

            s7 = run_cli("set-interval", "60")
            self.assertEqual(s7["interval_minutes"], 60)
            self.assertFalse(s7["random_interval"])

            s7b = run_cli("toggle-random-interval")
            self.assertTrue(s7b["random_interval"])
            self.assertGreaterEqual(s7b["active_interval_minutes"], 5)
            self.assertLessEqual(s7b["active_interval_minutes"], 60)

            s8_http = run_cli(
                "save-settings",
                stdin_text=json.dumps({
                    "immich_url": "http://immich.example.com/",
                }) + "\n",
            )
            self.assertIn("https://", s8_http["last_error"])

            s8 = run_cli(
                "save-settings",
                stdin_text=json.dumps({
                    "interval_minutes": 45,
                    "random_interval": False,
                    "immich_url": "https://immich.example.com/",
                    "immich_api_key": "test-secret-key-xyz",
                    "immich_albums": "Wallpaper, Landscapes",
                    "wallhaven_query": "minimal",
                    "wallhaven_sorting": "hot",
                }) + "\n",
            )
            self.assertEqual(s8["interval_minutes"], 45)
            self.assertFalse(s8["random_interval"])
            self.assertTrue(s8["has_immich_api_key"])
            self.assertNotIn("test-secret-key-xyz", json.dumps(s8))
            self.assertEqual(s8["config"]["immich_url"], "https://immich.example.com")
            self.assertEqual(s8["config"]["immich_albums"], "Wallpaper, Landscapes")
            self.assertEqual(s8["config"]["wallhaven_sorting"], "hot")
            key_file = root / "state/omarchy-variety/immich.key"
            self.assertEqual(key_file.stat().st_mode & 0o777, 0o600)

            s9 = run_cli("clear-blocked")
            self.assertEqual(s9["blocked_count"], 0)

            lst = run_cli("list", "--source", "local")
            self.assertEqual(lst["total"], 3)
            gamma = next(it for it in lst["items"] if it["title"] == "gamma")

            s10 = run_cli("select", gamma["id"])
            self.assertEqual(s10["current"]["id"], gamma["id"])

            s11 = run_cli("favorite-item", gamma["id"])
            self.assertTrue(s11["current"]["is_favorite"])

            fav_list = run_cli("list", "--source", "favorites")
            self.assertEqual(fav_list["total"], 1)
            self.assertEqual(fav_list["items"][0]["id"], gamma["id"])

            s12 = run_cli("block-item", gamma["id"])
            self.assertEqual(s12["blocked_count"], 1)
            self.assertNotEqual(s12["current"]["id"], gamma["id"])

            th = run_cli("thumbs", stdin_text=json.dumps([gamma["id"]]) + "\n")
            self.assertTrue(th["ok"])


if __name__ == "__main__":
    unittest.main()
