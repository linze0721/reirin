#!/bin/sh
# Standalone nightly macOS/Linux glibc installer. Python 3 supplies HTTPS, JSON, SHA256, and safe tar reads.
set -eu
exec python3 - "$@" <<'PY'
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from xml.parsers.expat import ExpatError


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        return None


def main():
    parser = argparse.ArgumentParser(prog="install.sh", description="Install nightly reirin and reirin-computer beside each other (macOS arm64 or Linux glibc).")
    parser.add_argument("--base-url", default="https://git.jsnu.cc")
    parser.add_argument("--repo", default="somnus/reirin-releases")
    parser.add_argument("--token", default=os.environ.get("REIRIN_GITEA_TOKEN", ""), help="Optional repository-read token for private --repo (or REIRIN_GITEA_TOKEN).")
    parser.add_argument("--computer-agent", action="store_true", help="Install only the computer agent and register it at login")
    args = parser.parse_args()
    token = args.token.strip()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repo):
        parser.error("--repo must be owner/repo")
    base = urllib.parse.urlsplit(args.base_url)
    if base.scheme != "https" or not base.hostname or base.username is not None or base.password is not None or base.query or base.fragment:
        parser.error("--base-url must be an HTTPS URL without credentials, query, or fragment")
    origin = (base.hostname.lower(), base.port or 443)
    base_url = args.base_url.rstrip("/")

    system, machine = platform.system(), platform.machine().lower()
    if system == "Darwin" and machine in ("arm64", "aarch64"):
        target = "aarch64-macos"
    elif system == "Linux" and machine in ("x86_64", "amd64", "aarch64", "arm64"):
        target = ("x86_64" if machine in ("x86_64", "amd64") else "aarch64") + "-linux-gnu"
    else:
        parser.error("release archives support macOS arm64 and Linux glibc x86_64/arm64; use the PowerShell installer on Windows")

    opener = urllib.request.build_opener(NoRedirect())

    def download(url):
        parsed = urllib.parse.urlsplit(url)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username is not None or parsed.password is not None or (parsed.hostname.lower(), parsed.port or 443) != origin:
            raise ValueError("release downloads must use HTTPS on the configured Gitea origin")
        headers = {"User-Agent": "reirin-installer"}
        if token:
            headers["Authorization"] = "token " + token
        request = urllib.request.Request(url, headers=headers)
        try:
            with opener.open(request) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            error.close()
            raise

    release_url = f"{base_url}/api/v1/repos/{args.repo}/releases/tags/nightly"
    print("Resolving reirin nightly...")
    release = json.loads(download(release_url))
    tag = release["tag_name"]
    if tag != "nightly":
        raise ValueError(f"requested nightly but the release API returned {tag}")
    product = "reirin-computer" if args.computer_agent else "reirin"
    archive_name = f"{product}-{tag}-{target}.tar.gz"
    archive_assets = [asset for asset in release["assets"] if asset["name"] == archive_name]
    part_assets = [asset for asset in release["assets"] if asset["name"].startswith(archive_name + ".part-")]
    if archive_assets and part_assets:
        raise ValueError(f"release {tag} contains both whole and split assets for {archive_name}")
    if part_assets:
        parts = {}
        for asset in part_assets:
            match = re.fullmatch(re.escape(archive_name) + r"\.part-([0-9]{3})", asset["name"])
            if not match:
                raise ValueError(f"invalid part name for {archive_name}: {asset['name']}")
            number = int(match[1])
            if number in parts:
                raise ValueError(f"duplicate part for {archive_name}: {asset['name']}")
            parts[number] = asset
        if sorted(parts) != list(range(1, len(parts) + 1)):
            raise ValueError(f"release {tag} has a gap in parts for {archive_name}")
        archive_assets = [parts[number] for number in range(1, len(parts) + 1)]
    elif len(archive_assets) != 1:
        raise ValueError(f"release {tag} must contain one {archive_name} asset or contiguous parts")
    checksum_assets = [asset for asset in release["assets"] if asset["name"] == "SHA256SUMS"]
    if len(checksum_assets) != 1:
        raise ValueError(f"release {tag} must contain exactly one SHA256SUMS asset")

    checksums = download(checksum_assets[0]["browser_download_url"]).decode("utf-8")
    matches = []
    for line in checksums.splitlines():
        entry = re.fullmatch(r"([0-9A-Fa-f]{64}) [ *](.+)", line)
        if entry and entry[2] == archive_name:
            matches.append(entry[1].lower())
    if len(matches) != 1:
        raise ValueError(f"SHA256SUMS must contain exactly one checksum for {archive_name}")
    print(f"Downloading {archive_name}...")
    archive_data = b"".join(download(asset["browser_download_url"]) for asset in archive_assets)
    if hashlib.sha256(archive_data).hexdigest() != matches[0]:
        raise ValueError(f"SHA256 verification failed for {archive_name}; nothing was installed")

    executables = ("reirin-computer",) if args.computer_agent else ("reirin", "reirin-computer")
    bundle = "reirin-computer.app"
    bundle_executable = bundle + "/Contents/MacOS/reirin-computer"
    bundle_plist = bundle + "/Contents/Info.plist"
    required = (*executables, bundle_executable, bundle_plist) if system == "Darwin" else executables
    binaries = {}
    with tarfile.open(fileobj=io.BytesIO(archive_data), mode="r:gz") as archive:
        for name in required:
            entries = [entry for entry in archive.getmembers() if entry.name == name]
            if len(entries) != 1 or not entries[0].isfile() or entries[0].size < 64:
                raise ValueError(f"{archive_name} must contain one nonempty regular {name} at its root; nothing was installed")
            with archive.extractfile(entries[0]) as source:
                data = source.read()
            if name == bundle_plist:
                try:
                    info = plistlib.loads(data)
                except (ValueError, plistlib.InvalidFileException, ExpatError) as error:
                    raise ValueError("macOS computer agent bundle has invalid metadata; nothing was installed") from error
                if not isinstance(info, dict) or info.get("CFBundleIdentifier") != "cc.reirin.computer" or info.get("CFBundleExecutable") != "reirin-computer" or info.get("CFBundlePackageType") != "APPL" or info.get("LSUIElement") is not True:
                    raise ValueError("macOS computer agent bundle has an invalid identity; nothing was installed")
                binaries[name] = data
                continue
            if "linux" in target:
                expected_arch = 183 if target.startswith("aarch64") else 62
                valid = data[:6] == b"\x7fELF\x02\x01" and struct.unpack_from("<H", data, 18)[0] == expected_arch
            else:
                valid = data[:4] == b"\xcf\xfa\xed\xfe" and struct.unpack_from("<I", data, 4)[0] == 0x100000C
            if not valid:
                raise ValueError(f"{name} is not an executable for {target}; nothing was installed")
            binaries[name] = data

    install_dir = Path.home() / ".reirin" / "bin"
    install_dir.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix=".reirin-install-", dir=install_dir))
    try:
        for name, data in binaries.items():
            path = stage / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            path.chmod(0o644 if name == bundle_plist else 0o755)
        # Validate and stage every selected file before replacing installed files.
        if system == "Darwin":
            installed_bundle = install_dir / bundle
            backup = stage / "previous-bundle"
            if installed_bundle.exists():
                os.replace(installed_bundle, backup)
            try:
                os.replace(stage / bundle, installed_bundle)
            except OSError:
                if backup.exists():
                    os.replace(backup, installed_bundle)
                raise
        for name in executables:
            os.replace(stage / name, install_dir / name)
    finally:
        shutil.rmtree(stage)
    if args.computer_agent:
        agent = install_dir / (bundle_executable if system == "Darwin" else "reirin-computer")
        subprocess.run([str(agent), "agent", "install"], check=True)
        print(f"Installed reirin-computer {tag} to {install_dir} and registered agent autostart")
    else:
        print(f"Installed reirin and reirin-computer {tag} to {install_dir}")
        print(f'Add {install_dir} to your PATH if needed, then run reirin.')


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, tarfile.TarError, plistlib.InvalidFileException, subprocess.CalledProcessError, urllib.error.URLError) as error:
        raise SystemExit(f"Install failed: {error}")
PY
