#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Pack a Linux Image into an Android boot.img and sign it with the AOSP
# testkey that this device's AVB chain actually trusts.
#
# Verified against the stock TB322FC build (ZUXOS 2.5.02.086, Android 17):
#   stock boot_a  -> Public key (sha1) 2597c218aae470a130f61162feaae70afd97f011
#                    Algorithm SHA256_RSA4096, rollback index 1738713600 @ loc 3
#   vbmeta_a      -> Chain Partition descriptor "boot" -> same sha1, loc 3
# so a testkey-signed boot image is accepted with the bootloader still locked.
#
# Usage: scripts/pack-boot.sh <Image> [output.img]
set -euo pipefail
PROJECT=$(cd -- "$(dirname -- "$0")/.." && pwd)
IMAGE=${1:?usage: pack-boot.sh <Image> [output.img]}
OUT=${2:-$PROJECT/artifacts/boot.img}

# Values read from the stock boot_a AVB footer. Do not change unless a newer
# stock build raises them: rollback index must be >= the value fused for
# rollback index location 3, or ABL refuses the image.
PARTITION_SIZE=100663296
PARTITION_NAME=boot
AVB_ALGORITHM=SHA256_RSA4096
ROLLBACK_INDEX=1738713600
ROLLBACK_INDEX_LOCATION=3
SALT=d1fdadaf8a270a6a64585f2d8ba50a5b8c2f67a5962dbc6d51417bf969435e2b
BOOT_FINGERPRINT='Lenovo/TB322FC_PRC/TB322FC:17/CQ2A.260712.001/ZUXOS_2.5.02.086_261010_PRC:user/release-keys'
OS_VERSION=15
SECURITY_PATCH=2025-02-05

TOOLS=${TOOLS:-$PROJECT/build/tools}
mkdir -p "$TOOLS" "$(dirname "$OUT")"

fetch() {
    local url=$1 dest=$2
    [ -d "$dest" ] && return 0
    git clone --depth 1 "$url" "$dest"
}

fetch https://android.googlesource.com/platform/system/tools/mkbootimg "$TOOLS/mkbootimg"
fetch https://android.googlesource.com/platform/external/avb "$TOOLS/avb"
KEY=$TOOLS/avb/test/data/testkey_rsa4096.pem
MKBOOTIMG=$TOOLS/mkbootimg/mkbootimg.py
AVBTOOL=$TOOLS/avb/avbtool.py

[ -f "$KEY" ] || { echo "missing $KEY" >&2; exit 1; }

: > "$TOOLS/empty-ramdisk"
python3 "$MKBOOTIMG" --header_version 4 \
    --kernel "$IMAGE" --ramdisk "$TOOLS/empty-ramdisk" \
    --os_version "$OS_VERSION.0.0" --os_patch_level "$(echo "$SECURITY_PATCH" | cut -c1-7)" \
    --cmdline "$(cat "$PROJECT/configs/cmdline.txt")" \
    --output "$OUT"

python3 "$AVBTOOL" add_hash_footer --image "$OUT" \
    --partition_size "$PARTITION_SIZE" --partition_name "$PARTITION_NAME" \
    --key "$KEY" --algorithm "$AVB_ALGORITHM" --hash_algorithm sha256 \
    --salt "$SALT" --rollback_index "$ROLLBACK_INDEX" \
    --rollback_index_location "$ROLLBACK_INDEX_LOCATION" \
    --prop "com.android.build.boot.os_version:$OS_VERSION" \
    --prop "com.android.build.boot.fingerprint:$BOOT_FINGERPRINT" \
    --prop "com.android.build.boot.security_patch:$SECURITY_PATCH"

echo
python3 "$AVBTOOL" info_image --image "$OUT" | grep -E \
    'Image size|Original image size|Public key|Algorithm|Rollback Index|Prop:'
echo
echo "signed: $OUT ($(stat -c %s "$OUT" 2>/dev/null || wc -c <"$OUT") bytes)"
