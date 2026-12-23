from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts.pgso.corpus import (
    Corpus,
    CorpusRunError,
    Scenario,
    load_corpus,
    run_behavior_corpus,
    run_corpus,
)
from scripts.pgso.model import PgsoError
from scripts.pgso.runner import CommandResult


class PgsoCorpusTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(
            prefix="reirin-pgso-corpus-"
        )
        self.root = pathlib.Path(self.temporary_directory.name).resolve()
        (self.root / "tests" / "e2e").mkdir(parents=True)
        for test_file in (
            "notifications.test.ts",
            "tui-agent.test.ts",
        ):
            (self.root / "tests" / "e2e" / test_file).write_text("test")
        self.manifest_path = self.root / "corpus.json"

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def direct_scenarios(self) -> list[dict[str, object]]:
        commands = (
            ("direct-help", ("help",)),
            ("direct-version", ("--version",)),
            ("direct-status", ("status", "--json")),
            ("direct-doctor", ("doctor", "--json")),
            ("direct-sessions", ("sessions", "--json")),
        )
        return [
            {
                "name": name,
                "argv": ["{binary}", *arguments],
                "cwd": ".",
                "env_unset": [],
                "timeout_seconds": 30,
                "requires_tmux": False,
            }
            for name, arguments in commands
        ]

    def manifest(self) -> dict[str, object]:
        return {
            "version": 1,
            "intentional_exclusions": {
                "notifications.test.ts": "sound-related",
                "tui-agent.test.ts": "requires a real model credential",
            },
            "scenarios": self.direct_scenarios(),
            "verification_scenarios": [],
        }

    def write_manifest(self, payload: dict[str, object]) -> pathlib.Path:
        self.manifest_path.write_text(json.dumps(payload))
        return self.manifest_path

    def e2e_scenario(self, test_file: str) -> dict[str, object]:
        return {
            "name": f"e2e-{test_file.removesuffix('.test.ts')}",
            "argv": ["bun", "test", "--max-concurrency", "1", f"./{test_file}"],
            "cwd": "tests/e2e",
            "env_unset": ["FAKE_PROVIDER_KEY", "E2E_LIVE_SETTINGS"],
            "timeout_seconds": 60,
            "requires_tmux": True,
            "test_file": test_file,
        }

    def test_behavior_cli_runs_bounded_parallel_jobs_and_reports_every_failure(self) -> None:
        state = self.root / "state"
        state.mkdir()
        fake_bun = self.root / "fake-bun"
        fake_bun.write_text(
            f"#!{sys.executable}\n"
            "import fcntl, os, pathlib, sys, time\n"
            "state = pathlib.Path(os.environ['TEST_STATE'])\n"
            "name = pathlib.Path(sys.argv[-1]).name\n"
            "parallel = (state / 'parallel').exists()\n"
            "assert pathlib.Path('../../zig-out/bin/reirin').read_bytes() == b'candidate'\n"
            "with pathlib.Path('../../zig-out/bin/.reirin-update.lock').open('r') as update_lock:\n"
            "    try:\n"
            "        fcntl.flock(update_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)\n"
            "    except BlockingIOError:\n"
            "        pass\n"
            "    else:\n"
            "        raise AssertionError('corpus allowed an update install')\n"
            "with (state / 'lock').open('w') as lock:\n"
            "    fcntl.flock(lock, fcntl.LOCK_EX)\n"
            "    active = len(list(state.glob('*.active')))\n"
            "    assert active < (2 if parallel else 1), active\n"
            "    marker = state / (name + '.active')\n"
            "    marker.touch()\n"
            "    (state / (name + '.started')).write_text(os.environ['TMUX_TMPDIR'])\n"
            "try:\n"
            "    if parallel and name in ('first.test.ts', 'second.test.ts'):\n"
            "        deadline = time.monotonic() + 5\n"
            "        while len(list(state.glob('*.started'))) < 2:\n"
            "            assert time.monotonic() < deadline, 'scenarios did not overlap'\n"
            "            time.sleep(0.01)\n"
            "    if name == 'keychain.test.ts':\n"
            "        assert len(list(state.glob('*.active'))) == 1\n"
            "        assert pathlib.Path(os.environ['HOME'], 'Library', 'Keychains').is_symlink()\n"
            "    print(name * 500)\n"
            "    sys.exit({'first.test.ts': 23, 'second.test.ts': 29}.get(name, 0))\n"
            "finally:\n"
            "    marker.unlink()\n"
        )
        fake_bun.chmod(0o755)
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")
        canonical = self.root / "zig-out" / "bin" / "reirin"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"original")
        original_inode = canonical.stat().st_ino
        host_home = self.root / "host-home"
        (host_home / "Library" / "Keychains").mkdir(parents=True)
        manifest_dir = self.root / "scripts" / "pgso"
        manifest_dir.mkdir(parents=True)
        self.manifest_path = manifest_dir / "corpus.json"
        payload = self.manifest()
        selected = ["first.test.ts", "second.test.ts", "third.test.ts", "keychain.test.ts"]
        for test_file in (*selected, "unselected.test.ts"):
            (self.root / "tests" / "e2e" / test_file).touch()
        payload["verification_scenarios"] = [
            dict(
                self.e2e_scenario(test_file),
                requires_tmux=False,
                allow_keychain=test_file == "keychain.test.ts",
                env_set={"TEST_STATE": str(state)},
            )
            for test_file in (*selected, "unselected.test.ts")
        ]
        manifest = self.write_manifest(payload)

        for jobs in (1, 2):
            with self.subTest(jobs=jobs):
                if jobs == 2:
                    (state / "parallel").touch()
                output = self.root / f"behavior-{jobs}"
                completed = subprocess.run(
                    [
                        sys.executable, "-m", "scripts.pgso.corpus", "--manifest", str(manifest),
                        "--behavior", str(output), "--binary", str(binary), "--bun", str(fake_bun),
                        "--jobs", str(jobs),
                        *(argument for test_file in selected for argument in ("--only", test_file)),
                    ],
                    env={**os.environ, "HOME": str(host_home)},
                    capture_output=True,
                    text=True,
                    timeout=20,
                    check=False,
                )
                self.assertEqual(1, completed.returncode, completed.stderr)
                self.assertEqual(
                    "behavior corpus: 2/4 scenarios passed", completed.stdout.splitlines()[-1]
                )
                self.assertIn("FAIL e2e-first", completed.stderr.splitlines())
                self.assertIn("FAIL e2e-second", completed.stderr.splitlines())
                self.assertIn("scenario failed: e2e-first: command failed with exit code 23", completed.stderr)
                self.assertIn("scenario failed: e2e-second: command failed with exit code 29", completed.stderr)
                for test_file in selected:
                    self.assertIn(test_file * 500, completed.stdout.splitlines())
                markers = list(state.glob("*.started"))
                tmux_dirs = {pathlib.Path(marker.read_text()) for marker in markers}
                self.assertEqual(len(selected), len(tmux_dirs))
                self.assertTrue(all(not directory.exists() for directory in tmux_dirs))
                for marker in markers:
                    marker.unlink()
                self.assertEqual(len(selected), len(list(output.glob("*/logs/*.json"))))
                self.assertEqual(b"original", canonical.read_bytes())
                self.assertEqual(original_inode, canonical.stat().st_ino)

    def test_load_rejects_duplicate_names(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(dict(scenarios[0]))

        with self.assertRaisesRegex(PgsoError, "duplicate scenario name"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_separates_training_and_verification_scenarios(self) -> None:
        test_file = "new-feature.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        verification = payload["verification_scenarios"]
        assert isinstance(verification, list)
        verification.append(self.e2e_scenario(test_file))

        corpus = load_corpus(self.write_manifest(payload), repo_root=self.root)

        self.assertEqual(5, len(corpus.scenarios))
        self.assertEqual(
            ("e2e-new-feature",),
            tuple(scenario.name for scenario in corpus.verification_scenarios),
        )
        self.assertEqual(6, len(corpus.candidate_scenarios))

    def test_load_rejects_duplicate_test_files_across_phases(self) -> None:
        test_file = "shared.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        verification = payload["verification_scenarios"]
        assert isinstance(scenarios, list)
        assert isinstance(verification, list)
        scenarios.append(self.e2e_scenario(test_file))
        duplicate = self.e2e_scenario(test_file)
        duplicate["name"] = "e2e-shared-verification"
        verification.append(duplicate)

        with self.assertRaisesRegex(PgsoError, "duplicate corpus test file"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_unclassified_e2e_files(self) -> None:
        test_file = "forgotten-feature.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")

        with self.assertRaisesRegex(
            PgsoError,
            "unclassified E2E test file: forgotten-feature.test.ts",
        ):
            load_corpus(self.write_manifest(self.manifest()), repo_root=self.root)

    def test_load_rejects_stale_exclusions(self) -> None:
        payload = self.manifest()
        exclusions = payload["intentional_exclusions"]
        assert isinstance(exclusions, dict)
        exclusions["removed.test.ts"] = "removed from the suite"

        with self.assertRaisesRegex(
            PgsoError,
            "excluded E2E test file does not exist: removed.test.ts",
        ):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_multiple_classifications(self) -> None:
        test_file = "classified-twice.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        exclusions = payload["intentional_exclusions"]
        assert isinstance(scenarios, list)
        assert isinstance(exclusions, dict)
        scenarios.append(self.e2e_scenario(test_file))
        exclusions[test_file] = "also excluded"

        with self.assertRaisesRegex(PgsoError, "multiple corpus classifications"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_path_traversal(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[0]["cwd"] = "../outside"

        with self.assertRaisesRegex(PgsoError, "cwd escapes repository"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_a_missing_test_file(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.e2e_scenario("missing.test.ts"))

        with self.assertRaisesRegex(PgsoError, "test file does not exist"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_binds_each_test_file_to_its_exact_bun_command(self) -> None:
        test_file = "cli.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenario = self.e2e_scenario(test_file)
        scenario["argv"] = ["bun", "test", "./different.test.ts"]
        scenarios.append(scenario)

        with self.assertRaisesRegex(PgsoError, "test command mismatch"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_an_empty_command_or_nonpositive_timeout(self) -> None:
        cases = (("argv", []), ("timeout_seconds", 0))
        for field, value in cases:
            with self.subTest(field=field):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[0][field] = value
                with self.assertRaises(PgsoError):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_invalid_profile_runs(self) -> None:
        for value in (True, 0, 101, 1.5):
            with self.subTest(value=value):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[-1]["profile_runs"] = value
                with self.assertRaisesRegex(PgsoError, "profile_runs"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_profile_runs_for_e2e_scenarios(self) -> None:
        test_file = "profile-repeat.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenario = self.e2e_scenario(test_file)
        scenario["profile_runs"] = 2
        scenarios.append(scenario)

        with self.assertRaisesRegex(PgsoError, "profile_runs"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_sound_and_nondeterministic_test_files(self) -> None:
        for test_file in (
            "notifications.test.ts",
            "tui-agent.test.ts",
            "web-search-live.test.ts",
        ):
            with self.subTest(test_file=test_file):
                (self.root / "tests" / "e2e" / test_file).write_text("test")
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios.append(self.e2e_scenario(test_file))
                with self.assertRaisesRegex(PgsoError, "forbidden corpus test"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_requires_every_direct_command(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.pop()

        with self.assertRaisesRegex(PgsoError, "missing required direct command"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_environment_keys_owned_by_the_runner(self) -> None:
        for key in (
            "HOME",
            "LLVM_PROFILE_FILE",
            "TMUX",
            "TMUX_TMPDIR",
            "FAKE_PROVIDER_KEY",
            "E2E_DISABLE_DOTENV",
            "E2E_LIVE_SETTINGS",
            "E2E_REAL_API",
        ):
            with self.subTest(key=key):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[0]["env_set"] = {key: "unsafe"}
                with self.assertRaisesRegex(PgsoError, "reserved environment key"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_skipped_scenarios(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[0]["skip_reason"] = "not applicable"

        with self.assertRaisesRegex(PgsoError, "cannot be skipped"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_production_manifest_classifies_every_e2e_file(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        corpus = load_corpus(
            repo_root / "scripts" / "pgso" / "corpus.json",
            repo_root=repo_root,
        )

        self.assertEqual(
            {
                "direct-help": 100,
                "direct-status": 100,
                "direct-sessions": 100,
            },
            {
                scenario.name: scenario.profile_runs
                for scenario in corpus.scenarios
                if scenario.name
                in ("direct-help", "direct-status", "direct-sessions")
            },
        )
        self.assertEqual(
            ("e2e-cli", "e2e-mcp-auth"),
            tuple(
                scenario.name
                for scenario in corpus.scenarios
                if scenario.allow_keychain
            ),
        )
        self.assertEqual(
            (),
            tuple(
                scenario.name
                for scenario in corpus.verification_scenarios
                if scenario.allow_keychain
            ),
        )

        discovered = tuple(
            sorted(
                path.name
                for path in (repo_root / "tests" / "e2e").glob("*.test.ts")
            )
        )
        excluded_test_files = tuple(
            test_file for test_file, _ in corpus.intentional_exclusions
        )
        self.assertEqual(
            discovered,
            tuple(sorted((*corpus.test_files, *excluded_test_files))),
        )

    def test_behavior_corpus_adds_verification_only_scenarios(self) -> None:
        training = self.make_scenario("training")
        verification = dataclasses_replace_test_file(
            self.make_scenario("verification"), "verification.test.ts"
        )
        corpus = Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=(training,),
            verification_scenarios=(verification,),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
            ),
        )
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")
        calls: list[tuple[str, ...]] = []

        def command_runner(argv, **kwargs):
            calls.append(tuple(argv))
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual("training", calls[0][1])
        self.assertEqual(
            ("bun", "test", "--no-env-file", "--max-concurrency", "1", "./verification.test.ts"),
            calls[1],
        )
        self.assertEqual(2, result.passed)

    def test_training_corpus_omits_verification_only_scenarios(self) -> None:
        training = self.make_scenario("training")
        verification = self.make_scenario("verification")
        corpus = Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=(training,),
            verification_scenarios=(verification,),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
            ),
        )

        result, calls, _, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual(["training"], [call["argv"][1] for call in calls])

    def make_scenario(
        self,
        name: str,
        *,
        requires_tmux: bool = False,
    ) -> Scenario:
        return Scenario(
            name=name,
            argv=("{binary}", name),
            cwd=".",
            env_set=(),
            env_unset=("PGSO_UNSET_ME",),
            timeout_seconds=5,
            requires_tmux=requires_tmux,
            allow_keychain=False,
            test_file=None,
        )

    def make_corpus(self, *scenarios: Scenario) -> Corpus:
        return Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=tuple(scenarios),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
            ),
        )

    def run_fixture(
        self,
        corpus: Corpus,
        *,
        fail_scenario: str | None = None,
        omit_profile_for: str | None = None,
    ):
        output = self.root / "output"
        profile_dir = output / "profiles" / "raw"
        profile_dir.mkdir(parents=True, exist_ok=True)
        merged_profile = output / "profiles" / "merged.profdata"
        binary = self.root / "instrumented-reirin"
        binary.write_bytes(b"instrumented")
        calls: list[dict[str, object]] = []
        merges: list[tuple[str, ...]] = []

        def command_runner(argv, **kwargs):
            environment = kwargs["env"]
            scenario_name = argv[1]
            calls.append(
                {
                    "argv": tuple(argv),
                    "env": dict(environment),
                    "cwd": kwargs["cwd"],
                }
            )
            if scenario_name == fail_scenario:
                raise PgsoError(f"failed scenario: {scenario_name}")
            if scenario_name != omit_profile_for:
                pattern = environment["LLVM_PROFILE_FILE"]
                raw = pathlib.Path(
                    pattern.replace("%m", "module")
                    .replace("%p", str(len(calls)))
                    .replace("%c", "")
                )
                raw.write_bytes(scenario_name.encode())
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.25,
            )

        def profile_merger(toolchain, raw_profiles, merged, log_path):
            merges.append(tuple(path.name for path in raw_profiles))
            merged.write_bytes(b"merged")
            for raw in raw_profiles:
                raw.unlink()
            return len(raw_profiles)

        result = run_corpus(
            corpus,
            binary,
            profile_dir,
            merged_profile,
            toolchain=object(),
            command_runner=command_runner,
            profile_merger=profile_merger,
        )
        return result, calls, merges, binary, merged_profile

    def test_run_uses_a_hermetic_environment_and_owns_per_scenario_profiles(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("second"),
        )
        with mock.patch.dict(
            os.environ,
            {
                "PGSO_INHERITED": "yes",
                "PGSO_UNSET_ME": "remove",
                "TMUX": "/tmp/user-tmux,1,0",
                "TMUX_PANE": "%1",
                "E2E_LIVE_SETTINGS": "/must-not-leak/settings.json",
                "E2E_REAL_API": "1",
            },
            clear=False,
        ):
            result, calls, merges, binary, merged = self.run_fixture(corpus)

        self.assertEqual(2, result.passed)
        self.assertEqual(0, result.skipped)
        self.assertEqual(0, result.failed)
        self.assertEqual(2, result.merged_raw_profiles)
        self.assertFalse((self.root / "zig-out" / "bin" / "reirin").exists())
        self.assertTrue(merged.is_file())
        self.assertEqual(2, len(calls))
        self.assertNotIn("PGSO_INHERITED", calls[0]["env"])
        self.assertNotIn("PGSO_UNSET_ME", calls[0]["env"])
        self.assertNotIn("TMUX", calls[0]["env"])
        self.assertNotIn("TMUX_PANE", calls[0]["env"])
        self.assertNotIn("E2E_LIVE_SETTINGS", calls[0]["env"])
        self.assertNotIn("E2E_REAL_API", calls[0]["env"])
        self.assertEqual("1", calls[0]["env"]["E2E_DISABLE_DOTENV"])
        self.assertEqual(os.environ["PATH"], calls[0]["env"]["PATH"])
        self.assertEqual(
            str(self.root / "output" / "profiles" / "home" / "first"),
            calls[0]["env"]["HOME"],
        )
        for call in calls:
            profile = pathlib.Path(call["env"]["HOME"]) / ".reirin"
            self.assertEqual(
                {
                    "notifications": {"turn_end": False, "attention_required": False, "max": False},
                    "telemetry": {"enabled": False},
                },
                json.loads((profile / "settings.json").read_text()),
            )
            self.assertEqual(
                {
                    "skip_onboarding": True,
                    "disable_keychain": True,
                    "no_update_check": True,
                    "update_base_url": "http://127.0.0.1:9",
                },
                json.loads((profile / "test.json").read_text()),
            )
        self.assertEqual(
            "set-option -g history-limit 100000\n",
            (
                self.root
                / "output"
                / "profiles"
                / "home"
                / "first"
                / ".tmux.conf"
            ).read_text(),
        )
        patterns = [call["env"]["LLVM_PROFILE_FILE"] for call in calls]
        self.assertNotEqual(patterns[0], patterns[1])
        self.assertTrue(all("%m-%p-%c.profraw" in pattern for pattern in patterns))
        self.assertEqual(("first-module-1-.profraw",), merges[0])
        self.assertEqual(("second-module-2-.profraw",), merges[1])

    def test_training_profile_runs_repeat_one_direct_scenario(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[-1]["profile_runs"] = 3
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])

        result, calls, merges, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual(0.75, result.results[0].elapsed_seconds)
        self.assertEqual(3, result.merged_raw_profiles)
        self.assertEqual(3, len(calls))
        self.assertEqual(
            (
                "direct-sessions-module-1-.profraw",
                "direct-sessions-module-2-.profraw",
                "direct-sessions-module-3-.profraw",
            ),
            merges[0],
        )

    def test_behavior_corpus_ignores_training_profile_runs(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[-1]["profile_runs"] = 3
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")
        calls: list[tuple[str, ...]] = []

        def command_runner(argv, **kwargs):
            calls.append(tuple(argv))
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual(1, result.passed)
        self.assertEqual(1, len(calls))

    def test_run_cleans_the_isolated_tmux_server(self) -> None:
        marker = self.root / "tmux-cleaned"
        fake_bin = self.root / "fake-bin"
        fake_bin.mkdir()
        tmux = fake_bin / "tmux"
        tmux.write_text(
            "#!/bin/sh\nprintf '%s' \"$TMUX_TMPDIR\" > \"$PGSO_TMUX_MARKER\"\n"
        )
        tmux.chmod(0o755)
        scenario = dataclasses_replace_env(
            self.make_scenario("tui", requires_tmux=True),
            ("PGSO_TMUX_MARKER", str(marker)),
        )
        corpus = self.make_corpus(scenario)

        with mock.patch.dict(
            os.environ,
            {"PATH": f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}"},
            clear=False,
        ):
            self.run_fixture(corpus)

        tmux_tmp = pathlib.Path(marker.read_text())
        self.assertEqual(pathlib.Path("/tmp"), tmux_tmp.parent)
        self.assertTrue(tmux_tmp.name.startswith("reirinp-tmux-"))
        self.assertLess(len(f"{tmux_tmp}/tmux-501/default".encode()), 104)
        self.assertFalse(tmux_tmp.exists())

    def test_tmux_e2e_retries_once_with_fresh_state_and_profiles(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("tui-retry", requires_tmux=True),
            "tui-retry.test.ts",
        )
        corpus = self.make_corpus(scenario)
        output = self.root / "retry-output"
        profile_dir = output / "profiles" / "raw"
        profile_dir.mkdir(parents=True)
        binary = self.root / "retry-instrumented-reirin"
        binary.write_bytes(b"instrumented")
        calls: list[dict[str, str]] = []
        merged_profiles: list[str] = []
        cleaned_tmux_dirs: list[pathlib.Path] = []

        def command_runner(argv, **kwargs):
            environment = dict(kwargs["env"])
            calls.append(environment)
            home = pathlib.Path(environment["HOME"])
            stale = home / "failed-attempt"
            pattern = environment["LLVM_PROFILE_FILE"]
            raw = pathlib.Path(
                pattern.replace("%m", "module")
                .replace("%p", str(len(calls)))
                .replace("%c", "")
            )
            raw.write_bytes(f"attempt-{len(calls)}".encode())
            if len(calls) == 1:
                stale.write_text("stale")
                raise PgsoError("transient tmux failure")
            self.assertFalse(stale.exists())
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.25,
            )

        def profile_merger(_toolchain, raw_profiles, merged, _log_path):
            merged_profiles.extend(path.name for path in raw_profiles)
            merged.write_bytes(b"merged")
            for raw in raw_profiles:
                raw.unlink()
            return len(raw_profiles)

        def cleanup_tmux(_environment, tmux_dir):
            cleaned_tmux_dirs.append(tmux_dir)
            tmux_dir.rmdir()

        with mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux):
            result = run_corpus(
                corpus,
                binary,
                profile_dir,
                output / "profiles" / "merged.profdata",
                toolchain=object(),
                command_runner=command_runner,
                profile_merger=profile_merger,
            )

        self.assertEqual(1, result.passed)
        self.assertEqual(2, len(calls))
        self.assertNotEqual(calls[0]["TMUX_TMPDIR"], calls[1]["TMUX_TMPDIR"])
        self.assertEqual(2, len(cleaned_tmux_dirs))
        self.assertEqual(["tui-retry-module-2-.profraw"], merged_profiles)

    def test_tmux_e2e_second_failure_remains_fatal(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("tui-fails", requires_tmux=True),
            "tui-fails.test.ts",
        )
        corpus = self.make_corpus(scenario)
        binary = self.root / "failed-candidate-reirin"
        binary.write_bytes(b"candidate")
        calls = 0

        def command_runner(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise PgsoError("persistent tmux failure")

        def cleanup_tmux(_environment, tmux_dir):
            tmux_dir.rmdir()

        with (
            mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux),
            self.assertRaises(CorpusRunError),
        ):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "failed-behavior-output",
                command_runner=command_runner,
            )

        self.assertEqual(2, calls)

    def test_binary_replacement_is_fatal_even_if_the_tmux_command_fails(self) -> None:
        for command_fails in (False, True):
            with self.subTest(command_fails=command_fails):
                scenario = dataclasses_replace_test_file(
                    self.make_scenario("tui-replaces-binary", requires_tmux=True),
                    "tui-replaces-binary.test.ts",
                )
                canonical = self.root / "zig-out" / "bin" / "reirin"
                canonical.parent.mkdir(parents=True, exist_ok=True)
                canonical.write_bytes(b"built binary")
                calls = 0

                def command_runner(argv, **_kwargs):
                    nonlocal calls
                    calls += 1
                    if calls == 1:
                        replacement = canonical.with_suffix(".nightly")
                        replacement.write_bytes(b"nightly binary")
                        replacement.replace(canonical)
                        if command_fails:
                            raise PgsoError("test command failed")
                    return CommandResult(tuple(argv), 0, "", "", 0.1)

                with (
                    mock.patch("scripts.pgso.corpus._cleanup_tmux", lambda _, path: path.rmdir()),
                    self.assertRaisesRegex(CorpusRunError, "tui-replaces-binary.*shared binary was replaced"),
                ):
                    run_behavior_corpus(
                        self.make_corpus(scenario),
                        canonical,
                        self.root / f"replacement-output-{command_fails}",
                        command_runner=command_runner,
                    )

                self.assertEqual(1, calls)

    def test_non_tmux_e2e_failure_is_not_retried(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("plain-e2e"),
            "plain-e2e.test.ts",
        )
        corpus = self.make_corpus(scenario)
        binary = self.root / "plain-candidate-reirin"
        binary.write_bytes(b"candidate")
        calls = 0

        def command_runner(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise PgsoError("plain failure")

        with self.assertRaises(CorpusRunError):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "plain-behavior-output",
                command_runner=command_runner,
            )

        self.assertEqual(1, calls)

    def test_keychain_access_is_scoped_to_the_declared_scenario_home(self) -> None:
        host_home = self.root / "host-home"
        host_keychains = host_home / "Library" / "Keychains"
        host_keychains.mkdir(parents=True)
        scenario = dataclasses_replace_allow_keychain(
            self.make_scenario("keychain")
        )

        with mock.patch.object(pathlib.Path, "home", return_value=host_home):
            self.run_fixture(self.make_corpus(scenario))

        link = (
            self.root
            / "output"
            / "profiles"
            / "home"
            / "keychain"
            / "Library"
            / "Keychains"
        )
        self.assertTrue(link.is_symlink())
        self.assertEqual(host_keychains.resolve(), link.resolve())
        self.assertEqual(
            {"skip_onboarding": True, "no_update_check": True, "update_base_url": "http://127.0.0.1:9"},
            json.loads((link.parents[1] / ".reirin" / "test.json").read_text()),
        )

    def test_run_stops_and_records_a_failed_scenario(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("broken"),
            self.make_scenario("never-runs"),
        )

        with self.assertRaises(CorpusRunError) as raised:
            self.run_fixture(corpus, fail_scenario="broken")

        self.assertEqual(1, raised.exception.result.passed)
        self.assertEqual(1, raised.exception.result.failed)
        self.assertEqual(2, len(raised.exception.result.results))

    def test_run_stops_when_a_successful_scenario_writes_no_profile(self) -> None:
        corpus = self.make_corpus(self.make_scenario("missing-profile"))

        with self.assertRaisesRegex(CorpusRunError, "produced no raw profile"):
            self.run_fixture(corpus, omit_profile_for="missing-profile")

    def test_behavior_corpus_restores_the_previous_canonical_binary(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first"))
        canonical = self.root / "zig-out" / "bin" / "reirin"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"stale")
        stale_inode = canonical.stat().st_ino
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")

        def command_runner(argv, **kwargs):
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual(b"stale", canonical.read_bytes())
        self.assertEqual(stale_inode, canonical.stat().st_ino)

    def test_interruption_cleans_tmux_and_restores_the_canonical_binary(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first", requires_tmux=True))
        canonical = self.root / "zig-out" / "bin" / "reirin"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"original")
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")

        def interrupted_runner(*_args, **_kwargs):
            raise KeyboardInterrupt()

        with (
            mock.patch("scripts.pgso.corpus._cleanup_tmux") as cleanup,
            self.assertRaises(KeyboardInterrupt),
        ):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "behavior-output",
                command_runner=interrupted_runner,
            )

        cleanup.assert_called_once()
        self.assertEqual(b"original", canonical.read_bytes())

    def test_behavior_corpus_runs_the_exact_binary_without_profile_output(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("second"),
        )
        binary = self.root / "candidate-reirin"
        binary.write_bytes(b"candidate")
        calls: list[tuple[tuple[str, ...], dict[str, str]]] = []

        def command_runner(argv, **kwargs):
            calls.append((tuple(argv), dict(kwargs["env"])))
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        canonical = self.root / "zig-out" / "bin" / "reirin"
        self.assertEqual(2, result.passed)
        self.assertEqual(0, result.failed)
        self.assertEqual(0, result.merged_raw_profiles)
        self.assertEqual(
            [
                (
                    str(canonical),
                    name,
                    "--telemetry-log",
                    str(self.root / "behavior-output" / "telemetry" / f"{name}.telemetry.jsonl"),
                    "--log-level",
                    "debug",
                )
                for name in ("first", "second")
            ],
            [argv for argv, _ in calls],
        )
        self.assertTrue(all("LLVM_PROFILE_FILE" not in env for _, env in calls))
        self.assertTrue(
            all(
                call[1]["HOME"]
                == str(self.root / "behavior-output" / "home" / call[0][1])
                for call in calls
            )
        )
        self.assertEqual(
            "set-option -g history-limit 100000\n",
            (
                self.root
                / "behavior-output"
                / "home"
                / "first"
                / ".tmux.conf"
            ).read_text(),
        )


def dataclasses_replace_env(
    scenario: Scenario,
    item: tuple[str, str],
) -> Scenario:
    import dataclasses

    return dataclasses.replace(scenario, env_set=(*scenario.env_set, item))


def dataclasses_replace_allow_keychain(scenario: Scenario) -> Scenario:
    import dataclasses

    return dataclasses.replace(scenario, allow_keychain=True)


def dataclasses_replace_test_file(
    scenario: Scenario,
    test_file: str,
) -> Scenario:
    import dataclasses

    return dataclasses.replace(
        scenario,
        argv=("bun", "test", "--max-concurrency", "1", f"./{test_file}"),
        test_file=test_file,
    )


if __name__ == "__main__":
    unittest.main()
