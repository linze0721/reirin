#!/usr/bin/env python3
"""Deterministic nightly archives and binary leakage audits; no product execution.

Only the four supported targets, their exact executable/legal member lists, and
SHA256SUMS may be published. ELF binaries require stripped section metadata;
Mach-O and PE binaries are checked for architecture and debug/symbol leakage.
Controller archives include reirin and reirin-computer; agent-only
archives include only reirin-computer. Every executable receives the same audit.
Private paths, credentials, source fragments, and repeated --forbid values are
rejected during both packaging and archive re-audit.

LICENSE and THIRD_PARTY_NOTICES.md must match --trusted-legal-root exactly (this
script's checkout by default). Never use downloaded stage data as the trusted
legal root. The macOS computer app bundle has a fixed approved identity.
"""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import struct
import tarfile
import zipfile

TARGETS = ("aarch64-macos", "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu")
EPOCH = 946684800  # 2000-01-01, representable by both archive formats.
LEGAL = ("LICENSE", "THIRD_PARTY_NOTICES.md")
BUNDLE_EXECUTABLE = "reirin-computer.app/Contents/MacOS/reirin-computer"
BUNDLE_PLIST = "reirin-computer.app/Contents/Info.plist"
BUNDLE_INFO = b'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>cc.reirin.computer</string>
<key>CFBundleExecutable</key><string>reirin-computer</string>
<key>CFBundleName</key><string>Reirin Computer</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
'''


def tag_value(value):
    if value != "nightly":
        raise ValueError("release tag must be nightly")
    return value


def packages(tag):
    tag_value(tag)
    return [(target, agent_only, f"{'reirin-computer' if agent_only else 'reirin'}-{tag}-{target}.{'zip' if 'windows' in target else 'tar.gz'}")
            for agent_only in (False, True) for target in TARGETS]


def names(tag):
    return [name for _, _, name in packages(tag)]


def members(target, agent_only=False):
    suffix = ".exe" if "windows" in target else ""
    binaries = (f"reirin-computer{suffix}",) if agent_only else (f"reirin{suffix}", f"reirin-computer{suffix}")
    bundle = (BUNDLE_PLIST, BUNDLE_EXECUTABLE) if "macos" in target else ()
    return (*binaries, *bundle, *LEGAL)


def member_mode(member):
    return 0o644 if member in (*LEGAL, BUNDLE_PLIST) else 0o755


def audit_member(member, data, target, forbidden, trusted_legal):
    if member == BUNDLE_PLIST:
        if data != BUNDLE_INFO:
            raise ValueError("macOS bundle metadata differs from the approved identity")
    elif member not in LEGAL:
        binary_audit(data, target, forbidden)
    elif not data:
        raise ValueError("license/notice must not be empty")
    elif data != trusted_legal[member]:
        raise ValueError("archive legal file differs from the trusted checkout")


def _elf_sections_audit(data):
    offset = struct.unpack_from("<Q", data, 40)[0]
    size, count, strings = struct.unpack_from("<HHH", data, 58)
    if offset < 64 or offset % 8 or size != 64 or not count or strings >= count or offset + size * count > len(data):
        raise ValueError("ELF section table is missing or invalid")
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, offset + i * size) for i in range(count)]
    string_section = sections[strings]
    if string_section[1] != 3 or not string_section[5] or string_section[4] + string_section[5] > len(data):
        raise ValueError("invalid ELF section table strings")
    table = data[string_section[4]:string_section[4] + string_section[5]]
    if table[0] or table[-1]:
        raise ValueError("invalid ELF section table strings")
    for section in sections:
        name_offset, kind, _, address, start, length, _, _, alignment, entry_size = section
        if (start > len(data) or (kind != 8 and start + length > len(data))
                or address + length > (1 << 64) - 1
                or (alignment and alignment & (alignment - 1))
                or (entry_size and length % entry_size) or name_offset >= len(table)):
            raise ValueError("invalid ELF section table entry")
        name = table[name_offset:].split(b"\0", 1)[0]
        if (kind == 2 or name.startswith((b".debug", b".zdebug", b".stab"))
                or name in (b".symtab", b".gnu_debuglink", b".gnu_debugaltlink", b".gnu_debugdata", b".gdb_index")):
            raise ValueError("binary audit: ELF debug/symbol section")


def binary_audit(data, target, forbidden=()):
    """Audit ordinary stripped executables and redacted byte-leakage rules."""
    forbidden = tuple(forbidden)
    if len(data) < 64:
        raise ValueError("binary is truncated")
    if "linux" in target:
        if data[:6] != b"\x7fELF\x02\x01":
            raise ValueError("expected little-endian ELF64")
        if struct.unpack_from("<H", data, 18)[0] != (183 if target.startswith("aarch64") else 62):
            raise ValueError("ELF architecture mismatch")
        _elf_sections_audit(data)
    elif "macos" in target:
        if data[:4] != b"\xcf\xfa\xed\xfe" or struct.unpack_from("<I", data, 4)[0] != 0x100000c:
            raise ValueError("expected arm64 Mach-O executable")
        count, command_size = struct.unpack_from("<II", data, 16)
        offset, end = 32, 32 + command_size
        if end > len(data):
            raise ValueError("invalid Mach-O load commands")
        for _ in range(count):
            command, size = struct.unpack_from("<II", data, offset)
            if size < 8 or offset + size > end:
                raise ValueError("invalid Mach-O command")
            if command == 0x19:  # LC_SEGMENT_64
                segment = data[offset + 8:offset + 24].rstrip(b"\0")
                if segment == b"__DWARF":
                    raise ValueError("binary audit: Mach-O DWARF")
                section_count = struct.unpack_from("<I", data, offset + 64)[0]
                if 72 + section_count * 80 > size:
                    raise ValueError("invalid Mach-O sections")
                for index in range(section_count):
                    name = data[offset + 72 + index * 80:offset + 88 + index * 80].rstrip(b"\0")
                    if name.startswith(b"__debug"):
                        raise ValueError("binary audit: Mach-O debug section")
            if command == 2:  # LC_SYMTAB; dynamic symbols are allowed, STABS are not.
                symoff, nsyms = struct.unpack_from("<II", data, offset + 8)
                if symoff + nsyms * 16 > len(data):
                    raise ValueError("invalid Mach-O symbols")
                if any(data[symoff + i * 16 + 4] & 0xe0 for i in range(nsyms)):
                    raise ValueError("binary audit: Mach-O STABS")
            offset += size
        if offset != end:
            raise ValueError("invalid Mach-O command count")
    else:
        if data[:2] != b"MZ":
            raise ValueError("expected PE executable")
        pe = struct.unpack_from("<I", data, 60)[0]
        if pe + 24 > len(data) or data[pe:pe + 4] != b"PE\0\0":
            raise ValueError("invalid PE header")
        machine, count, _, symoff, symbols, optional_size, _ = struct.unpack_from("<HHIIIHH", data, pe + 4)
        if machine != 0x8664 or symoff or symbols:
            raise ValueError("PE architecture mismatch or unstripped COFF symbols")
        optional = pe + 24
        if optional_size < 168 or optional + optional_size + count * 40 > len(data) or struct.unpack_from("<H", data, optional)[0] != 0x20b:
            raise ValueError("invalid PE32+ header")
        sections = []
        for index in range(count):
            header = optional + optional_size + index * 40
            name = data[header:header + 8].rstrip(b"\0")
            if name.startswith(b".debug"):
                raise ValueError("binary audit: PE debug section")
            virtual_size, virtual_address, raw_size, raw_pointer = struct.unpack_from("<IIII", data, header + 8)
            sections.append((virtual_address, max(virtual_size, raw_size), raw_pointer))
        # The Zig linker always records one empty IMAGE_DEBUG_TYPE_REPRO entry. Entries
        # that carry data (CodeView/PDB paths, misc, embedded symbols) are rejected.
        directory_rva, directory_size = struct.unpack_from("<II", data, optional + 112 + 6 * 8)
        if directory_rva or directory_size:
            if directory_size % 28:
                raise ValueError("binary audit: PE debug directory (including CodeView/PDB)")
            directory = next((raw + directory_rva - start for start, size, raw in sections if start <= directory_rva < start + size), None)
            if directory is None or directory + directory_size > len(data):
                raise ValueError("invalid PE debug directory")
            for entry in range(directory, directory + directory_size, 28):
                debug_type, data_size, data_address, data_pointer = struct.unpack_from("<IIII", data, entry + 12)
                if debug_type != 16 or data_size or data_address or data_pointer:
                    raise ValueError("binary audit: PE debug directory (including CodeView/PDB)")
    rules = {
        "private-path": rb"(?:/Users[/]|/home/|/data/reirin|/private/var/|[A-Za-z]:\\(?:Users|agent|build)\\)",
        "source-fragment": rb"(?:const std = @import\(\"std\"\)|@embedFile\(\"|reirin-zig(?:/|\\\\))",
        "private-key": rb"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----",
        "credential-format": rb"(?:github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|glpat-[A-Za-z0-9_-]{20,})",
    }
    for rule, pattern in rules.items():
        for content in (data, data[::2] if b"\0" in data[:4096] else b""):
            if re.search(pattern, content):
                raise ValueError(f"binary audit: {rule} (matched content redacted)")
    for value in forbidden:
        if value and (value.encode() in data or value.encode("utf-16le") in data):
            raise ValueError("binary audit: private build identity/path (redacted)")


def _trusted_legal_files(root):
    root = Path(root) if root is not None else Path(__file__).resolve().parents[2]
    legal = {}
    for member in LEGAL:
        path = root / member
        if path.absolute() != path.resolve() or not path.is_file() or path.stat().st_nlink != 1:
            raise ValueError("trusted legal files must be unlinked regular files without symlink parents")
        legal[member] = path.read_bytes()
    if any(not data for data in legal.values()):
        raise ValueError("trusted checkout legal files must not be empty")
    return legal


def package(stage, output, tag, forbidden=(), *, trusted_legal_root=None):
    tag_value(tag)
    forbidden = tuple(forbidden)
    trusted_legal = _trusted_legal_files(trusted_legal_root)
    output.mkdir(parents=True, exist_ok=False)
    for target, agent_only, name in packages(tag):
        entries = []
        for member in members(target, agent_only):
            if member == BUNDLE_PLIST:
                data = BUNDLE_INFO
            else:
                path = stage / target / ("reirin-computer" if member == BUNDLE_EXECUTABLE else member)
                if path.is_symlink() or not path.is_file():
                    raise ValueError("package input must be a regular allowlisted file")
                data = path.read_bytes()
            audit_member(member, data, target, forbidden, trusted_legal)
            entries.append((member, data, member_mode(member)))
        archive = output / name
        if name.endswith(".zip"):
            with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zipped:
                for member, data, mode in entries:
                    info = zipfile.ZipInfo(member, (2000, 1, 1, 0, 0, 0))
                    info.create_system = 3
                    info.external_attr = (0o100000 | mode) << 16
                    info.compress_type = zipfile.ZIP_DEFLATED
                    zipped.writestr(info, data, compresslevel=9)
        else:
            with archive.open("wb") as raw, gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=0, compresslevel=9) as compressed, tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as tar:
                for member, data, mode in entries:
                    info = tarfile.TarInfo(member)
                    info.size, info.mode, info.mtime = len(data), mode, EPOCH
                    info.uid = info.gid = 0
                    info.uname = info.gname = ""
                    tar.addfile(info, io.BytesIO(data))
    (output / "SHA256SUMS").write_text("".join(f"{hashlib.sha256((output / name).read_bytes()).hexdigest()}  {name}\n" for name in names(tag)), encoding="ascii")
    return _audit(output, tag, forbidden, trusted_legal)


def audit(directory, tag, forbidden=(), *, trusted_legal_root=None):
    tag_value(tag)
    forbidden = tuple(forbidden)
    trusted_legal = _trusted_legal_files(trusted_legal_root)
    return _audit(directory, tag, forbidden, trusted_legal)


def _audit(directory, tag, forbidden, trusted_legal):
    expected = names(tag) + ["SHA256SUMS"]
    if sorted(p.name for p in directory.iterdir()) != sorted(expected):
        raise ValueError("release directory does not match exact asset whitelist")
    for name in expected:
        path = directory / name
        if path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1:
            raise ValueError("release assets must be unlinked regular files")
    checksums = "".join(f"{hashlib.sha256((directory / name).read_bytes()).hexdigest()}  {name}\n" for name in names(tag))
    if (directory / "SHA256SUMS").read_text(encoding="ascii") != checksums:
        raise ValueError("SHA256SUMS does not exactly match allowlisted archive digests")
    for target, agent_only, name in packages(tag):
        path = directory / name
        expected_members = members(target, agent_only)
        if name.endswith(".zip"):
            with zipfile.ZipFile(path) as zipped:
                if zipped.comment or zipped.namelist() != list(expected_members):
                    raise ValueError("ZIP members/comment violate whitelist")
                entries = []
                for info in zipped.infolist():
                    mode = member_mode(info.filename)
                    if info.extra or info.comment or info.date_time != (2000, 1, 1, 0, 0, 0) or info.create_system != 3 or info.external_attr != (0o100000 | mode) << 16 or info.flag_bits & 1:
                        raise ValueError("ZIP metadata is not normalized")
                    entries.append((info.filename, zipped.read(info)))
        else:
            header = path.read_bytes()[:10]
            if header[:4] != b"\x1f\x8b\x08\x00" or header[4:8] != b"\0" * 4:
                raise ValueError("gzip metadata is not normalized")
            with tarfile.open(path, "r:gz") as tar:
                infos = tar.getmembers()
                if [info.name for info in infos] != list(expected_members):
                    raise ValueError("tar members violate whitelist")
                entries = []
                for info in infos:
                    mode = member_mode(info.name)
                    if not info.isfile() or info.uid or info.gid or info.uname or info.gname or info.mtime != EPOCH or info.mode != mode or info.pax_headers or info.linkname:
                        raise ValueError("tar metadata is not normalized")
                    entries.append((info.name, tar.extractfile(info).read()))
        for member, data in entries:
            audit_member(member, data, target, forbidden, trusted_legal)
    return {name: hashlib.sha256((directory / name).read_bytes()).hexdigest() for name in names(tag)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    package_command = commands.add_parser("package")
    package_command.add_argument("--stage", type=Path, required=True)
    package_command.add_argument("--output", type=Path, required=True)
    audit_command = commands.add_parser("audit")
    audit_command.add_argument("--directory", type=Path, required=True)
    for archive in (package_command, audit_command):
        archive.add_argument("tag", choices=("nightly",))
        archive.add_argument("--forbid", action="append", default=[])
        archive.add_argument("--trusted-legal-root", type=Path, help=(
            "trusted checkout containing exact LICENSE and THIRD_PARTY_NOTICES.md bytes; "
            "defaults to this script's repository root; never use the downloaded stage"))
    binary = commands.add_parser("audit-binary")
    binary.add_argument("target", choices=TARGETS)
    binary.add_argument("binary", type=Path)
    binary.add_argument("--forbid", action="append", default=[])
    args = parser.parse_args()
    if args.command == "audit-binary":
        if args.binary.is_symlink() or not args.binary.is_file():
            parser.error("binary input must be a regular file")
        binary_audit(args.binary.read_bytes(), args.target, args.forbid)
        report = {"target": args.target, "binary": args.binary.name}
    elif args.command == "package":
        report = package(args.stage, args.output, args.tag, args.forbid,
                         trusted_legal_root=args.trusted_legal_root)
    else:
        report = audit(args.directory, args.tag, args.forbid, trusted_legal_root=args.trusted_legal_root)
    print(json.dumps(report, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, struct.error, tarfile.TarError, zipfile.BadZipFile) as error:
        raise SystemExit(f"release audit: {error}")
