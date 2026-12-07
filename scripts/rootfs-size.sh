#!/bin/sh
# Usage: rootfs-size.sh sealed|writable TREE_BYTES TREE_ENTRIES
# The writable rule is the original (truncating) 2x + 64 MiB budget.
# Sealed generic bases are composed from their separate tar, not mutated in
# place. They use a denser ext4 inode table (one inode per 4096 bytes); reserve
# space for its metadata/journal without sizing from the many BusyBox symlinks
# as though each inode needed 32768 bytes of image capacity.
set -eu
test "$#" -eq 3
role=$1 bytes=$2 entries=$3
for count in "$bytes" "$entries"; do
  case "$count" in
    ''|*[!0-9]*|0[0-9]*) echo "invalid tree count: $count" >&2; exit 2 ;;
  esac
done
# Multiplication below must fit signed 64-bit shell arithmetic. These bounds
# are well above any supported guest image and reject overflow before sizing.
if ! [ "$bytes" -le 1000000000000000 ] || ! [ "$entries" -le 1000000000 ]; then
  echo "tree counts exceed supported sizing range" >&2
  exit 2
fi
mb=1048576
case "$role" in
  writable) mib=$((bytes * 2 / mb + 64)) ;;
  sealed)
    data_mib=$(( (bytes * 3 + 2 * mb - 1) / (2 * mb) ))
    inode_mib=$(( (entries * 4096 + mb - 1) / mb ))
    if [ "$inode_mib" -gt "$data_mib" ]; then
      data_mib=$inode_mib
    fi
    mib=$((data_mib + 8))
    if [ "$mib" -lt 4 ]; then mib=4; fi
    ;;
  *) echo "unknown rootfs sizing role: $role" >&2; exit 2 ;;
esac
printf '%s\n' "$((mib * mb))"
