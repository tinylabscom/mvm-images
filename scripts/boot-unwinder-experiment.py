#!/usr/bin/env python3
"""Diagnostic direct QEMU boot of the x86 frame-pointer ELF and sealed default root.

This is not image-set admission or release evidence. The probe is PID 1 in a
test-only initramfs and opens the sealed ext4 via dm-verity before reading the
base contract. No runtime overlay or mvm guest binaries participate.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
from pathlib import Path
import re
import sys

import e2e_boot as boot

SPEC = importlib.util.spec_from_file_location(
    "base_contract_boot", Path(__file__).with_name("boot-base-contract.py")
)
assert SPEC and SPEC.loader
contract = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(contract)


def execute(args: argparse.Namespace) -> dict:
    root = args.root
    kernel = args.kernel
    probe = args.probe
    inputs = [kernel, probe] + [root / name for name in
                                ("rootfs.ext4", "rootfs.verity", "rootfs.roothash")]
    if args.witness is not None and not args.plan:
        if args.witness.resolve() in (p.resolve() for p in inputs):
            raise boot.E2EError("witness must not overwrite an input")
        # Even a failed preflight must not leave success from a previous run.
        args.witness.unlink(missing_ok=True)
    if probe.name != "verity-contract-probe-x86_64.cpio.gz":
        raise boot.E2EError("expected the x86 probe-owned verity initramfs")
    records = {
        "kernel": contract.describe(kernel),
        "rootfs": contract.describe(root / "rootfs.ext4"),
        "verity": contract.describe(root / "rootfs.verity"),
        "roothash": contract.describe(root / "rootfs.roothash"),
        "probe": contract.probe_description(probe, "x86_64"),
    }
    hash_text = (root / "rootfs.roothash").read_text(encoding="ascii")
    if not re.fullmatch(r"[0-9a-f]{64}\n", hash_text):
        raise boot.E2EError("expected one lowercase sha256 root hash line")
    ready = "MVM-IMAGES-VERITY-CONTRACT-READY:" + hash_text.strip()
    command = boot.qemu_command(
        binary="qemu-system-x86_64", arch="x86_64",
        kernel=kernel.resolve(), rootfs=(root / "rootfs.ext4").resolve(),
        guest_cid=7, accel=args.accel, rootfs_type="ext4",
        init="/mvm-images-contract-probe", initrd=probe.resolve(),
        read_only=True, require_vsock=True,
    )
    command[command.index("-append") + 1] += " mvm_probe_roothash=" + hash_text.strip()
    command.extend([
        "-drive",
        f"id=verity,file={(root / 'rootfs.verity').resolve()},format=raw,if=none,readonly=on",
        "-device", "virtio-blk-pci,drive=verity",
    ])
    boot.assert_no_network_devices(command)
    evidence = {
        "scope": "pr-only-x86-unwinder-diagnostic",
        "evidence": False,
        "inputs": records,
        "ready_marker": ready,
        "vmm_plan": command,
    }
    if args.plan:
        return evidence
    if args.witness is None:
        raise boot.E2EError("boot requires --witness")
    boot._require_binary(command[0])
    boot.run_until_ready(command, args.timeout, ready,
                         exact_marker=True, refusal_marker=contract.REFUSED)
    for label, path in zip(("kernel", "probe", "rootfs", "verity", "roothash"),
                           (kernel, probe, root / "rootfs.ext4",
                            root / "rootfs.verity", root / "rootfs.roothash")):
        current = (contract.probe_description(path, "x86_64") if label == "probe"
                   else contract.describe(path))
        if current != records[label]:
            raise boot.E2EError(f"{label} changed during boot")
    evidence["evidence"] = True
    args.witness.parent.mkdir(parents=True, exist_ok=True)
    args.witness.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    return evidence


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kernel", type=Path, required=True, help="candidate vmlinux ELF")
    parser.add_argument("--root", type=Path, required=True, help="sealed default rootfs output")
    parser.add_argument("--probe", type=Path, required=True)
    parser.add_argument("--accel", choices=("tcg", "kvm"), default="tcg")
    parser.add_argument("--timeout", type=float, default=180)
    parser.add_argument("--witness", type=Path)
    parser.add_argument("--plan", action="store_true")
    try:
        print(json.dumps(execute(parser.parse_args()), indent=2, sort_keys=True))
    except (boot.E2EError, OSError, UnicodeError, ValueError) as exc:
        print(f"unwinder boot refused: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
