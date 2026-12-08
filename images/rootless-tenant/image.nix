{
  description = "mvm generic rootless tenant image — sealed, NIC-less OCI capability floor";

  # `default`/`prod` emits
  # {vmlinux, rootfs.ext4, rootfs.verity, rootfs.roothash,
  # rootfs-closure-paths, mvm-meta.json} with a valid 64-hex verity roothash and a
  # `sealed:true, accessible:false,
  # overlayAware:true, rootlessEntrypoint:true` sidecar; `dev` emits
  # {vmlinux, rootfs.ext4, mvm-meta.json} with `sealed:false, accessible:true`.
  # Both architectures require Linux build, reproduction and boot validation.
  # Inputs come from this repository's root flake. No guest-runtime source
  # participates in composition; the CLI supplies PID 1 at boot.

  outputs =
    { self, nixpkgs, microvm, ... }:
    let
      systems = [ "aarch64-linux" "x86_64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      baseImageContract = import ../base-image-contract.nix;

      # Rootless is a distinct workload posture. It shares the audited kernel
      # base but keeps its broader namespace/cgroup floor out of the minimal
      # default-tenant kernel.
      kernelBaseFor = pkgs:
        import ../../kernel/base.nix { inherit pkgs; };
      mkRootlessKernel = pkgs:
        import ../../kernel/rootless.nix
          { inherit pkgs; base = kernelBaseFor pkgs; };

      # Linux-layer verity format: fixed block sizes, salt and UUID make the
      # sealed root reproducible and match the verified-boot artifact contract.
      verityDataBlockSize = 1024;
      verityHashBlockSize = 4096;
      veritySalt = "0000000000000000000000000000000000000000000000000000000000000000";
      verityHashAlgorithm = "sha256";
      # Mirrors `mvm_fs::oci_to_rootfs::verity::MVM_VERITY_PINNED_UUID`, so the
      # hash device's superblock carries no random UUID.
      verityUuid = "00000000-0000-0000-0000-000000000003";
      pinnedCryptsetupVersion = "2.8.6";
      pinnedCryptsetupSrcHash = "sha256-gAQmX9mTiF0I97Yz2+BWhR3hohAwdhOk693HQ/zO/lo=";
      pinnedCryptsetupFor = pkgs:
        pkgs.cryptsetup.overrideAttrs (_old: {
          version = pinnedCryptsetupVersion;
          src = pkgs.fetchurl {
            url =
              "mirror://kernel/linux/utils/cryptsetup/v${pkgs.lib.versions.majorMinor pinnedCryptsetupVersion}/"
              + "cryptsetup-${pinnedCryptsetupVersion}.tar.xz";
            hash = pinnedCryptsetupSrcHash;
          };
        });

      # The pinned nixpkgs crun 1.24 recipe unconditionally links CRIU and
      # systemd. This guest has neither checkpoint/restore nor systemd; keep
      # the OCI runtime's cap/seccomp/JSON dependencies without those two
      # unused libraries in the rootless base closure.
      rootlessCrunFor = pkgs:
        pkgs.crun.overrideAttrs (old: {
          buildInputs = [ pkgs.libcap pkgs.libseccomp pkgs.yajl ];
          NIX_LDFLAGS = "";
          configureFlags = (old.configureFlags or [ ]) ++ [
            "--disable-criu"
            "--disable-systemd"
          ];
        });

      # Which published image line these bytes belong to. Supplied by the
      # release build; empty for a local build of a working tree, which
      # genuinely belongs to no published line. Deliberately not a constant in
      # this file: a hardcoded tag would keep reading as truth after the line
      # moved past it.
      bootImageTag = builtins.getEnv "MVM_BOOT_IMAGE_TAG";

      generatorRev = self.rev or self.dirtyRev or "";

      # Serialize the locally composed base's metadata into the cache wire shape
      # (crates/mvm-build/src/builder_vm.rs, #[serde(rename_all="camelCase")]).
      #
      # `source` and `builtAt` describe how the bytes reached a cache, which is
      # a fact about the installing host, not about this build. A Nix build has
      # no clock, so `builtAt` stays empty here and is stamped by whoever puts
      # the image on disk; `source` starts as the truth this build knows and is
      # overwritten by the fetch path, for which it is no longer true.
      sidecarJson = mvm:
        builtins.toJSON {
          # These cache flags agree: no baked agent or fallback exists.
          inherit (mvm)
            name accessible sealed entrypointKind initSystem
            expectedBootMs agentBinary rootlessEntrypoint hypervisor overlayAware
            runtimeLean;
          imageTag = bootImageTag;
          source = "built-local";
          builtAt = "";
          inherit baseImageContract;
          inherit generatorRev;
        };

      # One variant. `sealed = true` → prod (verity-sealed, rootless, no
      # do_exec); `sealed = false` → dev (accessible, exec-able).
      mkVariant = { system, sealed, smoke ? false }:
        let
          pkgs = import nixpkgs { inherit system; };
          kernelPkg = mkRootlessKernel pkgs;
          # What the consumer's loader takes, not what the build happens to
          # leave lying around: arm64 loaders want `Image`, Firecracker's
          # x86_64 loader wants an uncompressed ELF `vmlinux`. base.nix emits
          # the ELF beside the bzImage for exactly this.
          kernelFile = if pkgs.stdenv.hostPlatform.isAarch64 then "Image" else "vmlinux";
          qemuKernelFile = if pkgs.stdenv.hostPlatform.isAarch64 then "Image" else "bzImage";
          imageName =
            if smoke then "mvm-rootless-microvm-smoke"
            else if sealed then "mvm-rootless-microvm"
            else "mvm-rootless-microvm-dev";
          # The smoke variant's own PID 1. A boot witness here exercises what
          # this repository owns — the kernel, the base root, the block, serial
          # and vsock devices — so it boots `init=` this probe directly and
          # never runs a runtime /init or anything from the CLI overlay.
          #
          # As PID 1 it mounts the pseudo filesystems, delegates cgroup v2,
          # then runs the OCI and FUSE probes under the workload identity.
          # `chpst` is busybox's and takes a numeric uid without a passwd row.
          workloadUid = 901;
          rootlessProbe = ''
            #!/bin/sh
            set -eu
            export PATH=/usr/local/bin:/bin:/sbin:/usr/bin:/usr/sbin

            if [ "''${1:-}" = fuse ]; then
              # UID 0 here is mapped to UID 901 outside this user namespace.
              # A private mount namespace lets us mount FUSE without a host
              # setuid fusermount helper or leaving a mount behind in PID 1.
              test "$(id -u)" = 0
              cd /tmp/rootless-fuse
              mkdir lower upper work merged
              printf 'from-lower\n' > lower/input
              fuse-overlayfs -f -o lowerdir=lower,upperdir=upper,workdir=work merged &
              daemon=$!
              cleanup_fuse() {
                if grep -q ' /tmp/rootless-fuse/merged ' /proc/self/mounts; then
                  umount merged || true
                fi
                kill "$daemon" 2>/dev/null || true
                wait "$daemon" 2>/dev/null || true
              }
              trap cleanup_fuse EXIT
              mounted=0
              for attempt in 1 2 3 4 5 6 7 8 9 10; do
                if grep -q ' /tmp/rootless-fuse/merged ' /proc/self/mounts; then
                  mounted=1
                  break
                fi
                kill -0 "$daemon"
                sleep 1
              done
              test "$mounted" = 1
              test "$(cat merged/input)" = from-lower
              printf 'from-upper\n' > merged/output
              test "$(cat merged/output)" = from-upper
              test "$(cat upper/output)" = from-upper
              umount merged
              test -z "$(grep ' /tmp/rootless-fuse/merged ' /proc/self/mounts)"
              exit 0
            fi

            if [ "''${1:-}" = unprivileged ]; then
              test "$(id -u)" = ${toString workloadUid}
              test "$(id -g)" = ${toString workloadUid}
              test -w /sys/fs/cgroup/mvm-workload
              probe=/sys/fs/cgroup/mvm-workload/mvm-rootless-probe-$$
              mkdir "$probe"
              rmdir "$probe"
              test ! -e /dev/net/tun
              for dev in /sys/class/net/*; do
                test "$(basename "$dev")" = lo
              done
              unshare -Urmpf /bin/true
              # The OCI root is a test-only static BusyBox, not an application
              # or guest runtime. A user mapping makes container UID 0 equal
              # host UID 901; the container must enter its own delegated leaf,
              # not merely remain in the launcher's cgroup.
              bundle=/tmp/rootless-oci
              mkdir -p "$bundle/rootfs/bin" "$bundle/rootfs/proc" \
                "$bundle/rootfs/dev" "$bundle/state"
              cp -L /bin/busybox "$bundle/rootfs/bin/busybox"
              cat > "$bundle/config.json" <<'OCI'
            {
              "ociVersion": "1.0.2",
              "process": {
                "terminal": false,
                "user": {"uid": 0, "gid": 0},
                "args": ["/bin/busybox", "sh", "-c", "test \"$(/bin/busybox id -u)\" = 0 && /bin/busybox grep -qx '0::/mvm-workload/mvm-rootless-oci' /proc/self/cgroup"],
                "cwd": "/",
                "env": ["PATH=/bin"],
                "noNewPrivileges": true
              },
              "root": {"path": "rootfs", "readonly": true},
              "mounts": [
                {"destination": "/proc", "type": "proc", "source": "proc"},
                {"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "mode=755"]}
              ],
              "linux": {
                "cgroupsPath": "/mvm-workload/mvm-rootless-oci",
                "namespaces": [
                  {"type": "user"}, {"type": "mount"}, {"type": "pid"},
                  {"type": "uts"}, {"type": "ipc"}
                ],
                "uidMappings": [{"containerID": 0, "hostID": 901, "size": 1}],
                "gidMappings": [{"containerID": 0, "hostID": 901, "size": 1}]
              }
            }
            OCI
              crun --cgroup-manager cgroupfs --root "$bundle/state" run \
                --bundle "$bundle" mvm-rootless-oci
              test -r /dev/fuse
              test -w /dev/fuse
              mkdir /tmp/rootless-fuse
              unshare -Urm /bin/sh "$0" fuse
              exit 0
            fi

            # set -e alone exits silently on early PID 1 setup failures.
            # Keep the success and unprivileged-probe serial bytes unchanged.
            trap 'echo "MVM-ROOTLESS-FAILED: PID 1 setup exited $?"' EXIT
            test "$$" = 1
            mount -t proc proc /proc
            mount -t sysfs sysfs /sys
            # DEVTMPFS_MOUNT has normally mounted /dev already.
            [ -e /dev/null ] || mount -t devtmpfs devtmpfs /dev
            test -c /dev/fuse
            chgrp ${toString workloadUid} /dev/fuse
            chmod 0660 /dev/fuse
            mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /tmp
            mount -t cgroup2 cgroup2 /sys/fs/cgroup
            for ctrl in cpu memory pids cpuset io; do
              echo "+$ctrl" > /sys/fs/cgroup/cgroup.subtree_control
            done
            mkdir /sys/fs/cgroup/mvm-workload
            for ctrl in cpu memory pids cpuset io; do
              echo "+$ctrl" > /sys/fs/cgroup/mvm-workload/cgroup.subtree_control
            done
            mkdir /sys/fs/cgroup/mvm-workload/launcher
            chown ${toString workloadUid}:${toString workloadUid} \
              /sys/fs/cgroup/mvm-workload /sys/fs/cgroup/mvm-workload/launcher
            for file in cgroup.procs cgroup.threads cgroup.subtree_control; do
              chown ${toString workloadUid}:${toString workloadUid} \
                "/sys/fs/cgroup/mvm-workload/$file"
            done
            chown ${toString workloadUid}:${toString workloadUid} \
              /sys/fs/cgroup/mvm-workload/launcher/cgroup.procs

            # The shell child enters the delegated launcher leaf before
            # dropping privilege. PID 1 stays in the root cgroup.
            if /bin/sh -c 'echo "$$" > /sys/fs/cgroup/mvm-workload/launcher/cgroup.procs; exec chpst -u ${toString workloadUid}:${toString workloadUid} "$1" unprivileged' sh "$0"; then
              echo MVM-ROOTLESS-READY
            else
              echo "MVM-ROOTLESS-FAILED: unprivileged probe exited $?"
            fi
            exec sleep infinity
          '';
          rootfsPkg = (import ../mk-rootfs.nix { inherit pkgs; }) {
            name = imageName;
            inherit sealed;
            compositionTar = sealed;
            sizingRole = if sealed then "sealed" else "writable";
            # Generic OCI tooling; the CLI supplies the guest runtime.
            packages = [
              (rootlessCrunFor pkgs)
              pkgs.fuse-overlayfs
            ];
            # The smoke variant adds only its probe, booted as PID 1 by the
            # direct-VMM witness (scripts/e2e_boot.py --init).
            extraFiles = nixpkgs.lib.optionalAttrs smoke {
              "/usr/local/bin/mvm-rootless-probe" = {
                content = rootlessProbe;
                mode = "0555";
              };
            };
          };
          meta = rootfsPkg.passthru.mvm;
        in
        pkgs.runCommand imageName
          {
            nativeBuildInputs = [ pkgs.e2fsprogs (pinnedCryptsetupFor pkgs) pkgs.coreutils ];
            # Expose the inner base rootfs as `passthru.rootfs` (the
            # convention builder-vm uses): the builder VM's nix-build cmd.sh
            # emits mvm-meta.json by eval'ing `<attr>.passthru.rootfs.passthru.mvm`
            # for runCommand-wrapped images (builder_vm_runtime.rs). Without
            # this the dev-build path would produce an image admission refuses.
            passthru = { rootfs = rootfsPkg; kernel = kernelPkg; };
          }
          (''
            set -euo pipefail
            mkdir -p $out

            # Kernel → vmlinux.
            #
            # The asset is named `vmlinux`, but that name has never carried a
            # format. On aarch64 it is an arm64 `Image`, and that is correct:
            # arm64 loaders take `Image`. On x86_64 Firecracker loads an
            # uncompressed ELF and nothing else, so a bzImage published under
            # this name dies in the loader — before init, before userspace —
            # with "Kernel Loader: Invalid Elf magic number". v0.17.0 shipped
            # exactly that, and the only lane that would have caught it boots
            # the same asset and had never produced a result.
            #
            # So pick by what the consumer's loader needs, and then assert the
            # bytes. A probe chain that accepts whichever file happens to exist
            # is how the format stopped being checked at all.
            if [ -f ${kernelPkg}/${kernelFile} ]; then
              cp ${kernelPkg}/${kernelFile} $out/vmlinux
            else
              echo "kernel ${kernelPkg} produced no ${kernelFile}" >&2
              ls -la ${kernelPkg} >&2
              exit 1
            fi

            # Direct-QEMU test artifact. On x86 QEMU's Linux loader consumes
            # a bzImage while Firecracker consumes the ELF above; both are
            # built from the exact same resolved kernel configuration.
            if [ -f ${kernelPkg}/${qemuKernelFile} ]; then
              cp ${kernelPkg}/${qemuKernelFile} $out/kernel.img
            else
              echo "kernel ${kernelPkg} produced no ${qemuKernelFile}" >&2
              exit 1
            fi

            # Assert the emitted format. Reading the first bytes is the whole
            # check: ELF is "\x7fELF" at 0, an arm64 Image carries "ARMd" at
            # offset 56 (Documentation/arm64/booting.rst).
            magic0=$(${pkgs.coreutils}/bin/od -An -tx1 -N4 "$out/vmlinux" | tr -d ' \n')
            magic56=$(${pkgs.coreutils}/bin/od -An -c -j56 -N4 "$out/vmlinux" | tr -d ' \n')
            ${
              if pkgs.stdenv.hostPlatform.isAarch64 then ''
              if [ "$magic56" != "ARMd" ]; then
                echo "ERROR: $out/vmlinux is not an arm64 Image (magic@56='$magic56', want 'ARMd')." >&2
                exit 1
              fi
              '' else ''
              if [ "$magic0" != "7f454c46" ]; then
                echo "ERROR: $out/vmlinux is not an ELF kernel (magic@0=0x$magic0, want 0x7f454c46)." >&2
                echo "Firecracker's x86_64 loader takes an uncompressed ELF vmlinux only. A" >&2
                echo "bzImage here boots nothing: it fails in the loader with 'Invalid Elf" >&2
                echo "magic number', before init runs, so the guest console says nothing." >&2
                echo "Emit the ELF the kernel build produces alongside its bzImage, or" >&2
                echo "decompress the bzImage with the kernel tree's scripts/extract-vmlinux." >&2
                exit 1
              fi
              ''
            }

            cp ${rootfsPkg} $out/rootfs.ext4
            ${nixpkgs.lib.optionalString sealed ''
              cp ${rootfsPkg.composition}/rootfs.tar.gz $out/rootfs.tar.gz
            ''}

            # Preserve the exact registered runtime closure as a release
            # provenance artifact. The footprint ledger validates every line
            # as a complete hash-anchored store path before counting it.
            cp ${rootfsPkg.passthru.rootfsClosureInfo}/store-paths \
              $out/rootfs-closure-paths

            # Overlay-aware sidecar so `admit_overlay_aware` passes.
            cat > $out/mvm-meta.json <<'META'
            ${sidecarJson meta}
            META

            chmod 0644 \
              $out/vmlinux \
              $out/kernel.img \
              $out/rootfs.ext4 \
              $out/rootfs-closure-paths \
              $out/mvm-meta.json
          ''
          + nixpkgs.lib.optionalString sealed ''

            # dm-verity seal (prod only) in the Linux-layer artifact format.
            touch $out/rootfs.verity
            veritysetup_out=$(
              veritysetup format \
                --data-block-size=${toString verityDataBlockSize} \
                --hash-block-size=${toString verityHashBlockSize} \
                --salt=${veritySalt} \
                --hash=${verityHashAlgorithm} \
                --uuid=${verityUuid} \
                $out/rootfs.ext4 \
                $out/rootfs.verity
            )
            echo "$veritysetup_out" \
              | grep -i '^Root hash:' \
              | sed 's/^[Rr]oot [Hh]ash:[[:space:]]*//' \
              | tr 'A-F' 'a-f' \
              > $out/rootfs.roothash
            chmod 0644 $out/rootfs.verity $out/rootfs.roothash
          '');

    in
    {
      packages = forAllSystems (system: {
        # `default` = prod (the variant the release job ships).
        default = mkVariant { inherit system; sealed = true; };
        prod = mkVariant { inherit system; sealed = true; };
        dev = mkVariant { inherit system; sealed = false; };
        smoke = mkVariant { inherit system; sealed = true; smoke = true; };
      });
    };
}
