#!/usr/bin/env python3
"""Shared repository checks for CI, release workflows, and local verification."""

import glob
import os
import pathlib
import re
import sys
import xml.etree.ElementTree as ET


def check_strings(mod: str) -> None:
    required = {"EN", "NL", "DE", "FR", "ES", "IT"}
    keys = {}
    current = None
    with open(f"{mod}/strings.txt", "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.rstrip("\r\n")
            if not line.strip() or line.startswith("#"):
                continue
            if not line[0].isspace():
                current = line.strip()
                keys.setdefault(current, set())
            elif current:
                m = re.match(r"^\t(EN|NL|DE|FR|ES|IT)\t", line)
                if m:
                    keys[current].add(m.group(1))

    missing = [(k, sorted(required - langs)) for k, langs in keys.items() if langs != required]
    if not keys or missing:
        print(f"ERROR: Incomplete strings.txt translations: {missing}", file=sys.stderr)
        sys.exit(1)

    corpus_parts = []
    for p in [
        pathlib.Path(f"{mod}/Plugin.pm"),
        pathlib.Path(f"{mod}/Settings.pm"),
        pathlib.Path(f"{mod}/GeneralSettings.pm"),
        pathlib.Path(f"{mod}/install.xml"),
        *sorted(pathlib.Path(f"{mod}/HTML").rglob("*.html")),
    ]:
        if p.is_file():
            corpus_parts.append(p.read_text(encoding="utf-8"))
    corpus = "\n".join(corpus_parts)
    unused = [k for k in keys if k not in corpus]
    if unused:
        print(f"ERROR: Unused strings.txt keys: {unused}", file=sys.stderr)
        sys.exit(1)

    with open(f"{mod}/strings.txt", "r", encoding="utf-8") as f:
        s_txt = f.read()
    for ch_name, ch_val in [("curly quote", "\u2018"), ("curly quote", "\u2019"), ("en-dash", "\u2013"), ("em-dash", "\u2014")]:
        if ch_val in s_txt:
            print(f"ERROR: Disallowed {ch_name} found in {mod}/strings.txt", file=sys.stderr)
            sys.exit(1)

    print(f"Verified {len(keys)} strings.txt keys across 6 languages (0 missing, 0 unused).")


def check_html(mod: str) -> None:
    html_files = sorted(pathlib.Path(f"{mod}/HTML").rglob("*.html"))
    if not html_files:
        print(f"ERROR: No HTML templates found under {mod}/HTML", file=sys.stderr)
        sys.exit(1)

    for p in html_files:
        raw = p.read_bytes()
        if b'\x08' in raw:
            print(f"ERROR: raw 0x08 backspace byte found in {p}", file=sys.stderr)
            sys.exit(1)
        txt = raw.decode("utf-8")
        opens = len(re.findall(r"\[%-?\s*(?:IF|UNLESS|FOREACH|WHILE|WRAPPER|SWITCH|BLOCK)\b", txt))
        ends = len(re.findall(r"\[%-?\s*END\b", txt))
        if opens != ends:
            print(f"ERROR: TT block mismatch in {p}: opens={opens}, ends={ends}", file=sys.stderr)
            sys.exit(1)
        print(f"Verified {p}: TT balanced ({opens}={ends}), 0 control bytes.")


def check_integrity(mod: str) -> None:
    # Run control-byte and ASCII checks before XML/text parsing so corrupted files emit clean errors.
    for rel in [
        f"{mod}/Plugin.pm",
        f"{mod}/Settings.pm",
        f"{mod}/GeneralSettings.pm",
        f"{mod}/strings.txt",
        f"{mod}/install.xml",
        f"{mod}/repo.xml",
        "repo.xml",
        f"{mod}/HTML/EN/plugins/{mod}/html/images/icon.svg",
    ]:
        p = pathlib.Path(rel)
        if p.is_file():
            raw = p.read_bytes()
            if b"\x08" in raw:
                print(f"ERROR: raw 0x08 backspace byte found in {rel}", file=sys.stderr)
                sys.exit(1)

    for rel in [
        f"{mod}/Plugin.pm",
        f"{mod}/HTML/EN/plugins/{mod}/live.html",
        f"{mod}/HTML/EN/plugins/{mod}/settings/basic.html",
        f"{mod}/HTML/EN/plugins/{mod}/settings/general.html",
        f"{mod}/HTML/EN/plugins/{mod}/html/images/icon.svg",
        f"{mod}/install.xml",
        f"{mod}/repo.xml",
        "repo.xml",
    ]:
        p = pathlib.Path(rel)
        if p.is_file() and any(b > 127 for b in p.read_bytes()):
            print(f"ERROR: non-ASCII byte found in {rel}", file=sys.stderr)
            sys.exit(1)

    with open(f"{mod}/Plugin.pm", "r", encoding="utf-8") as f:
        m = re.search(r"our\s+\$VERSION\s*=\s*'([^']+)'", f.read())
    plugin_ver = m.group(1) if m else None

    tree = ET.parse(f"{mod}/install.xml")
    install_ver = tree.getroot().findtext("version")
    assert install_ver, f"Could not find <version> in {mod}/install.xml"

    if os.path.exists("repo.xml"):
        repo_tree = ET.parse("repo.xml")
        repo_plugin = repo_tree.getroot().find("./plugins/plugin")
        assert repo_plugin is not None and repo_plugin.attrib.get("version"), "Missing <plugin version> in repo.xml"
        repo_url = (repo_plugin.findtext("url") or "").strip()
        assert repo_url.startswith("https://"), f"Invalid repo.xml <url>: {repo_url}"
        repo_sha = (repo_plugin.findtext("sha") or "").strip()
        if not re.fullmatch(r"[0-9a-f]{40}", repo_sha):
            print(
                f"ERROR: repo.xml <sha> must be a 40-char hex SHA-1 (got {repo_sha!r}); "
                "let release.yml update repo.xml after publishing the zip.",
                file=sys.stderr,
            )
            sys.exit(1)
        repo_ver = repo_plugin.attrib.get("version")
    else:
        repo_ver = "pending-first-release"

    plugin_pm_path = pathlib.Path(f"{mod}/Plugin.pm")
    if plugin_pm_path.is_file():
        pm_txt = plugin_pm_path.read_text(encoding="ascii")
        for m_icon in re.finditer(r"plugins/" + re.escape(mod) + r"/(html/images/[A-Za-z0-9._-]+)", pm_txt):
            icon_rel = pathlib.Path(f"{mod}/HTML/EN/plugins/{mod}/{m_icon.group(1)}")
            if not icon_rel.is_file():
                print(f"ERROR: Missing icon asset referenced in Plugin.pm: {icon_rel}", file=sys.stderr)
                sys.exit(1)

    print(f"Plugin.pm={plugin_ver}, install.xml={install_ver}, repo.xml={repo_ver}")
    if plugin_ver is not None and plugin_ver != install_ver:
        print("ERROR: Version mismatch between Plugin.pm and install.xml!", file=sys.stderr)
        sys.exit(1)


def check_yaml() -> None:
    import yaml

    files = sorted(glob.glob(".github/workflows/*.yml"))
    if not files:
        print("ERROR: No workflow YAML files found", file=sys.stderr)
        sys.exit(1)
    for path in files:
        with open(path, "r", encoding="utf-8") as f:
            yaml.safe_load(f)
        print(f"YAML OK: {path}")


def main() -> None:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "all"
    mod = sys.argv[2] if len(sys.argv) > 2 else "OmniFlow"
    if cmd == "strings":
        check_strings(mod)
    elif cmd == "html":
        check_html(mod)
    elif cmd == "integrity":
        check_integrity(mod)
    elif cmd == "yaml":
        check_yaml()
    elif cmd == "all":
        check_integrity(mod)
        check_strings(mod)
        check_html(mod)
        check_yaml()
    else:
        print(f"Usage: {sys.argv[0]} [strings|html|integrity|yaml|all] [module]", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
