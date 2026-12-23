from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]


class PgsoBuildStepTests(unittest.TestCase):
    def llvm_tool(self, name: str) -> str:
        root = os.environ.get("PGSO_LLVM_BIN")
        tool = shutil.which(str(pathlib.Path(root) / name) if root else name)
        if tool is None:
            self.skipTest(f"{name} required; set PGSO_LLVM_BIN or PATH to LLVM 21 tools")
        return tool

    def assert_emits_bitcode(self, selector: str, output_name: str) -> None:
        link_args = []
        if selector == "reirin":
            link_args = [f"-Dpgso-llvm-link={self.llvm_tool('llvm-link')}"]
            llvm_nm = self.llvm_tool("llvm-nm")
        with tempfile.TemporaryDirectory(prefix="reirin-pgso-build-step-") as tmp:
            result = subprocess.run(
                [
                    "zig",
                    "build",
                    "pgso-ir",
                    f"-Dpgso-artifact={selector}",
                    "-Doptimize=ReleaseSafe",
                    "-Dtarget=aarch64-macos",
                    *link_args,
                    "--prefix",
                    tmp,
                ],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=False,
            )

            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            bitcode = pathlib.Path(tmp) / "pgso" / output_name
            self.assertGreater(bitcode.stat().st_size, 0)
            with bitcode.open("rb") as stream:
                self.assertEqual(b"BC\xc0\xde", stream.read(4))
            if selector == "reirin":
                symbols = subprocess.run(
                    [llvm_nm, "--defined-only", "--format=posix", str(bitcode)],
                    capture_output=True, text=True, check=True,
                )
                self.assertEqual("", symbols.stderr)
                for name in (
                    "reirin_js_new", "reirin_js_poll", "reirin_js_resume", "reirin_js_free",
                    "JS_NewRuntime", "js_dtoa", "lre_compile", "unicode_normalize",
                ):
                    self.assertRegex(symbols.stdout, rf"(?m)^_?{name} t ")
                undefined = subprocess.run(
                    [llvm_nm, "--undefined-only", "--format=posix", str(bitcode)],
                    capture_output=True, text=True, check=True,
                )
                self.assertEqual("", undefined.stderr)
                self.assertNotRegex(undefined.stdout, r"(?m)^_?(?:reirin_js_|JS_|js_|lre_|unicode_)[^ ]* U ")

    def test_reirin_ir_step_requires_the_configured_llvm_linker(self) -> None:
        result = subprocess.run(
            ["zig", "build", "pgso-ir", "-Dpgso-artifact=reirin", "-Doptimize=ReleaseSafe"],
            cwd=REPO_ROOT, capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertIn("requires -Dpgso-llvm-link", result.stdout + result.stderr)

    def test_reirin_ir_step_rejects_non_release_safe_input(self) -> None:
        result = subprocess.run(
            ["zig", "build", "pgso-ir", "-Dpgso-artifact=reirin", "-Dpgso-llvm-link=not-executed"],
            cwd=REPO_ROOT, capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(0, result.returncode)
        self.assertIn("requires -Doptimize=ReleaseSafe", result.stdout + result.stderr)

    def test_ir_step_requires_artifact_selection(self) -> None:
        result = subprocess.run(
            ["zig", "build", "pgso-ir"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )

        self.assertNotEqual(0, result.returncode)
        self.assertIn(
            "pgso-ir requires -Dpgso-artifact",
            result.stdout + result.stderr,
        )

    def test_reirin_ir_step_emits_release_safe_bitcode(self) -> None:
        self.assert_emits_bitcode("reirin", "reirin.bc")

    def test_benchmark_ir_step_emits_release_safe_bitcode(self) -> None:
        cases = {
            "file_index": "file-index.bc",
            "ui_activity": "ui-activity.bc",
            "approval_review": "approval-review.bc",
        }
        for selector, output_name in cases.items():
            with self.subTest(selector=selector):
                self.assert_emits_bitcode(selector, output_name)


if __name__ == "__main__":
    unittest.main()
