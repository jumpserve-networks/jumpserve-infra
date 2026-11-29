import hashlib
import io
import json
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


BIN = Path(__file__).resolve().parents[1] / "bin"
OPS = runpy.run_path(str(BIN / "training-operations.py"))
TEMPLATE = runpy.run_path(str(BIN / "render-training-operations.py"))["template"]


class TrainingOperationsTests(unittest.TestCase):
    def test_roles_use_only_their_fixed_operations(self):
        resources = TEMPLATE()["Resources"]
        role = resources["GithubReleaseRole"]["Properties"]
        trust, = role["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(trust["Condition"]["StringEquals"]["token.actions.githubusercontent.com:sub"],
                         "repo:jumpserve-networks/jumpserve-front-end:ref:refs/heads/main")
        release_policy = role["Policies"][0]["PolicyDocument"]["Statement"]
        local_policy = resources["LocalDiagnosticsAccess"]["Properties"]["PolicyDocument"]["Statement"]
        self.assertIn("${ReleaseDocument}", json.dumps(release_policy[0]))
        self.assertNotIn("DiagnosticsDocument", json.dumps(release_policy))
        self.assertIn("${DiagnosticsDocument}", json.dumps(local_policy[0]))
        self.assertNotIn("ReleaseDocument", json.dumps(local_policy))
        self.assertEqual(release_policy[2]["Condition"], {"Null": {"s3:if-none-match": "false"}})
        coordinator_policy = resources["CoordinatorArtifactAccess"]["Properties"]["PolicyDocument"]["Statement"]
        self.assertEqual(coordinator_policy[0]["Action"], "s3:GetObject")
        self.assertEqual(coordinator_policy[0]["Resource"], [
            {"Fn::Sub": "arn:${AWS::Partition}:s3:::${TrainingBatchBucketName}/runtime/archives/*"},
            {"Fn::Sub": "arn:${AWS::Partition}:s3:::${TrainingBatchBucketName}/requests/*.json"},
        ])
        for name in ("ReleaseDocument", "DiagnosticsDocument"):
            document = resources[name]["Properties"]["Content"]
            self.assertTrue(all(p["interpolationType"] == "ENV_VAR" and p["allowedPattern"]
                                for p in document["parameters"].values()))

    def test_archive_rejects_escape_links_and_corpus_replacements(self):
        for name, kind in (("../outside", tarfile.REGTYPE), ("lib/link", tarfile.SYMTYPE),
                           ("answer-keys/benchmark.json", tarfile.REGTYPE)):
            with self.subTest(name=name), TemporaryDirectory() as directory:
                root = Path(directory)
                archive = root / "archive.tar.gz"
                member = tarfile.TarInfo(name)
                member.type = kind
                member.linkname = "/etc/passwd"
                with tarfile.open(archive, "w:gz") as target:
                    target.addfile(member, io.BytesIO())
                with self.assertRaisesRegex(OPS["OperationError"], "invalid_archive_member"):
                    OPS["unpack_runtime"](archive, root / "out")

    def test_diagnostics_redact_error_details_and_confirm_exact_lease(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            lease = root / "Example" / "ec2-generator" / "aws-lease"
            lease.mkdir(parents=True)
            case = {"paper_id": "Example", "database": {"assessment_id": "fixture-lease"}}
            state = {"profile": "jumpserve-experiment", "assessment_id": "fixture-lease",
                     "stacks": [{"region": "us-east-1", "create_attempted": True}]}
            (lease / "state.json").write_text(json.dumps(state))
            journal = {"status": "stopped", "cases": [case],
                       "stop": {"phase": "generating", "reason": "ThrottlingException at /private/path"}}
            self.assertEqual(OPS["inspect_batch"](root, journal), {
                "batchStatus": "stopped", "stopPhase": "generating", "awsError": "ThrottlingException",
                "leases": [{"paper": "Example", "stage": "generator", "cleaned": False, "creationUnconfirmed": True}],
                "paperErrors": [],
            })
            case["database"]["assessment_id"] = "other-lease"
            with self.assertRaisesRegex(OPS["OperationError"], "lease_identity_mismatch"):
                OPS["inspect_batch"](root, journal)

    def test_paper_diagnostics_reveal_only_failure_codes(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            result = OPS["inspect_batch"](root, {"status": "running", "cases": [
                {"paper_id": "Unavailable", "status": "generation_error",
                 "generation_error": "The worker did not become ready over Session Manager. /private/worker.log"},
                {"paper_id": "Invalid", "status": "verification_error",
                 "verification_error": "Malformed scorecard at /private/scorecard.json"},
                {"paper_id": "Unknown", "status": "generation_error",
                 "generation_error": "Private error contents"},
                {"paper_id": "Passed", "status": "passed"},
            ]})
            self.assertEqual(result["paperErrors"], [
                {"paper": "Unavailable", "stage": "generator", "code": "worker_not_ready"},
                {"paper": "Invalid", "stage": "verifier", "code": "invalid_scorecard"},
                {"paper": "Unknown", "stage": "generator", "code": "unclassified"},
            ])
            self.assertNotIn("private", json.dumps(result).lower())

    def test_recovery_requires_a_terminal_batch(self):
        with self.assertRaisesRegex(OPS["OperationError"], "batch_active"):
            OPS["recover_stage"](Path("/unavailable"), {"status": "running"}, "Example", "generator")

    def release_fixture(self, root):
        runtime, runs = root / "runtime", root / "runs"
        old = runtime / "releases" / "baseline"
        for name in OPS["RETAINED_DIRECTORIES"]:
            (old / name).mkdir(parents=True)
        runs.mkdir()
        (runtime / "current").symlink_to(old)
        archive = root / "source.tar.gz"
        with tarfile.open(archive, "w:gz") as output:
            for name in OPS["SOURCE_DIRECTORIES"]:
                entry = tarfile.TarInfo(name)
                entry.type = tarfile.DIRTYPE
                output.addfile(entry)
            for name in (*OPS["MANIFESTS"], "scripts/run-jumpserve-synthetic-batch.mjs",
                         "scripts/lib/jumpserve-synthetic-ec2.mjs", "scripts/run-jumpserve-training-batch.py"):
                value = b"{}" if name in OPS["MANIFESTS"] else b""
                entry = tarfile.TarInfo(name)
                entry.size = len(value)
                output.addfile(entry, io.BytesIO(value))
                if name in OPS["MANIFESTS"]:
                    (old / name).write_bytes(value)
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        return runtime, runs, old, archive, digest

    def test_release_reuses_approved_inputs_and_leaves_previous_release_available(self):
        with TemporaryDirectory() as directory:
            runtime, runs, old, archive, digest = self.release_fixture(Path(directory).resolve())
            with patch.dict(OPS["install_runtime"].__globals__, {
                "RUNTIME": runtime, "RUNS": runs, "aws": lambda *args: shutil.copyfile(archive, args[-1]),
            }):
                OPS["install_runtime"]("fixture-bucket", digest)
                OPS["install_runtime"]("fixture-bucket", digest)
            active = (runtime / "current").resolve()
            self.assertEqual(active.name, digest)
            for name in OPS["RETAINED_DIRECTORIES"]:
                self.assertEqual((active / name).resolve(), old / name)
            self.assertTrue(old.is_dir())

    def test_manifest_change_stages_dependencies_and_checks_imports_before_switching(self):
        with TemporaryDirectory() as directory:
            runtime, runs, old, archive, digest = self.release_fixture(Path(directory).resolve())
            (old / "package-lock.json").write_bytes(b'{"name":"previous"}')
            previous_modules = old / "node_modules"
            (previous_modules / "retained").touch()
            current = runtime / "current"
            release = runtime / "releases" / digest
            npm_args = ["npm", "ci", "--omit=dev", "--ignore-scripts", "--no-audit", "--no-fund"]

            def run(args, *, cwd=None, **_):
                self.assertEqual(current.resolve(), old)
                if args[0] == "npm":
                    self.assertEqual(args, npm_args)
                    self.assertEqual((cwd / "package-lock.json").read_bytes(), b"{}")
                    self.assertFalse((cwd / "node_modules").exists())
                    (cwd / "node_modules").mkdir()
                elif "--import" in args:
                    self.assertTrue((cwd / "node_modules").is_dir())
                    if reject_import:
                        raise subprocess.CalledProcessError(1, args)

            reject_import = True
            with patch.dict(OPS["install_runtime"].__globals__, {
                "RUNTIME": runtime, "RUNS": runs, "aws": lambda *args: shutil.copyfile(archive, args[-1]),
            }), patch("subprocess.run", side_effect=run) as commands:
                with self.assertRaisesRegex(OPS["OperationError"], "runtime_dependencies_install_failed"):
                    OPS["install_runtime"]("fixture-bucket", digest)
                self.assertEqual(current.resolve(), old)
                self.assertFalse(release.exists())
                reject_import = False
                commands.reset_mock()
                OPS["install_runtime"]("fixture-bucket", digest)
                self.assertEqual(commands.call_args_list[0].args[0], npm_args)
                self.assertIn("--import", commands.call_args_list[1].args[0])
            self.assertEqual(current.resolve(), release)
            self.assertEqual((release / "node_modules").resolve(), release / "node_modules")
            self.assertEqual((release / "pdfs").resolve(), old / "pdfs")
            self.assertTrue((previous_modules / "retained").is_file())
