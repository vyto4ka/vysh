#!/usr/bin/env python3
"""Тесты скриптов упаковки релиза (заметки GitHub, Arch PKGBUILD и Nix release.json)."""
import base64
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "tools" / "release"))

import make_nix_manifest  # noqa: E402
import make_notes  # noqa: E402


class ReleaseToolsTest(unittest.TestCase):
    def test_make_nix_manifest_generates_valid_sri_and_url(self) -> None:
        payload = b"vysh-linux-bundle-test-bytes"
        expected_sri = (
            "sha256-"
            + base64.b64encode(hashlib.sha256(payload).digest()).decode("ascii")
        )
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            dist = tmp_path / "dist"
            dist.mkdir()
            archive = dist / "vysh-v1.2.3-linux-x64.tar.gz"
            archive.write_bytes(payload)
            out = tmp_path / "release.json"

            code = make_nix_manifest.main(
                [
                    str(dist),
                    "--tag",
                    "v1.2.3",
                    "--repo",
                    "vyto4ka/vysh",
                    "--output",
                    str(out),
                ]
            )
            self.assertEqual(code, 0)
            data = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(data["version"], "1.2.3")
            self.assertEqual(data["tag"], "v1.2.3")
            self.assertEqual(
                data["url"],
                "https://github.com/vyto4ka/vysh/releases/download/v1.2.3/vysh-v1.2.3-linux-x64.tar.gz",
            )
            self.assertEqual(data["hash"], expected_sri)

    def test_committed_nix_release_manifest_is_valid(self) -> None:
        manifest_path = REPO_ROOT / "packaging" / "nix" / "release.json"
        self.assertTrue(manifest_path.exists(), "packaging/nix/release.json должен существовать")
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        for key in ("version", "tag", "url", "hash"):
            self.assertIn(key, data)
            self.assertIsInstance(data[key], str)
            self.assertTrue(data[key])
        self.assertEqual(data["tag"], f"v{data['version']}")
        self.assertTrue(data["hash"].startswith("sha256-"))
        raw = base64.b64decode(data["hash"].removeprefix("sha256-"), validate=True)
        self.assertEqual(len(raw), 32)
        self.assertTrue(data["url"].endswith(f"vysh-{data['tag']}-linux-x64.tar.gz"))

    def test_make_pkgbuild_substitutes_version_and_sha256(self) -> None:
        payload = b"vysh-arch-test-bytes"
        expected_sha = hashlib.sha256(payload).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            dist = pathlib.Path(tmp)
            archive = dist / "vysh-v1.2.3-linux-x64.tar.gz"
            archive.write_bytes(payload)

            env = {**os.environ, "TAG": "v1.2.3"}
            proc = subprocess.run(
                [sys.executable, str(REPO_ROOT / "tools/release/make_pkgbuild.py"), str(dist)],
                cwd=REPO_ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            pkgbuild = (dist / "PKGBUILD").read_text(encoding="utf-8")
            self.assertIn("pkgver=1.2.3", pkgbuild)
            self.assertIn(f"sha256sums=('{expected_sha}')", pkgbuild)
            self.assertNotIn("@PKGVER@", pkgbuild)
            self.assertNotIn("@SHA256@", pkgbuild)

    def test_make_notes_builds_clean_platform_table_without_shields_badges(self) -> None:
        changelog = (
            "## [1.2.3] - 2026-11-30\n"
            "> Быстрый обзор изменений\n\n"
            "### ✨ Новое\n"
            "- Поддержка [тем](docs/THEMES.md)\n"
        )
        files = [
            "PKGBUILD",
            "SHA256SUMS",
            "vysh-v1.2.3-android-x86_64.apk",
            "vysh-v1.2.3-android-arm64-v8a.apk",
            "vysh-v1.2.3-android-armeabi-v7a.apk",
            "vysh-v1.2.3-ios.ipa",
            "vysh-v1.2.3-linux-x64.tar.gz",
            "vysh-v1.2.3-macos.dmg",
            "vysh-v1.2.3-windows-x64.zip",
        ]
        name, body = make_notes.build_release_notes(
            tag="v1.2.3",
            repo="vyto4ka/vysh",
            files=files,
            changelog_text=changelog,
            prev_tag="v1.2.2",
        )
        self.assertEqual(name, "vysh 1.2.3: Быстрый обзор изменений")
        self.assertNotIn("img.shields.io", body)
        self.assertIn("| Платформа | Файлы и пакеты |", body)
        self.assertIn("**Windows** (10 / 11, x64)", body)
        self.assertIn("**Linux** (x64)", body)
        self.assertIn("Arch: <a href=", body)
        self.assertIn("Nix: `nix run github:vyto4ka/vysh`", body)
        self.assertIn("**macOS** (12+)", body)
        self.assertIn("**Android** (8.0+)", body)
        self.assertIn("**iOS** (15.0+)", body)
        self.assertIn("vysh-v1.2.3-ios.ipa", body)
        self.assertIn("SHA256SUMS", body)
        # arm64-v8a идёт первым в строке Android
        self.assertLess(body.index("arm64-v8a.apk"), body.index("armeabi-v7a.apk"))
        self.assertLess(body.index("armeabi-v7a.apk"), body.index("x86_64.apk"))
        # Относительная ссылка преобразована в абсолютную ссылку на тег
        self.assertIn("https://github.com/vyto4ka/vysh/blob/v1.2.3/docs/THEMES.md", body)
        self.assertIn("https://github.com/vyto4ka/vysh/compare/v1.2.2...v1.2.3", body)
        self.assertIn("<!-- compare -->", body)
        self.assertLess(body.index("<!-- /compare -->"), body.index("<!-- /install -->"))

    def test_make_notes_omits_nix_run_on_prerelease_tags(self) -> None:
        _, body = make_notes.build_release_notes(
            tag="v1.3.0-beta.1",
            repo="vyto4ka/vysh",
            files=["vysh-v1.3.0-beta.1-linux-x64.tar.gz"],
            changelog_text="",
        )
        self.assertIn("vysh-v1.3.0-beta.1-linux-x64.tar.gz", body)
        self.assertNotIn("nix run github:", body)


if __name__ == "__main__":
    unittest.main()
