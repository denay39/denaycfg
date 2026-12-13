#!/usr/bin/env python3
import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def fetch_bytes(url: str, github_api: bool = False) -> bytes:
    headers = {"User-Agent": "nixcfg-friend-update-pkgs"}
    if github_api:
        headers["Accept"] = "application/vnd.github+json"
        token = os.environ.get("GITHUB_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read()


def latest_tag(repo: str) -> str:
    data = json.loads(fetch_bytes(f"https://api.github.com/repos/{repo}/releases/latest", github_api=True))
    tag = data.get("tag_name")
    if not isinstance(tag, str) or not tag:
        raise RuntimeError(f"Missing tag_name for {repo}")
    return tag


def prefetch_sri(url: str) -> str:
    out = subprocess.check_output(
        ["nix", "store", "prefetch-file", "--json", url],
        text=True,
    )
    sri = json.loads(out).get("hash")
    if not isinstance(sri, str) or not sri.startswith("sha256-"):
        raise RuntimeError(f"Unexpected prefetch output for {url}: {out}")
    return sri


def replace_once(text: str, pattern: str, replacement: str, label: str) -> str:
    updated, count = re.subn(pattern, replacement, text, flags=re.MULTILINE)
    if count != 1:
        raise RuntimeError(f"Expected 1 match for {label}, got {count}")
    return updated


def update_filen() -> str | None:
    path = ROOT / "common/pkgs/filen.nix"
    text = path.read_text()
    current = re.search(r'^\s*version = "([^"]+)";', text, re.MULTILINE)
    if not current:
        raise RuntimeError("Could not find filen version")
    old_ver = current.group(1)
    new_ver = latest_tag("FilenCloudDienste/filen-cli-releases")
    if new_ver == old_ver:
        return None
    linux_hash = prefetch_sri(
        f"https://github.com/FilenCloudDienste/filen-cli-releases/releases/download/{new_ver}/filen-cli-{new_ver}-x86_64-unknown-linux-musl"
    )
    darwin_hash = prefetch_sri(
        f"https://github.com/FilenCloudDienste/filen-cli-releases/releases/download/{new_ver}/filen-cli-{new_ver}-aarch64-apple-darwin"
    )
    text = replace_once(text, r'(^\s*version = ")[^"]+(";)', rf"\g<1>{new_ver}\g<2>", "filen version")
    text = replace_once(
        text,
        r'(target = "x86_64-unknown-linux-musl";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{linux_hash}\g<2>",
        "filen linux hash",
    )
    text = replace_once(
        text,
        r'(target = "aarch64-apple-darwin";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{darwin_hash}\g<2>",
        "filen darwin hash",
    )
    path.write_text(text)
    subprocess.check_call(["nix", "build", "--no-link", "--no-update-lock-file", ".#checks.x86_64-linux.filen"], cwd=ROOT)
    return f"- `filen-cli`: `{old_ver}` -> `{new_ver}`"


def update_strata() -> str | None:
    path = ROOT / "hosts/nix-denay/pkgs/strata.nix"
    text = path.read_text()
    current = re.search(r'^\s*version = "([^"]+)";', text, re.MULTILINE)
    if not current:
        raise RuntimeError("Could not find strata version")
    old_ver = current.group(1)
    new_ver = latest_tag("Niko1221/Strata").lstrip("v")
    if new_ver == old_ver:
        return None
    appimage_hash = prefetch_sri(
        f"https://github.com/Niko1221/Strata/releases/download/v{new_ver}/Strata-{new_ver}-linux-x86_64.AppImage"
    )
    license_hash = prefetch_sri(f"https://raw.githubusercontent.com/Niko1221/Strata/v{new_ver}/LICENSE")
    text = replace_once(text, r'(^\s*version = ")[^"]+(";)', rf"\g<1>{new_ver}\g<2>", "strata version")
    text = replace_once(
        text,
        r'(Strata-\$\{finalAttrs\.version\}-linux-x86_64\.AppImage";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{appimage_hash}\g<2>",
        "strata appimage hash",
    )
    text = replace_once(
        text,
        r'(Niko1221/Strata/v\$\{finalAttrs\.version\}/LICENSE";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{license_hash}\g<2>",
        "strata license hash",
    )
    path.write_text(text)
    subprocess.check_call(["nix", "build", "--no-link", "--no-update-lock-file", ".#checks.x86_64-linux.strata"], cwd=ROOT)
    return f"- `strata`: `{old_ver}` -> `{new_ver}`"


def update_openbot() -> str | None:
    common_path = ROOT / "common/pkgs/openbot/default.nix"
    desktop_path = ROOT / "hosts/nix-denay/pkgs/openbot.nix"
    common_text = common_path.read_text()
    desktop_text = desktop_path.read_text()

    ver_match = re.search(r'^\s*version = "([^"]+)";', common_text, re.MULTILINE)
    if not ver_match:
        raise RuntimeError("Could not parse openbot package definition")

    old_ver = ver_match.group(1)
    new_ver = latest_tag("nightly-labs/openbot").lstrip("v")
    if new_ver == old_ver:
        return None

    appimage_hash = prefetch_sri(
        f"https://github.com/nightly-labs/openbot/releases/download/v{new_ver}/OpenBot-{new_ver}-x86_64.AppImage"
    )
    license_hash = prefetch_sri(f"https://raw.githubusercontent.com/nightly-labs/openbot/v{new_ver}/LICENSE")
    common_text = replace_once(common_text, r'(^\s*version = ")[^"]+(";)', rf"\g<1>{new_ver}\g<2>", "openbot version")
    common_text = replace_once(
        common_text,
        r'(OpenBot-\$\{version\}-x86_64\.AppImage";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{appimage_hash}\g<2>",
        "openbot appimage hash",
    )
    desktop_text = replace_once(
        desktop_text,
        r'(nightly-labs/openbot/v\$\{release\.version\}/LICENSE";\n\s*hash = ")[^"]+(";)',
        rf"\g<1>{license_hash}\g<2>",
        "openbot license hash",
    )
    common_path.write_text(common_text)
    desktop_path.write_text(desktop_text)

    subprocess.check_call(
        ["nix", "build", "--no-link", "--no-update-lock-file", ".#checks.x86_64-linux.openbot"],
        cwd=ROOT,
    )
    return f"- `openbot`: `{old_ver}` -> `{new_ver}` (`disable-analytics.mjs` verified)"


def main() -> None:
    body_path = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    changes: list[str] = []

    for fn in (update_filen, update_strata, update_openbot):
        res = fn()
        if res:
            changes.append(res)

    if body_path is not None:
        sections = ["Automated package updates (review before merging; never auto-merged):"]
        if changes:
            sections.append("\n".join(changes))
        body_path.write_text("\n\n".join(sections) + "\n")


if __name__ == "__main__":
    main()
