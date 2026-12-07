import argparse
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
SPEC = importlib.util.spec_from_file_location(
    "boot_unwinder_experiment", ROOT / "scripts/boot-unwinder-experiment.py"
)
experiment = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(experiment)
from test_boot_base_contract import probe_bytes


class UnwinderBootTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        directory = Path(self.temp.name)
        root = directory / "sealed"
        root.mkdir()
        (root / "rootfs.ext4").write_bytes(b"ext4 fixture")
        (root / "rootfs.verity").write_bytes(b"verity fixture")
        (root / "rootfs.roothash").write_text("a" * 64 + "\n")
        kernel = directory / "vmlinux"
        kernel.write_bytes(b"candidate fixture")
        probe = directory / "verity-contract-probe-x86_64.cpio.gz"
        probe.write_bytes(probe_bytes("x86_64"))
        self.args = argparse.Namespace(kernel=kernel, root=root, probe=probe,
                                       accel="tcg", timeout=1, plan=False,
                                       witness=directory / "boot.json")
        vsock = patch.object(experiment.boot, "host_supports_vhost_vsock", return_value=True)
        vsock.start()
        self.addCleanup(vsock.stop)

    def test_plan_is_not_boot_evidence(self):
        self.args.plan = True
        with patch.object(experiment.boot, "run_until_ready") as run:
            result = experiment.execute(self.args)
        run.assert_not_called()
        self.assertFalse(result["evidence"])
        self.assertFalse(self.args.witness.exists())
        command = result["vmm_plan"]
        self.assertIn("rdinit=/mvm-images-contract-probe", command[command.index("-append") + 1])
        self.assertIn("mvm_probe_roothash=" + "a" * 64, command[command.index("-append") + 1])
        self.assertIn("readonly=on", command[command.index("-drive") + 1])
        self.assertIn("id=verity", command[command.index("-drive", command.index("-drive") + 1) + 1])
        self.assertIn("vhost-vsock-pci,guest-cid=7", command)
        self.assertNotIn("-netdev", command)

    def test_success_binds_exact_inputs(self):
        with patch.object(experiment.boot, "_require_binary"), \
             patch.object(experiment.boot, "run_until_ready") as run:
            result = experiment.execute(self.args)
        self.assertTrue(result["evidence"])
        self.assertEqual(json.loads(self.args.witness.read_text()), result)
        run.assert_called_once_with(result["vmm_plan"], 1, result["ready_marker"],
                                    exact_marker=True, refusal_marker=experiment.contract.REFUSED)
        self.assertEqual(result["ready_marker"], "MVM-IMAGES-VERITY-CONTRACT-READY:" + "a" * 64)

    def test_missing_vsock_and_invalid_hash_refuse(self):
        with patch.object(experiment.boot, "host_supports_vhost_vsock", return_value=False), \
             patch.object(experiment.boot, "run_until_ready") as run:
            with self.assertRaisesRegex(experiment.boot.E2EError, "vhost-vsock"):
                experiment.execute(self.args)
            run.assert_not_called()
        (self.args.root / "rootfs.roothash").write_text("0" * 63 + "\n")
        self.args.witness.write_text("stale")
        with self.assertRaisesRegex(experiment.boot.E2EError, "root hash"):
            experiment.execute(self.args)
        self.assertFalse(self.args.witness.exists())

    def test_failure_and_mutation_never_leave_witness(self):
        self.args.witness.write_text("old evidence")
        with patch.object(experiment.boot, "_require_binary"), \
             patch.object(experiment.boot, "run_until_ready",
                          side_effect=experiment.boot.E2EError("guest refused")):
            with self.assertRaises(experiment.boot.E2EError):
                experiment.execute(self.args)
        self.assertFalse(self.args.witness.exists())
        for name in ("rootfs.ext4", "rootfs.verity", "rootfs.roothash"):
            path = self.args.root / name
            before = path.read_bytes()
            def mutate(*_args, **_kwargs):
                path.write_bytes(before + b"changed")
            with self.subTest(name=name), patch.object(experiment.boot, "_require_binary"), \
                 patch.object(experiment.boot, "run_until_ready", side_effect=mutate):
                with self.assertRaisesRegex(experiment.boot.E2EError, "changed during boot"):
                    experiment.execute(self.args)
                self.assertFalse(self.args.witness.exists())
            path.write_bytes(before)


if __name__ == "__main__":
    unittest.main()
