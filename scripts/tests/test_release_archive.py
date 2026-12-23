from __future__ import annotations

import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile

from scripts.ci import release_archive


REPO_ROOT = Path(__file__).resolve().parents[2]


def executable(target: str) -> bytes:
    """Minimal format headers exercise the archive boundary without a compiler."""
    if "linux" in target:
        data = bytearray(193)
        data[:6] = b"\x7fELF\x02\x01"
        struct.pack_into("<H", data, 18, 183 if target.startswith("aarch64") else 62)
        struct.pack_into("<Q", data, 40, 64)
        struct.pack_into("<HHH", data, 58, 64, 2, 1)
        struct.pack_into("<IIQQQQIIQQ", data, 128, 0, 3, 0, 0, 192, 1, 0, 0, 1, 0)
        return bytes(data)
    if "macos" in target:
        data = bytearray(64)
        struct.pack_into("<II", data, 0, 0xFEEDFACF, 0x100000C)
        return bytes(data)
    data = bytearray(328)
    data[:2] = b"MZ"
    struct.pack_into("<I", data, 60, 64)
    data[64:68] = b"PE\0\0"
    struct.pack_into("<HHIIIHH", data, 68, 0x8664, 0, 0, 0, 0, 240, 0)
    struct.pack_into("<H", data, 88, 0x20B)
    return bytes(data)


class ReleaseArchiveTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="reirin-release-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.stage = self.root / "stage"
        self.output = self.root / "release"
        self.tag = "nightly"
        for target in release_archive.TARGETS:
            directory = self.stage / target
            directory.mkdir(parents=True)
            suffix = ".exe" if "windows" in target else ""
            for name in (f"reirin{suffix}", f"reirin-computer{suffix}"):
                (directory / name).write_bytes(executable(target))
            for name in release_archive.LEGAL:
                (directory / name).write_bytes((REPO_ROOT / name).read_bytes())

    def test_package_and_audit_require_controller_and_agent_executables_for_every_target(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        digests = release_archive.audit(self.output, self.tag)
        self.assertEqual(set(release_archive.names(self.tag)), set(digests))
        self.assertEqual(8, len(digests))
        for target, agent_only, name in release_archive.packages(self.tag):
            suffix = ".exe" if "windows" in target else ""
            binaries = [f"reirin-computer{suffix}"] if agent_only else [f"reirin{suffix}", f"reirin-computer{suffix}"]
            expected = list(binaries)
            if "macos" in target:
                expected += [release_archive.BUNDLE_PLIST, release_archive.BUNDLE_EXECUTABLE]
            expected += list(release_archive.LEGAL)
            if name.endswith(".zip"):
                with zipfile.ZipFile(self.output / name) as archive:
                    self.assertEqual(expected, archive.namelist())
                    for member in binaries:
                        self.assertEqual(executable(target), archive.read(member))
            else:
                with tarfile.open(self.output / name, "r:gz") as archive:
                    self.assertEqual(expected, archive.getnames())
                    for member in binaries:
                        self.assertEqual(executable(target), archive.extractfile(member).read())
                    if "macos" in target:
                        self.assertEqual(executable(target), archive.extractfile(release_archive.BUNDLE_EXECUTABLE).read())
                        info = plistlib.loads(archive.extractfile(release_archive.BUNDLE_PLIST).read())
                        self.assertEqual("cc.reirin.computer", info["CFBundleIdentifier"])
                        self.assertEqual("reirin-computer", info["CFBundleExecutable"])
                        self.assertTrue(info["LSUIElement"])

    def test_release_assets_use_exact_gnu_target_names(self) -> None:
        expected_targets = {"aarch64-macos", "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu"}
        self.assertEqual(expected_targets, set(release_archive.TARGETS))
        release_archive.package(self.stage, self.output, self.tag)
        expected = {f"{product}-{self.tag}-{target}.{'zip' if 'windows' in target else 'tar.gz'}"
                    for product in ("reirin", "reirin-computer") for target in expected_targets}
        self.assertEqual(expected | {"SHA256SUMS"}, {path.name for path in self.output.iterdir()})

    def test_missing_companion_is_rejected_before_publication(self) -> None:
        for target in release_archive.TARGETS:
            suffix = ".exe" if "windows" in target else ""
            for product in ("reirin-computer",):
                with self.subTest(target=target, product=product):
                    path = self.stage / target / f"{product}{suffix}"
                    path.unlink()
                    with self.assertRaisesRegex(ValueError, "regular allowlisted file"):
                        release_archive.package(self.stage, self.root / f"missing-{target}-{product}", self.tag)
                    path.write_bytes(executable(target))

    def test_companion_binaries_are_audited_not_only_allowlisted(self) -> None:
        for target in release_archive.TARGETS:
            suffix = ".exe" if "windows" in target else ""
            for product in ("reirin-computer",):
                with self.subTest(target=target, product=product):
                    path = self.stage / target / f"{product}{suffix}"
                    path.write_bytes(b"not an executable")
                    with self.assertRaisesRegex(ValueError, "binary is truncated"):
                        release_archive.package(self.stage, self.root / f"invalid-{target}-{product}", self.tag)
                    path.write_bytes(executable(target))

    def test_companion_symlinks_are_rejected(self) -> None:
        directory = self.stage / release_archive.TARGETS[0]
        for product in ("reirin-computer",):
            with self.subTest(product=product):
                path = directory / product
                path.unlink()
                path.symlink_to("reirin")
                with self.assertRaisesRegex(ValueError, "regular allowlisted file"):
                    release_archive.package(self.stage, self.root / f"symlink-{product}", self.tag)
                path.unlink()
                path.write_bytes(executable(release_archive.TARGETS[0]))

    def test_companions_obey_same_forbidden_identity_rules(self) -> None:
        target = release_archive.TARGETS[0]
        for product in ("reirin-computer",):
            with self.subTest(product=product):
                path = self.stage / target / product
                path.write_bytes(executable(target) + b"PRIVATE_BUILD_ID")
                with self.assertRaisesRegex(ValueError, "private build identity/path"):
                    release_archive.package(self.stage, self.root / f"forbidden-{product}", self.tag, ("PRIVATE_BUILD_ID",))
                path.write_bytes(executable(target))

    def test_audit_rejects_archives_missing_companions_even_with_matching_checksums(self) -> None:
        for agent_only, member in ((False, "reirin-computer.exe"), (True, "reirin-computer.exe")):
            with self.subTest(agent_only=agent_only, member=member):
                output = self.root / f"missing-archive-{agent_only}-{member}"
                release_archive.package(self.stage, output, self.tag)
                product = "reirin-computer" if agent_only else "reirin"
                path = output / f"{product}-{self.tag}-x86_64-windows-gnu.zip"
                with zipfile.ZipFile(path) as archive:
                    entries = [(info, archive.read(info)) for info in archive.infolist() if info.filename != member]
                with zipfile.ZipFile(path, "w") as archive:
                    for info, data in entries:
                        archive.writestr(info, data)
                (output / "SHA256SUMS").write_text("".join(
                    f"{hashlib.sha256((output / archive_name).read_bytes()).hexdigest()}  {archive_name}\n"
                    for archive_name in release_archive.names(self.tag)
                ), encoding="ascii")
                with self.assertRaisesRegex(ValueError, "ZIP members/comment violate whitelist"):
                    release_archive.audit(output, self.tag)

    def test_nightly_packages_include_matching_standalone_agent_checksums(self) -> None:
        release_archive.package(self.stage, self.output, "nightly")
        digests = release_archive.audit(self.output, "nightly")
        for target in release_archive.TARGETS:
            suffix = "zip" if "windows" in target else "tar.gz"
            self.assertIn(f"reirin-computer-nightly-{target}.{suffix}", digests)

    def test_mac_bundle_identity_is_audited_even_with_matching_archive_checksum(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        name = f"reirin-computer-{self.tag}-aarch64-macos.tar.gz"
        path = self.output / name
        with tarfile.open(path, "r:gz") as archive:
            entries = [(info, archive.extractfile(info).read()) for info in archive.getmembers()]
        with path.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=0) as compressed, tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            for info, content in entries:
                if info.name == release_archive.BUNDLE_PLIST:
                    content = content.replace(b"cc.reirin.computer", b"cc.otherx.computer")
                    info.size = len(content)
                archive.addfile(info, io.BytesIO(content))
        (self.output / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256((self.output / archive_name).read_bytes()).hexdigest()}  {archive_name}\n"
            for archive_name in release_archive.names(self.tag)
        ), encoding="ascii")
        with self.assertRaisesRegex(ValueError, "bundle metadata"):
            release_archive.audit(self.output, self.tag)

    def test_binary_audit_cli_validates_all_release_formats(self) -> None:
        for target in release_archive.TARGETS:
            with self.subTest(target=target):
                suffix = ".exe" if "windows" in target else ""
                helper = self.stage / target / f"reirin-computer{suffix}"
                result = subprocess.run(
                    [sys.executable, str(REPO_ROOT / "scripts/ci/release_archive.py"), "audit-binary", target, str(helper)],
                    cwd=REPO_ROOT, capture_output=True, text=True, check=False,
                )
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                helper.write_bytes(b"invalid")
                result = subprocess.run(
                    [sys.executable, str(REPO_ROOT / "scripts/ci/release_archive.py"), "audit-binary", target, str(helper)],
                    cwd=REPO_ROOT, capture_output=True, text=True, check=False,
                )
                self.assertNotEqual(0, result.returncode)
                self.assertIn("binary is truncated", result.stderr)

    def test_pe_audit_allows_only_empty_repro_debug_entries(self) -> None:
        def pe_with_debug_entry(debug_type: int, data_size: int) -> bytes:
            data = bytearray(executable("x86_64-windows-gnu"))
            struct.pack_into("<H", data, 70, 1)
            section = 88 + 240
            data.extend(bytes(40 + 28))
            data[section:section + 8] = b".buildid"
            struct.pack_into("<IIII", data, section + 8, 28, 0x1000, 28, section + 40)
            struct.pack_into("<II", data, 88 + 112 + 6 * 8, 0x1000, 28)
            struct.pack_into("<IIII", data, section + 40 + 12, debug_type, data_size, 0, 0)
            return bytes(data)

        release_archive.binary_audit(pe_with_debug_entry(16, 0), "x86_64-windows-gnu", ())
        for debug_type, data_size in ((2, 0), (16, 4)):
            with self.subTest(debug_type=debug_type, data_size=data_size):
                with self.assertRaisesRegex(ValueError, "PE debug directory"):
                    release_archive.binary_audit(pe_with_debug_entry(debug_type, data_size), "x86_64-windows-gnu", ())

    def rewrite_archive(self, target, member, transform, *, agent_only=False):
        extension = "zip" if "windows" in target else "tar.gz"
        product = "reirin-computer" if agent_only else "reirin"
        path = self.output / f"{product}-{self.tag}-{target}.{extension}"
        if extension == "zip":
            with zipfile.ZipFile(path) as archive:
                entries = [(info, archive.read(info)) for info in archive.infolist()]
            with zipfile.ZipFile(path, "w") as archive:
                for info, data in entries:
                    archive.writestr(info, transform(data) if info.filename == member else data)
        else:
            with tarfile.open(path, "r:gz") as archive:
                entries = [(info, archive.extractfile(info).read()) for info in archive.getmembers()]
            with path.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=0) as compressed, tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive:
                for info, data in entries:
                    if info.name == member:
                        data = transform(data)
                        info.size = len(data)
                    archive.addfile(info, io.BytesIO(data))
        (self.output / "SHA256SUMS").write_text("".join(
            f"{hashlib.sha256((self.output / name).read_bytes()).hexdigest()}  {name}\n"
            for name in release_archive.names(self.tag)
        ), encoding="ascii")

    def trusted_legal_root(self):
        root = self.root / "trusted-checkout"
        root.mkdir()
        for legal in release_archive.LEGAL:
            data = f"Trusted nightly legal text: {legal}\n".encode()
            (root / legal).write_bytes(data)
            for target in release_archive.TARGETS:
                (self.stage / target / legal).write_bytes(data)
        return root

    def test_only_nightly_is_accepted_before_creating_output(self) -> None:
        self.assertEqual("nightly", release_archive.tag_value("nightly"))
        for tag in ("v1.2.3", "v1.2.3-rc.1+build", "1.2.3", "main", "Nightly", "nightly/other", "nightly\n", ""):
            with self.subTest(tag=tag):
                with self.assertRaisesRegex(ValueError, "nightly"):
                    release_archive.tag_value(tag)
                with self.assertRaisesRegex(ValueError, "nightly"):
                    release_archive.names(tag)
                with self.assertRaisesRegex(ValueError, "nightly"):
                    release_archive.package(self.stage, self.output, tag)
                with self.assertRaisesRegex(ValueError, "nightly"):
                    release_archive.audit(self.output, tag)
                self.assertFalse(self.output.exists())

    def test_packaging_is_deterministic_and_excludes_unlisted_stage_files(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        second = self.root / "second-release"
        for target in release_archive.TARGETS:
            directory = self.stage / target
            (directory / "private-source.zig").write_text("never publish", encoding="utf-8")
            for path in directory.iterdir():
                os.utime(path, (1_700_000_000, 1_700_000_000))
        release_archive.package(self.stage, second, self.tag)
        for name in release_archive.names(self.tag) + ["SHA256SUMS"]:
            with self.subTest(name=name):
                self.assertEqual((self.output / name).read_bytes(), (second / name).read_bytes())

    def test_stage_legal_files_must_match_trusted_checkout_on_every_target(self) -> None:
        trusted = self.trusted_legal_root()
        for target in release_archive.TARGETS:
            for legal in release_archive.LEGAL:
                with self.subTest(target=target, legal=legal):
                    path = self.stage / target / legal
                    approved = path.read_bytes()
                    path.write_bytes(b"private source disguised as a notice")
                    with self.assertRaisesRegex(ValueError, "legal file differs from the trusted checkout"):
                        release_archive.package(self.stage, self.root / f"bad-{target}-{legal}", self.tag,
                                                trusted_legal_root=trusted)
                    path.write_bytes(approved)

    def test_archive_legal_tampering_fails_after_checksum_repair(self) -> None:
        trusted = self.trusted_legal_root()
        release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=trusted)
        for target in release_archive.TARGETS:
            for agent_only in (False, True):
                for legal in release_archive.LEGAL:
                    with self.subTest(target=target, agent_only=agent_only, legal=legal):
                        self.rewrite_archive(target, legal, lambda data: b"untrusted legal text", agent_only=agent_only)
                        with self.assertRaisesRegex(ValueError, "legal file differs from the trusted checkout"):
                            release_archive.audit(self.output, self.tag, trusted_legal_root=trusted)
                        approved = (trusted / legal).read_bytes()
                        self.rewrite_archive(target, legal, lambda data: approved, agent_only=agent_only)
        self.assertEqual(8, len(release_archive.audit(self.output, self.tag, trusted_legal_root=trusted)))

    def test_default_trusted_legal_root_is_the_script_checkout_not_the_stage(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        self.assertEqual(8, len(release_archive.audit(self.output, self.tag)))
        (self.stage / release_archive.TARGETS[0] / "LICENSE").write_bytes(b"not the checkout license")
        with self.assertRaisesRegex(ValueError, "legal file differs from the trusted checkout"):
            release_archive.package(self.stage, self.root / "bad-default-legal", self.tag)

    def test_missing_empty_symlink_and_hardlink_trusted_legal_sources_are_rejected(self) -> None:
        trusted = self.trusted_legal_root()
        path = trusted / "LICENSE"
        approved = path.read_bytes()
        path.unlink()
        with self.assertRaisesRegex(ValueError, "trusted legal files must be unlinked regular files"):
            release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=trusted)
        path.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "trusted checkout legal files must not be empty"):
            release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=trusted)
        path.unlink()
        replacement = self.root / "replacement-license"
        replacement.write_bytes(approved)
        path.symlink_to(replacement)
        with self.assertRaisesRegex(ValueError, "trusted legal files must be unlinked regular files"):
            release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=trusted)
        path.unlink()
        os.link(replacement, path)
        with self.assertRaisesRegex(ValueError, "trusted legal files must be unlinked regular files"):
            release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=trusted)
        self.assertFalse(self.output.exists())

    def test_symlink_trusted_legal_root_is_rejected(self) -> None:
        trusted = self.trusted_legal_root()
        alias = self.root / "trusted-alias"
        alias.symlink_to(trusted, target_is_directory=True)
        with self.assertRaisesRegex(ValueError, "trusted legal files must be unlinked regular files"):
            release_archive.package(self.stage, self.output, self.tag, trusted_legal_root=alias)

    def test_empty_stage_legal_file_is_rejected(self) -> None:
        (self.stage / release_archive.TARGETS[0] / "LICENSE").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "license/notice must not be empty"):
            release_archive.package(self.stage, self.output, self.tag)

    def test_archive_forbidden_bytes_are_rejected_after_checksum_repair(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        for target in release_archive.TARGETS:
            suffix = ".exe" if "windows" in target else ""
            for agent_only in (False, True):
                products = ("reirin-computer",)
                for product in products:
                    with self.subTest(target=target, agent_only=agent_only, product=product):
                        member = f"{product}{suffix}"
                        self.rewrite_archive(target, member,
                                             lambda data: data + "PRIVATE_BUILD_ID".encode("utf-16le"),
                                             agent_only=agent_only)
                        with self.assertRaisesRegex(ValueError, "private build identity/path"):
                            release_archive.audit(self.output, self.tag, iter(("PRIVATE_BUILD_ID",)))
                        self.rewrite_archive(target, member, lambda data: executable(target),
                                             agent_only=agent_only)

    def test_extra_release_assets_including_signatures_are_rejected(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        for name in ("SHA256SUMS.asc", "private-report.json", "reirin-v1.2.3-aarch64-macos.tar.gz"):
            with self.subTest(name=name):
                extra = self.output / name
                extra.write_bytes(b"unapproved asset")
                with self.assertRaisesRegex(ValueError, "exact asset whitelist"):
                    release_archive.audit(self.output, self.tag)
                extra.unlink()

    def test_release_asset_symlinks_and_hardlinks_are_rejected(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        path = self.output / release_archive.names(self.tag)[0]
        backup = self.root / "archive-backup"
        path.rename(backup)
        path.symlink_to(backup)
        with self.assertRaisesRegex(ValueError, "unlinked regular files"):
            release_archive.audit(self.output, self.tag)
        path.unlink()
        os.link(backup, path)
        with self.assertRaisesRegex(ValueError, "unlinked regular files"):
            release_archive.audit(self.output, self.tag)

    def test_checksum_manifest_must_exactly_match_archive_digests(self) -> None:
        release_archive.package(self.stage, self.output, self.tag)
        manifest = self.output / "SHA256SUMS"
        manifest.write_text(manifest.read_text(encoding="ascii").replace("  reirin-", " reirin-", 1), encoding="ascii")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS does not exactly match"):
            release_archive.audit(self.output, self.tag)

    def test_nightly_cli_package_and_audit_support_publisher_flags(self) -> None:
        trusted = self.trusted_legal_root()
        command = [sys.executable, str(REPO_ROOT / "scripts/ci/release_archive.py")]
        flags = ["--trusted-legal-root", str(trusted), "--forbid", "PRIVATE_BUILD_ID", "--forbid", "PRIVATE_BUILD_PATH"]
        result = subprocess.run(command + ["package", "nightly", "--stage", str(self.stage), "--output", str(self.output), *flags],
                                cwd=REPO_ROOT, capture_output=True, text=True, check=False)
        self.assertEqual(0, result.returncode, result.stderr)
        digests = json.loads(result.stdout)
        self.assertEqual(set(release_archive.names("nightly")), set(digests))
        result = subprocess.run(command + ["audit", "nightly", "--directory", str(self.output), *flags],
                                cwd=REPO_ROOT, capture_output=True, text=True, check=False)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(digests, json.loads(result.stdout))
        self.rewrite_archive("aarch64-linux-gnu", "reirin-computer", lambda data: data + b"PRIVATE_BUILD_ID", agent_only=True)
        result = subprocess.run(command + ["audit", "nightly", "--directory", str(self.output), *flags],
                                cwd=REPO_ROOT, capture_output=True, text=True, check=False)
        self.assertNotEqual(0, result.returncode)
        self.assertIn("private build identity/path", result.stderr)
        self.assertNotIn("PRIVATE_BUILD_ID", result.stderr)

    def test_cli_rejects_versioned_tags_and_obsolete_modes(self) -> None:
        command = [sys.executable, str(REPO_ROOT / "scripts/ci/release_archive.py")]
        for verb, options in (("package", ["--stage", str(self.stage), "--output", str(self.output)]),
                              ("audit", ["--directory", str(self.output)])):
            with self.subTest(command=verb):
                result = subprocess.run(command + [verb, "v1.2.3", *options], cwd=REPO_ROOT,
                                        capture_output=True, text=True, check=False)
                self.assertNotEqual(0, result.returncode)
                self.assertIn("nightly", result.stderr)
            for option in ("--signed", "--protected-elf-evidence", "--private-inputs", "--max-upload-bytes", "--max-download-bytes"):
                with self.subTest(command=verb, option=option):
                    result = subprocess.run(command + [verb, "nightly", *options, option], cwd=REPO_ROOT,
                                            capture_output=True, text=True, check=False)
                    self.assertNotEqual(0, result.returncode)
                    self.assertIn("unrecognized arguments", result.stderr)
        self.assertFalse(self.output.exists())


class BinaryAuditTests(unittest.TestCase):
    def test_linux_section_metadata_is_required(self) -> None:
        for target in ("x86_64-linux-gnu", "aarch64-linux-gnu"):
            with self.subTest(target=target):
                data = bytearray(executable(target))
                struct.pack_into("<Q", data, 40, 0)
                struct.pack_into("<HHH", data, 58, 0, 0, 0)
                with self.assertRaisesRegex(ValueError, "section table"):
                    release_archive.binary_audit(data, target)

    def test_linux_debug_sections_and_symbols_are_rejected(self) -> None:
        for target in ("x86_64-linux-gnu", "aarch64-linux-gnu"):
            for kind, name in ((1, b".debug_info"), (1, b".zdebug_info"), (1, b".stab"),
                               (1, b".symtab"), (1, b".gnu_debuglink"), (2, b".ordinary")):
                with self.subTest(target=target, kind=kind, name=name):
                    data = bytearray(executable(target))
                    table = b"\0" + name + b"\0"
                    data[192:] = table
                    struct.pack_into("<Q", data, 128 + 32, len(table))
                    struct.pack_into("<IIQQQQIIQQ", data, 64, 1, kind, 0, 0, 0, 0, 0, 0, 1, 0)
                    with self.assertRaisesRegex(ValueError, "debug/symbol"):
                        release_archive.binary_audit(data, target)

    def test_binary_architecture_must_match_target(self) -> None:
        for target in release_archive.TARGETS:
            with self.subTest(target=target):
                data = bytearray(executable(target))
                if "linux" in target:
                    struct.pack_into("<H", data, 18, 0)
                elif "macos" in target:
                    struct.pack_into("<I", data, 4, 0)
                else:
                    struct.pack_into("<H", data, 68, 0)
                with self.assertRaises(ValueError):
                    release_archive.binary_audit(data, target)

    def test_leakage_rules_remain_enforced_for_every_target(self) -> None:
        for target in release_archive.TARGETS:
            for content, message in ((b"/home/private/project", "private-path"),
                                     (b'const std = @import("std")', "source-fragment"),
                                     (b"-----BEGIN PRIVATE KEY-----", "private-key"),
                                     (b"github_pat_" + b"x" * 24, "credential-format")):
                with self.subTest(target=target, message=message):
                    with self.assertRaisesRegex(ValueError, message):
                        release_archive.binary_audit(executable(target) + content, target)
            for content in (b"PRIVATE_BUILD_ID", "PRIVATE_BUILD_ID".encode("utf-16le")):
                with self.subTest(target=target, content=content):
                    with self.assertRaisesRegex(ValueError, "private build identity/path") as caught:
                        release_archive.binary_audit(executable(target) + content, target, iter(("PRIVATE_BUILD_ID",)))
                    self.assertNotIn("PRIVATE_BUILD_ID", str(caught.exception))

    def test_binary_cli_has_no_sectionless_audit_mode(self) -> None:
        with tempfile.TemporaryDirectory(prefix="reirin-binary-cli-") as directory:
            path = Path(directory) / "reirin"
            path.write_bytes(executable("x86_64-linux-gnu"))
            result = subprocess.run(
                [sys.executable, str(REPO_ROOT / "scripts/ci/release_archive.py"), "audit-binary", "x86_64-linux-gnu", str(path), "--protected-elf"],
                cwd=REPO_ROOT, capture_output=True, text=True, check=False,
            )
            self.assertNotEqual(0, result.returncode)
            self.assertIn("unrecognized arguments", result.stderr)


if __name__ == "__main__":
    unittest.main()
