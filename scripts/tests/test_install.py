from __future__ import annotations

from contextlib import redirect_stdout
from email.message import Message
import hashlib
import io
import json
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import urllib.error
import urllib.response
import urllib.request


REPO_ROOT = Path(__file__).resolve().parents[2]
# Load the standalone shell script's embedded Python without invoking its CLI.
INSTALLER_SOURCE = (REPO_ROOT / "scripts/install.sh").read_text(encoding="utf-8").split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
INSTALLER = {"__name__": "reirin_unix_installer"}
exec(compile(INSTALLER_SOURCE, str(REPO_ROOT / "scripts/install.sh"), "exec"), INSTALLER)


def executable(target: str) -> bytes:
    data = bytearray(64)
    if "linux" in target:
        data[:6] = b"\x7fELF\x02\x01"
        struct.pack_into("<H", data, 18, 183 if target.startswith("aarch64") else 62)
    else:
        struct.pack_into("<II", data, 0, 0xFEEDFACF, 0x100000C)
    return bytes(data)


class UnixInstallerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="reirin-install-test-")
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.install_dir = self.home / ".reirin" / "bin"
        self.target = "x86_64-linux-gnu"
        self.urls = []
        self.responses = {}
        self.agent_calls = []
        self.agent_error = None
        self.base_url = "https://releases.example"
        self.repo = "owner/repo"
        self.authorization = "token test-read-token"
        self.environment = {}
        self.argv = ["install.sh", "--base-url", "https://releases.example", "--repo", "owner/repo", "--token", "test-read-token"]

    def prepare(self, *, helper=True, helper_data=None, symlink=False, duplicate=False, main=True, bundle=True, bundle_info=None) -> None:
        product = "reirin-computer" if "--computer-agent" in self.argv else "reirin"
        self.archive_name = f"{product}-nightly-{self.target}.tar.gz"
        self.archive_url = self.base_url + "/download/" + self.archive_name
        self.manifest_url = self.base_url + "/download/SHA256SUMS"
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
            data = executable(self.target)
            if main:
                product = tarfile.TarInfo("reirin")
                product.size = len(data)
                archive.addfile(product, io.BytesIO(data))
            if helper:
                companion = tarfile.TarInfo("reirin-computer")
                if symlink:
                    companion.type = tarfile.SYMTYPE
                    companion.linkname = "reirin"
                    archive.addfile(companion)
                else:
                    content = data if helper_data is None else helper_data
                    companion.size = len(content)
                    archive.addfile(companion, io.BytesIO(content))
                    if duplicate:
                        archive.addfile(companion, io.BytesIO(content))
            if "macos" in self.target and bundle:
                info = bundle_info if bundle_info is not None else {
                    "CFBundleIdentifier": "cc.reirin.computer",
                    "CFBundleExecutable": "reirin-computer",
                    "CFBundlePackageType": "APPL",
                    "LSUIElement": True,
                }
                for name, content in (
                    ("reirin-computer.app/Contents/Info.plist", plistlib.dumps(info)),
                    ("reirin-computer.app/Contents/MacOS/reirin-computer", data),
                ):
                    entry = tarfile.TarInfo(name)
                    entry.size = len(content)
                    archive.addfile(entry, io.BytesIO(content))
        archive_data = buffer.getvalue()
        release = {
            "tag_name": "nightly",
            "assets": [
                {"name": self.archive_name, "browser_download_url": self.archive_url},
                {"name": "SHA256SUMS", "browser_download_url": self.manifest_url},
            ],
        }
        self.release_url = f"{self.base_url}/api/v1/repos/{self.repo}/releases/tags/nightly"
        self.responses = {
            self.release_url: json.dumps(release).encode(),
            self.manifest_url: f"{hashlib.sha256(archive_data).hexdigest()}  {self.archive_name}\n".encode(),
            self.archive_url: archive_data,
        }

    def split_archive(self, *, keep_whole=False) -> list[str]:
        release = json.loads(self.responses[self.release_url])
        data = self.responses[self.archive_url]
        chunk_size = (len(data) + 2) // 3
        parts = []
        urls = []
        for number, offset in enumerate(range(0, len(data), chunk_size), 1):
            name = f"{self.archive_name}.part-{number:03d}"
            url = self.base_url + "/download/" + name
            parts.append({"name": name, "browser_download_url": url})
            urls.append(url)
            self.responses[url] = data[offset:offset + chunk_size]
        if not keep_whole:
            release["assets"] = [asset for asset in release["assets"] if asset["name"] != self.archive_name]
            del self.responses[self.archive_url]
        # API ordering is not part ordering.
        release["assets"].extend(reversed(parts))
        self.responses[self.release_url] = json.dumps(release).encode()
        return urls

    def run_installer(self, system="Linux", machine="x86_64", *, redirect_url=None) -> None:
        def open_request(opener, request):
            self.urls.append(request.full_url)
            self.assertEqual(self.authorization, request.get_header("Authorization"))
            return io.BytesIO(self.responses[request.full_url])

        def redirect_request(handler, request):
            self.urls.append(request.full_url)
            self.assertEqual(self.authorization, request.get_header("Authorization"))
            headers = Message()
            headers["Location"] = redirect_url
            response = urllib.response.addinfourl(io.BytesIO(b""), headers, request.full_url, 302)
            response.msg = "Found"
            return response

        def run_agent(argv, *, check):
            self.assertTrue(check)
            self.assertEqual(["agent", "install"], argv[1:])
            self.assertEqual(executable(self.target), Path(argv[0]).read_bytes())
            self.agent_calls.append(argv)
            if self.agent_error is not None:
                raise self.agent_error
            return subprocess.CompletedProcess(argv, 0)

        network = patch.object(urllib.request.OpenerDirector, "open", open_request) if redirect_url is None else patch.object(urllib.request.HTTPSHandler, "https_open", redirect_request)
        with patch.object(sys, "argv", self.argv), patch.object(Path, "home", return_value=self.home), patch("platform.system", return_value=system), patch("platform.machine", return_value=machine), patch.dict("os.environ", self.environment, clear=True), network, patch("subprocess.run", side_effect=run_agent), redirect_stdout(io.StringIO()):
            INSTALLER["main"]()

    def assert_preserved(self) -> None:
        self.assertEqual(b"old main", (self.install_dir / "reirin").read_bytes())
        self.assertEqual(b"old helper", (self.install_dir / "reirin-computer").read_bytes())

    def previous_install(self) -> None:
        self.install_dir.mkdir(parents=True)
        (self.install_dir / "reirin").write_bytes(b"old main")
        (self.install_dir / "reirin-computer").write_bytes(b"old helper")

    def test_default_public_release_installs_anonymously_for_each_unix_target(self) -> None:
        self.argv = ["install.sh"]
        self.base_url, self.repo = "https://git.jsnu.cc", "somnus/reirin-releases"
        self.authorization = None
        for target, system, machine in (("x86_64-linux-gnu", "Linux", "x86_64"),
                                        ("aarch64-linux-gnu", "Linux", "aarch64"),
                                        ("aarch64-macos", "Darwin", "arm64")):
            with self.subTest(target=target):
                self.target = target
                self.urls.clear()
                self.prepare()
                self.run_installer(system, machine)
                self.assertEqual("https://git.jsnu.cc/api/v1/repos/somnus/reirin-releases/releases/tags/nightly", self.urls[0])
                self.assertEqual([self.release_url, self.manifest_url, self.archive_url], self.urls)
                for name in ("reirin", "reirin-computer"):
                    self.assertEqual(executable(target), (self.install_dir / name).read_bytes())

    def test_explicit_private_repository_uses_explicit_token(self) -> None:
        self.prepare()
        self.run_installer()
        self.assertEqual("https://releases.example/api/v1/repos/owner/repo/releases/tags/nightly", self.urls[0])
        self.assertEqual([self.release_url, self.manifest_url, self.archive_url], self.urls)
        self.assertEqual(executable(self.target), (self.install_dir / "reirin").read_bytes())

    def test_non_nightly_release_tag_preserves_existing_pair(self) -> None:
        self.previous_install()
        for tag in ("v1.2.3", "latest", "Nightly", "nightly-previous-123", "", None, 123):
            with self.subTest(tag=tag):
                self.urls.clear()
                self.prepare()
                release = json.loads(self.responses[self.release_url])
                release["tag_name"] = tag
                self.responses[self.release_url] = json.dumps(release).encode()
                with self.assertRaisesRegex(ValueError, "requested nightly but the release API returned"):
                    self.run_installer()
                self.assertEqual([self.release_url], self.urls)
                self.assert_preserved()

    def test_private_repository_can_use_environment_token(self) -> None:
        self.argv = self.argv[:-2]
        self.environment = {"REIRIN_GITEA_TOKEN": "environment-read-token"}
        self.authorization = "token environment-read-token"
        self.prepare()
        self.run_installer()
        self.assertEqual(executable(self.target), (self.install_dir / "reirin-computer").read_bytes())

    def test_explicit_token_overrides_environment_token(self) -> None:
        self.environment = {"REIRIN_GITEA_TOKEN": "unused-environment-token"}
        self.prepare()
        self.run_installer()
        self.assertEqual([self.release_url, self.manifest_url, self.archive_url], self.urls)

    def test_explicit_empty_token_disables_environment_authorization(self) -> None:
        self.environment = {"REIRIN_GITEA_TOKEN": "unused-environment-token"}
        self.authorization = None
        for token in ("", "   "):
            with self.subTest(token=token):
                self.argv[-1] = token
                self.urls.clear()
                self.prepare()
                self.run_installer()
                self.assertEqual([self.release_url, self.manifest_url, self.archive_url], self.urls)

    def test_anonymous_download_still_rejects_insecure_cross_origin_and_credential_urls(self) -> None:
        self.argv = self.argv[:-2]
        self.authorization = None
        for url in ("http://releases.example/archive.tar.gz", "https://other.example/archive.tar.gz",
                    "https://releases.example:444/archive.tar.gz", "https://user:password@releases.example/archive.tar.gz"):
            with self.subTest(url=url):
                self.urls.clear()
                self.prepare()
                release = json.loads(self.responses[self.release_url])
                release["assets"][0]["browser_download_url"] = url
                self.responses[self.release_url] = json.dumps(release).encode()
                with self.assertRaisesRegex(ValueError, "configured Gitea origin"):
                    self.run_installer()
                self.assertEqual([self.release_url, self.manifest_url], self.urls)
                self.assertFalse(self.install_dir.exists())

    def test_https_redirects_are_not_followed_with_or_without_a_token(self) -> None:
        for token in ("test-read-token", ""):
            for destination in ("https://other.example/release", "https://releases.example/other-release"):
                with self.subTest(token=bool(token), destination=destination):
                    self.argv[-1] = token
                    self.authorization = "token " + token if token else None
                    self.urls.clear()
                    self.prepare()
                    with self.assertRaises(urllib.error.HTTPError) as error:
                        self.run_installer(redirect_url=destination)
                    try:
                        self.assertEqual(302, error.exception.code)
                        self.assertTrue(error.exception.closed)
                        self.assertTrue(error.exception.fp.closed)
                        self.assertEqual([self.release_url], self.urls)
                        self.assertFalse(self.install_dir.exists())
                    finally:
                        error.exception.close()

    def test_installs_both_executables_for_each_unix_target(self) -> None:
        for target, system, machine in (("x86_64-linux-gnu", "Linux", "x86_64"), ("aarch64-linux-gnu", "Linux", "aarch64"), ("aarch64-macos", "Darwin", "arm64")):
            with self.subTest(target=target):
                self.target = target
                self.prepare()
                self.run_installer(system, machine)
                for name in ("reirin", "reirin-computer"):
                    path = self.install_dir / name
                    self.assertEqual(executable(target), path.read_bytes())
                    self.assertEqual(0o755, path.stat().st_mode & 0o777)
                expected = {"reirin", "reirin-computer"}
                if system == "Darwin":
                    expected.add("reirin-computer.app")
                    bundle_exe = self.install_dir / "reirin-computer.app/Contents/MacOS/reirin-computer"
                    self.assertEqual(executable(target), bundle_exe.read_bytes())
                    self.assertEqual(0o755, bundle_exe.stat().st_mode & 0o777)
                self.assertEqual(expected, {path.name for path in self.install_dir.iterdir()})
                self.assertEqual([], self.agent_calls)

    def test_linux_aliases_request_only_gnu_assets(self) -> None:
        for machine, target in (("amd64", "x86_64-linux-gnu"), ("arm64", "aarch64-linux-gnu")):
            with self.subTest(machine=machine):
                self.target = target
                self.urls.clear()
                self.prepare()
                self.run_installer(machine=machine)
                self.assertEqual([self.release_url, self.manifest_url, self.archive_url], self.urls)
                self.assertIn("-linux-gnu.tar.gz", self.archive_url)

    def test_linux_does_not_fall_back_to_old_musl_assets(self) -> None:
        self.previous_install()
        for target, machine in (("x86_64-linux-gnu", "x86_64"), ("aarch64-linux-gnu", "aarch64")):
            with self.subTest(target=target):
                self.target = target
                self.urls.clear()
                self.prepare()
                release = json.loads(self.responses[self.release_url])
                release["assets"][0]["name"] = self.archive_name.replace("-linux-gnu", "-linux-musl")
                self.responses[self.release_url] = json.dumps(release).encode()
                with self.assertRaisesRegex(ValueError, "one .*linux-gnu.* asset or contiguous parts"):
                    self.run_installer(machine=machine)
                self.assertEqual([self.release_url], self.urls)
                self.assert_preserved()

    def test_missing_empty_symlink_or_duplicate_helper_preserves_existing_pair(self) -> None:
        self.previous_install()
        for options in ({"helper": False}, {"helper_data": b""}, {"symlink": True}, {"duplicate": True}):
            with self.subTest(options=options):
                self.prepare(**options)
                with self.assertRaisesRegex(ValueError, "regular reirin-computer"):
                    self.run_installer()
                self.assert_preserved()

    def test_wrong_architecture_helper_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare(helper_data=executable("aarch64-linux-gnu"))
        with self.assertRaisesRegex(ValueError, "reirin-computer is not an executable for x86_64-linux-gnu"):
            self.run_installer()
        self.assert_preserved()

    def test_checksum_failure_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare()
        self.responses[self.archive_url] += b"corruption"
        with self.assertRaisesRegex(ValueError, "SHA256 verification failed"):
            self.run_installer()
        self.assert_preserved()

    def test_split_archive_installs_in_part_order_for_each_unix_target(self) -> None:
        for target, system, machine in (("x86_64-linux-gnu", "Linux", "x86_64"), ("aarch64-linux-gnu", "Linux", "aarch64"), ("aarch64-macos", "Darwin", "arm64")):
            with self.subTest(target=target):
                self.target = target
                self.prepare()
                self.urls.clear()
                part_urls = self.split_archive()
                self.run_installer(system, machine)
                self.assertEqual([self.release_url, self.manifest_url, *part_urls], self.urls)
                for name in ("reirin", "reirin-computer"):
                    self.assertEqual(executable(target), (self.install_dir / name).read_bytes())

    def test_split_archive_gap_preserves_existing_pair(self) -> None:
        self.previous_install()
        for missing_number in (1, 2):
            with self.subTest(missing_number=missing_number):
                self.prepare()
                self.split_archive()
                release = json.loads(self.responses[self.release_url])
                release["assets"] = [asset for asset in release["assets"] if asset["name"] != f"{self.archive_name}.part-{missing_number:03d}"]
                self.responses[self.release_url] = json.dumps(release).encode()
                with self.assertRaisesRegex(ValueError, "gap in parts"):
                    self.run_installer()
                self.assert_preserved()

    def test_duplicate_part_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare()
        self.split_archive()
        release = json.loads(self.responses[self.release_url])
        release["assets"].append(release["assets"][-1].copy())
        self.responses[self.release_url] = json.dumps(release).encode()
        with self.assertRaisesRegex(ValueError, "duplicate part"):
            self.run_installer()
        self.assert_preserved()

    def test_mixed_whole_and_parts_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare()
        self.split_archive(keep_whole=True)
        with self.assertRaisesRegex(ValueError, "both whole and split"):
            self.run_installer()
        self.assert_preserved()

    def test_split_checksum_failure_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare()
        part_urls = self.split_archive()
        self.responses[part_urls[-1]] += b"corruption"
        with self.assertRaisesRegex(ValueError, "SHA256 verification failed"):
            self.run_installer()
        self.assert_preserved()

    def test_missing_final_part_fails_whole_archive_checksum(self) -> None:
        self.previous_install()
        self.prepare()
        part_urls = self.split_archive()
        release = json.loads(self.responses[self.release_url])
        release["assets"] = [asset for asset in release["assets"] if asset["browser_download_url"] != part_urls[-1]]
        self.responses[self.release_url] = json.dumps(release).encode()
        with self.assertRaisesRegex(ValueError, "SHA256 verification failed"):
            self.run_installer()
        self.assert_preserved()

    def test_missing_archive_preserves_existing_pair(self) -> None:
        self.previous_install()
        self.prepare()
        release = json.loads(self.responses[self.release_url])
        release["assets"] = [asset for asset in release["assets"] if asset["name"] == "SHA256SUMS"]
        self.responses[self.release_url] = json.dumps(release).encode()
        with self.assertRaisesRegex(ValueError, "one .* asset or contiguous parts"):
            self.run_installer()
        self.assert_preserved()

    def test_invalid_part_names_preserve_existing_pair(self) -> None:
        self.previous_install()
        for suffix, error in (("000", "gap in parts"), ("01", "invalid part name"), ("first", "invalid part name")):
            with self.subTest(suffix=suffix):
                self.prepare()
                self.split_archive()
                release = json.loads(self.responses[self.release_url])
                release["assets"][-1]["name"] = f"{self.archive_name}.part-{suffix}"
                self.responses[self.release_url] = json.dumps(release).encode()
                with self.assertRaisesRegex(ValueError, error):
                    self.run_installer()
                self.assert_preserved()

    def test_cross_origin_part_never_receives_token(self) -> None:
        self.previous_install()
        self.prepare()
        self.split_archive()
        release = json.loads(self.responses[self.release_url])
        release["assets"][-1]["browser_download_url"] = "https://other.example/archive.part-001"
        self.responses[self.release_url] = json.dumps(release).encode()
        with self.assertRaisesRegex(ValueError, "configured Gitea origin"):
            self.run_installer()
        self.assertFalse(any("other.example" in url for url in self.urls))
        self.assert_preserved()

    def test_split_agent_only_installs_and_registers_helper(self) -> None:
        self.argv.append("--computer-agent")
        self.prepare(main=False)
        self.split_archive()
        self.run_installer()
        self.assertFalse((self.install_dir / "reirin").exists())
        self.assertEqual(executable(self.target), (self.install_dir / "reirin-computer").read_bytes())
        self.assertEqual([[str(self.install_dir / "reirin-computer"), "agent", "install"]], self.agent_calls)

    def test_cross_origin_asset_never_receives_token(self) -> None:
        self.prepare()
        release = json.loads(self.responses[self.release_url])
        release["assets"][0]["browser_download_url"] = "https://other.example/archive.tar.gz"
        self.responses[self.release_url] = json.dumps(release).encode()
        with self.assertRaisesRegex(ValueError, "configured Gitea origin"):
            self.run_installer()
        self.assertFalse(any("other.example" in url for url in self.urls))
        self.assertFalse(self.install_dir.exists())

    def test_duplicate_checksum_is_rejected(self) -> None:
        self.prepare()
        self.responses[self.manifest_url] *= 2
        with self.assertRaisesRegex(ValueError, "exactly one checksum"):
            self.run_installer()
        self.assertFalse(self.install_dir.exists())

    def test_agent_only_installs_helper_without_main_and_registers_it(self) -> None:
        self.argv.append("--computer-agent")
        self.prepare(main=False)
        self.run_installer()
        self.assertEqual({"reirin-computer"}, {path.name for path in self.install_dir.iterdir()})
        self.assertEqual([[str(self.install_dir / "reirin-computer"), "agent", "install"]], self.agent_calls)

    def test_agent_only_preserves_existing_controller(self) -> None:
        self.previous_install()
        self.argv.append("--computer-agent")
        self.prepare(main=False)
        self.run_installer()
        self.assertEqual(b"old main", (self.install_dir / "reirin").read_bytes())
        self.assertEqual(executable(self.target), (self.install_dir / "reirin-computer").read_bytes())

    def test_agent_only_mac_launches_installed_bundle(self) -> None:
        self.target = "aarch64-macos"
        self.argv.append("--computer-agent")
        self.prepare(main=False)
        self.run_installer("Darwin", "arm64")
        self.assertFalse((self.install_dir / "reirin").exists())
        bundle_exe = self.install_dir / "reirin-computer.app/Contents/MacOS/reirin-computer"
        self.assertEqual([[str(bundle_exe), "agent", "install"]], self.agent_calls)
        self.run_installer("Darwin", "arm64")
        self.assertEqual(executable(self.target), bundle_exe.read_bytes())
        self.assertFalse(any(path.name.startswith(".reirin-install-") for path in self.install_dir.iterdir()))

    def test_agent_only_does_not_register_unverified_helper(self) -> None:
        self.previous_install()
        self.argv.append("--computer-agent")
        self.prepare(main=False, helper_data=executable("aarch64-linux-gnu"))
        with self.assertRaisesRegex(ValueError, "not an executable"):
            self.run_installer()
        self.assert_preserved()
        self.assertEqual([], self.agent_calls)

    def test_agent_install_failure_is_not_reported_as_success(self) -> None:
        self.argv.append("--computer-agent")
        self.prepare(main=False)
        self.agent_error = subprocess.CalledProcessError(1, ["reirin-computer", "agent", "install"])
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_installer()
        self.assertEqual(executable(self.target), (self.install_dir / "reirin-computer").read_bytes())

    def test_missing_or_invalid_mac_bundle_preserves_existing_install(self) -> None:
        self.previous_install()
        self.target = "aarch64-macos"
        for options in ({"bundle": False}, {"bundle_info": {"CFBundleIdentifier": "other.app"}}):
            with self.subTest(options=options):
                self.prepare(**options)
                with self.assertRaises(ValueError):
                    self.run_installer("Darwin", "arm64")
                self.assert_preserved()
                self.assertFalse((self.install_dir / "reirin-computer.app").exists())



if __name__ == "__main__":
    unittest.main()
