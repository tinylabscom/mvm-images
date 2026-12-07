"""Host checks for Linux base ext4 sizing (not boot evidence)."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SIZE = ROOT / "scripts/rootfs-size.sh"
MIB = 1048576


def image_size(role, byte_count, entry_count):
    return int(subprocess.check_output(
        ["sh", str(SIZE), role, str(byte_count), str(entry_count)], text=True
    ))


class RootfsSizingTests(unittest.TestCase):
    def test_explicit_roles_and_writable_legacy_budget(self):
        for path, role in (
            ("images/default-tenant/image.nix", 'if sealed then "sealed" else "writable"'),
            ("images/rootless-tenant/image.nix", 'if sealed then "sealed" else "writable"'),
            ("images/builder-vm/image.nix", '"writable"'),
        ):
            self.assertIn("sizingRole = " + role, (ROOT / path).read_text())
        composer = (ROOT / "images/mk-rootfs.nix").read_text()
        self.assertIn("size=$(sh ${../scripts/rootfs-size.sh}", composer)
        self.assertIn('compositionTar && builderUid == null', composer)
        for invariant in ("faketime -f", "fakeroot -- bash", "mkfs.ext4 -q -F -d root",
                          "lazy_journal_init=0,hash_seed=", "-U 00000000-",
                          'tar --sort=name', 'gzip -n -9', 'fsck.ext4 -n -f',
                          'test -n "$free_blocks"', 'test "$free_blocks" -gt 0',
                          'sizingRole == "sealed"', '-i 4096',
                          'test -n "$free_inodes"', 'test "$free_inodes" -gt 0'):
            self.assertIn(invariant, composer)
        for count in (0, 1, MIB - 1, MIB, MIB + 1, 200 * MIB):
            self.assertEqual(image_size("writable", count, 1),
                             (count * 2 // MIB + 64) * MIB)
        for role, byte_count, entry_count in (
            ("other", "0", "0"),
            ("sealed", "01000000", "0"),
            ("sealed", "0", "2:3"),
            ("writable", "1", "2:3"),
            ("writable", "4611686018427387904", "0"),
            ("sealed", "0", "1000000001"),
        ):
            with self.subTest(role=role, bytes=byte_count, entries=entry_count):
                self.assertNotEqual(subprocess.run(
                    ["sh", str(SIZE), role, byte_count, entry_count], capture_output=True
                ).returncode, 0)

    def test_sealed_integer_rounding_and_inode_budget(self):
        self.assertEqual(image_size("sealed", 0, 0), 8 * MIB)
        self.assertEqual(image_size("sealed", 1, 1), 8 * MIB)
        self.assertEqual(image_size("sealed", 2 * MIB, 1), 8 * MIB)
        self.assertEqual(image_size("sealed", 1, 1000), 8 * MIB)
        self.assertEqual(image_size("sealed", 2 * MIB, 2419), 10 * MIB)
        self.assertLess(image_size("sealed", 200 * MIB, 100), image_size("writable", 200 * MIB, 100))

    @unittest.skipUnless(shutil.which("mkfs.ext4") and shutil.which("dumpe2fs")
                         and shutil.which("fsck.ext4"), "e2fsprogs required")
    def test_real_ext4_has_free_blocks_and_inodes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "root"
            root.mkdir()
            for i in range(80):
                (root / f"file-{i}").write_bytes(b"x" * 4096)
            byte_count = root.stat().st_size + sum(
                path.stat().st_size for path in root.iterdir()
            )
            entries = sum(1 for _ in root.rglob("*")) + 1
            image = Path(directory) / "rootfs.ext4"
            with image.open("wb") as output:
                output.truncate(image_size("sealed", byte_count, entries))
            subprocess.run(["mkfs.ext4", "-q", "-F", "-i", "4096", "-d", str(root), str(image)],
                           check=True, capture_output=True)
            subprocess.run(["fsck.ext4", "-n", "-f", str(image)],
                           check=True, capture_output=True)
            header = subprocess.check_output(["dumpe2fs", "-h", str(image)],
                                             text=True, stderr=subprocess.DEVNULL)
            fields = dict(line.split(":", 1) for line in header.splitlines() if ":" in line)
            self.assertGreater(int(fields["Free blocks"].strip()), 0)
            self.assertGreater(int(fields["Free inodes"].strip()), 0)
            self.assertIn("has_journal", fields["Filesystem features"])

    @unittest.skipUnless(shutil.which("mkfs.ext4") and shutil.which("dumpe2fs")
                         and shutil.which("fsck.ext4"), "e2fsprogs required")
    def test_busybox_style_symlink_tree_fits_the_dense_inode_budget(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "root"
            bin_dir = root / "bin"
            bin_dir.mkdir(parents=True)
            (bin_dir / "busybox").write_bytes(b"x" * (2 * MIB))
            for i in range(2416):
                (bin_dir / f"applet-{i}").symlink_to("busybox")
            entries = list(root.rglob("*"))
            byte_count = root.lstat().st_size + sum(path.lstat().st_size for path in entries)
            size = image_size("sealed", byte_count, len(entries) + 1)
            self.assertEqual(size, 10 * MIB)
            image = Path(directory) / "rootfs.ext4"
            with image.open("wb") as output:
                output.truncate(size)
            subprocess.run(["mkfs.ext4", "-q", "-F", "-i", "4096", "-d", str(root), str(image)],
                           check=True, capture_output=True)
            subprocess.run(["fsck.ext4", "-n", "-f", str(image)],
                           check=True, capture_output=True)
            header = subprocess.check_output(["dumpe2fs", "-h", str(image)],
                                             text=True, stderr=subprocess.DEVNULL)
            fields = dict(line.split(":", 1) for line in header.splitlines() if ":" in line)
            self.assertGreater(int(fields["Free blocks"].strip()), 0)
            self.assertGreater(int(fields["Free inodes"].strip()), 0)


if __name__ == "__main__":
    unittest.main()
