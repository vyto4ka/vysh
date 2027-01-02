#!/usr/bin/env python3
"""Собирает текст страницы релиза: таблица загрузок + раздел из CHANGELOG.md.

Запуск в CI:  TAG=v0.7.10 REPO=vyto4ka/vysh python3 tools/release/make_notes.py dist > notes.md
Название релиза пишется в $GITHUB_OUTPUT (name=...).
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys
from urllib.parse import quote


def extract_changelog_section(
    changelog_text: str, version: str, repo: str, tag: str
) -> tuple[str, str]:
    title = ""
    changes = ""
    m = re.search(
        rf"^## \[{re.escape(version)}\][^\n]*\n(.*?)(?=^## \[|\Z)",
        changelog_text,
        re.S | re.M,
    )
    if m:
        body = m.group(1).strip()
        t = re.match(r"^>\s*(.+)\n?", body)
        if t:
            title = t.group(1).strip()
            body = body[t.end() :].strip()
        # Относительные ссылки вида (docs/…) делаем абсолютными для страницы релиза.
        changes = re.sub(
            r"\]\((?!https?://|#)([^)]+)\)",
            lambda mm: f"](https://github.com/{repo}/blob/{tag}/{mm.group(1)})",
            body,
        )
    if not changes:
        changes = "_Список изменений для этой версии не заполнен в CHANGELOG.md._"
    return title, changes


def _link(repo: str, tag: str, filename: str, label: str | None = None) -> str:
    url = f"https://github.com/{repo}/releases/download/{tag}/{quote(filename)}"
    return f'<a href="{url}">{label or filename}</a>'


def _pick(files: list[str], suffix: str) -> list[str]:
    return [name for name in files if name.endswith(suffix)]


def build_downloads_block(files: list[str], repo: str, tag: str) -> str:
    rows: list[tuple[str, str]] = []
    is_prerelease = "-" in tag

    win_items: list[str] = []
    for name in _pick(files, "windows-x64-setup.exe"):
        win_items.append(_link(repo, tag, name))
    for name in _pick(files, "windows-x64.zip"):
        win_items.append(_link(repo, tag, name))
    if win_items:
        rows.append(("**Windows** (10 / 11, x64)", " · ".join(win_items)))

    linux_items: list[str] = []
    for suffix in ("linux-x64.tar.gz", ".AppImage", ".deb", ".rpm"):
        for name in _pick(files, suffix):
            linux_items.append(_link(repo, tag, name))
    if "PKGBUILD" in files:
        linux_items.append(f"Arch: {_link(repo, tag, 'PKGBUILD')}")
    if linux_items and not is_prerelease:
        linux_items.append(f"Nix: `nix run github:{repo}`")
    if linux_items:
        rows.append(("**Linux** (x64)", " · ".join(linux_items)))

    mac_items = [_link(repo, tag, name) for name in _pick(files, "-macos.dmg")]
    if mac_items:
        rows.append(("**macOS** (12+)", " · ".join(mac_items)))

    apk_files = _pick(files, ".apk")
    if apk_files:
        abi_order = {"arm64-v8a": 0, "armeabi-v7a": 1, "x86_64": 2}

        def apk_sort_key(name: str) -> tuple[int, str]:
            m = re.search(r"android-(.+)\.apk$", name)
            abi = m.group(1) if m else name
            return (abi_order.get(abi, 99), name)

        apk_items: list[str] = []
        for name in sorted(apk_files, key=apk_sort_key):
            m = re.search(r"android-(.+)\.apk$", name)
            label = f"{m.group(1)}.apk" if m else name
            apk_items.append(_link(repo, tag, name, label))
        rows.append(("**Android** (8.0+)", " · ".join(apk_items)))

    ios_items = [_link(repo, tag, name) for name in _pick(files, ".ipa")]
    if ios_items:
        rows.append(("**iOS** (15.0+)", " · ".join(ios_items)))

    if not rows:
        return ""

    lines = [
        "<!-- downloads -->",
        "| Платформа | Файлы и пакеты |",
        "| :--- | :--- |",
    ]
    for platform_label, items in rows:
        lines.append(f"| {platform_label} | {items} |")
    if "SHA256SUMS" in files:
        lines.append("")
        lines.append(f"Контрольные суммы SHA-256: {_link(repo, tag, 'SHA256SUMS')}")
    lines.append("<!-- /downloads -->")
    return "\n".join(lines)


def find_previous_stable_tag(tag: str) -> str:
    try:
        tags = subprocess.run(
            ["git", "tag", "--sort=-v:refname"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.split()
        after = tags.index(tag) + 1 if tag in tags else 0
        rest = [t for t in tags[after:] if "-" not in t and t != tag]
        return rest[0] if rest else ""
    except Exception:
        return ""


def build_install_block(
    files: list[str], repo: str, tag: str, *, prev_tag: str = ""
) -> str:
    is_prerelease = "-" in tag
    items = [
        "- **Windows:** распакуйте архив и запустите `vysh.exe`. "
        "При предупреждении SmartScreen нажмите «Подробнее», затем «Выполнить в любом случае».",
    ]
    if "PKGBUILD" in files:
        items.append(
            f"- **Arch Linux:** `mkdir vysh && cd vysh && curl -LO https://github.com/{repo}/releases/download/{tag}/PKGBUILD && makepkg -si`"
        )
    if not is_prerelease:
        items.append(
            f"- **NixOS / Nix:** `nix run github:{repo}` (обновление подключённого флейка: `nix flake update vysh`)."
        )
    items.extend(
        [
            "- **Linux (portable):** распакуйте `tar.gz` и запустите `./vysh` (требуются `libgtk-3` и `libsecret-1`).",
            "- **macOS 12+:** откройте `dmg` и перенесите `vysh` в «Программы». Сборка не нотаризована: "
            "при первом запуске откройте «Системные настройки → Конфиденциальность и безопасность» "
            "и нажмите «Всё равно открыть» (на macOS 12–14 достаточно Control+клик → «Открыть»).",
            "- **Android 8.0+:** большинству устройств подходит `arm64-v8a`, старым 32-битным устройствам нужен `armeabi-v7a`. "
            "Новая версия устанавливается поверх прежней.",
            "- **iOS 15.0+:** неподписанный `.ipa` устанавливается через AltStore, SideStore, Sideloadly или TrollStore. "
            "Загрузки SFTP сохраняются в приложении «Файлы → На iPhone → vysh → Downloads».",
            "- **Обновление:** встроенная проверка доступна в «Настройки → Обновления». "
            "При ручном обновлении замените папку программы: профиль и пароли хранятся отдельно.",
        ]
    )
    compare = ""
    if prev_tag:
        compare = (
            "\n\n<!-- compare -->\n"
            f"**Все изменения:** [{prev_tag}…{tag}](https://github.com/{repo}/compare/{prev_tag}...{tag})\n"
            "<!-- /compare -->"
        )
    return (
        "<!-- install -->\n"
        "<details>\n"
        "<summary>Памятка по установке и первому запуску</summary>\n\n"
        + "\n".join(items)
        + "\n\n</details>"
        + compare
        + "\n<!-- /install -->"
    )


def build_release_notes(
    *,
    tag: str,
    repo: str,
    files: list[str],
    changelog_text: str,
    prev_tag: str = "",
) -> tuple[str, str]:
    version = tag.lstrip("v")
    sorted_files = sorted(files)
    title, changes = extract_changelog_section(changelog_text, version, repo, tag)
    downloads = build_downloads_block(sorted_files, repo, tag)
    install = build_install_block(sorted_files, repo, tag, prev_tag=prev_tag)

    sections = [s for s in (downloads, changes, install) if s]

    release_name = f"vysh {version}" + (f": {title}" if title else "")
    return release_name, "\n\n".join(sections)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Собрать заметки релиза GitHub из артефактов dist и CHANGELOG.md."
    )
    parser.add_argument(
        "dist",
        nargs="?",
        default="dist",
        help="Каталог с артефактами релиза (по умолчанию dist).",
    )
    parser.add_argument(
        "--tag",
        default=os.environ.get("TAG", ""),
        help="Тег релиза, например v0.7.10 (или переменная окружения TAG).",
    )
    parser.add_argument(
        "--repo",
        default=os.environ.get("REPO", "vyto4ka/vysh"),
        help="Репозиторий GitHub owner/name (или REPO).",
    )
    parser.add_argument(
        "--changelog",
        default="CHANGELOG.md",
        help="Путь к CHANGELOG.md.",
    )
    args = parser.parse_args(argv)

    if not args.tag:
        sys.exit("не задан тег релиза (--tag или переменная окружения TAG)")

    dist = pathlib.Path(args.dist)
    files = sorted(p.name for p in dist.iterdir() if p.is_file()) if dist.exists() else []
    changelog_path = pathlib.Path(args.changelog)
    changelog_text = (
        changelog_path.read_text(encoding="utf-8") if changelog_path.exists() else ""
    )
    prev_tag = find_previous_stable_tag(args.tag)

    name, body = build_release_notes(
        tag=args.tag,
        repo=args.repo,
        files=files,
        changelog_text=changelog_text,
        prev_tag=prev_tag,
    )
    print(body)

    gh_out = os.environ.get("GITHUB_OUTPUT")
    if gh_out:
        with open(gh_out, "a", encoding="utf-8") as f:
            f.write(f"name={name}\n")
    else:
        print(f"\n<!-- name: {name} -->", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
