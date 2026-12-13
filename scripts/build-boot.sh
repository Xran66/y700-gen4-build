#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Local change vs upstream tb322fc-linux:
#   ALLOW_MISSING_FIRMWARE=1 makes the build tolerable of an incomplete
#   inputs/firmware tree. Firmware entries that are absent are dropped from
#   the initramfs list and CONFIG_EXTRA_FIRMWARE is cleared, so a kernel that
#   boots to a working display can be produced before the stock blobs have
#   been extracted from the tablet. DSP / GPU / WiFi / BT / touch firmware are
#   NOT present in such an image; it is a bring-up artifact only.
set -euo pipefail
PROJECT=$(cd -- "$(dirname -- "$0")/.." && pwd)
export PROJECT
cd "$PROJECT"
mode=${1:-all}
[[ "$mode" == all || "$mode" == initramfs ]] || { echo "Usage: $0 [all|initramfs]" >&2; exit 2; }
export TMPDIR="$PROJECT/build/tmp"
mkdir -p "$TMPDIR" build
ALLOW_MISSING_FIRMWARE=${ALLOW_MISSING_FIRMWARE:-0}
export ALLOW_MISSING_FIRMWARE
for program in python3 make cc curl tar aarch64-linux-gnu-gcc; do
    command -v "$program" >/dev/null || { echo "Missing host tool: $program" >&2; exit 1; }
done
python3 - <<'PY'
import hashlib, json, os, subprocess, sys
from pathlib import Path
r = Path.cwd()
allow = os.environ.get('ALLOW_MISSING_FIRMWARE', '0') == '1'
source = json.loads((r / 'sources.json').read_text())['kernel']
actual = subprocess.check_output(['git', '-C', 'sources/kernel', 'write-tree'], text=True).strip()
assert actual == source['tree'], 'kernel index differs from sources.json'
subprocess.run(['git', '-C', 'sources/kernel', 'diff', '--exit-code'], check=True)
missing = []
for item in json.loads((r / 'firmware.json').read_text())['files']:
    path = r / 'inputs/firmware' / item['path']
    if not path.is_file():
        missing.append(item['path'])
        continue
    assert hashlib.sha256(path.read_bytes()).hexdigest() == item['sha256'], f'Firmware mismatch: {path}'
(r / 'build').mkdir(exist_ok=True)
(r / 'build/missing-firmware.txt').write_text('\n'.join(missing) + ('\n' if missing else ''))
if missing:
    if not allow:
        raise SystemExit(f'Missing {len(missing)} firmware file(s), e.g. {missing[0]}; '
                         'run scripts/import-firmware.py (or set ALLOW_MISSING_FIRMWARE=1 '
                         'for a bring-up-only image)')
    print(f'WARNING: ALLOW_MISSING_FIRMWARE=1 -> {len(missing)} firmware file(s) absent; '
          'image will have no DSP/GPU/WiFi/BT/touch firmware payload', file=sys.stderr)
PY

# Board fix applied after the pinned-tree verification: the upstream DTS
# hardcodes a RAM map captured on a 16 GB unit, which declares an 8 GiB range
# that does not exist on this 12 GB tablet.
# Every patch in patches/local applies in numeric order: board fixes first,
# then the device tree additions (audio codec, USB-C audio path).
shopt -s nullglob
for local_patch in "$PROJECT"/patches/local/*.patch; do
    local_patch=${local_patch#"$PROJECT"/}
    if git -C sources/kernel apply --check "$PROJECT/$local_patch" 2>/dev/null; then
        git -C sources/kernel apply "$PROJECT/$local_patch"
        echo "applied local patch: $local_patch"
    else
        echo "local patch not applicable (already applied?): $local_patch"
    fi
done
shopt -u nullglob

# BusyBox is built from public source; no private binary payload is required.
archive=build/busybox-1.36.1.tar.bz2
# Vendored copy first: busybox.net is not reliably reachable from CI runners.
if [[ ! -f "$archive" && -f vendor/busybox-1.36.1.tar.bz2 ]]; then
    cp vendor/busybox-1.36.1.tar.bz2 "$archive"
fi
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 3 --connect-timeout 20 \
        --output "$archive.part" \
        https://busybox.net/downloads/busybox-1.36.1.tar.bz2
    mv "$archive.part" "$archive"
fi
echo "b8cc24c9574d809e7279c3be349795c5d5ceb6fdf19ca709f80cde50e47de314  $archive" | sha256sum -c -
if [[ ! -d sources/busybox ]]; then
    mkdir -p sources/busybox
    tar -xf "$archive" -C sources/busybox --strip-components=1
fi
mkdir -p build/busybox
cp configs/busybox.config build/busybox/.config
make -C sources/busybox O="$PROJECT/build/busybox" ARCH=arm64 \
    CROSS_COMPILE=aarch64-linux-gnu- oldconfig </dev/null
make -C sources/busybox O="$PROJECT/build/busybox" ARCH=arm64 \
    CROSS_COMPILE=aarch64-linux-gnu- -j"${JOBS:-12}" busybox
export BUSYBOX="$PROJECT/build/busybox/busybox"
export FIRMWARE_DIR="$PROJECT/inputs/firmware"
export RESCUE_DIR="$PROJECT/vendor/initramfs-rescue"

initramfs_list=configs/initramfs.list
if [[ "$ALLOW_MISSING_FIRMWARE" == 1 && -s build/missing-firmware.txt ]]; then
    python3 - <<'PY'
from pathlib import Path
missing = {line.strip() for line in Path('build/missing-firmware.txt').read_text().splitlines() if line.strip()}
kept, dropped = [], 0
for line in Path('configs/initramfs.list').read_text().splitlines():
    if line.startswith('file /lib/firmware/') and '${FIRMWARE_DIR}/' in line:
        src = line.split('${FIRMWARE_DIR}/', 1)[1].split(' ', 1)[0]
        if src in missing:
            dropped += 1
            continue
    kept.append(line)
Path('build/initramfs.list.filtered').write_text('\n'.join(kept) + '\n')
print(f'initramfs: dropped {dropped} missing firmware entries', flush=True)
PY
    initramfs_list=build/initramfs.list.filtered
fi

cc -O2 -o build/gen_init_cpio sources/kernel/usr/gen_init_cpio.c
build/gen_init_cpio -t 0 "$initramfs_list" > build/initramfs.cpio
[[ "$mode" == all ]] || exit 0

for program in clang ld.lld llvm-ar mkbootimg; do
    command -v "$program" >/dev/null || { echo "Missing host tool: $program" >&2; exit 1; }
done
mkdir -p build/kernel artifacts
cp configs/kernel.config build/kernel/.config
sources/kernel/scripts/config --file build/kernel/.config \
    --set-str INITRAMFS_SOURCE "$PROJECT/build/initramfs.cpio" \
    --set-str EXTRA_FIRMWARE_DIR "$FIRMWARE_DIR"
if [[ "$ALLOW_MISSING_FIRMWARE" == 1 ]]; then
    sources/kernel/scripts/config --file build/kernel/.config --set-str EXTRA_FIRMWARE ""
fi
# Make this a Qualcomm-only kernel. The upstream config enables 207 arm64
# platforms, so a plain build spends most of its time on Renesas/Rockchip/
# Exynos/Sunxi drivers that cannot run here. Set TRIM_PLATFORMS=0 to keep the
# stock symbol set.
if [[ "${TRIM_PLATFORMS:-1}" == 1 && -f configs/trim-platforms.txt ]]; then
    while read -r symbol; do
        case "$symbol" in ''|'#'*) continue ;; esac
        sources/kernel/scripts/config --file build/kernel/.config --disable "$symbol"
    done < configs/trim-platforms.txt
    echo "trimmed non-Qualcomm platforms and unused filesystems"
fi

make -C sources/kernel O="$PROJECT/build/kernel" ARCH=arm64 LLVM=1 olddefconfig
make -C sources/kernel O="$PROJECT/build/kernel" ARCH=arm64 LLVM=1 \
    -j"${JOBS:-12}" Image qcom/sm8750-lenovo-elden.dtb

# Ship the loadable modules too. A large part of the audio, camera and PMIC
# stack is =m, so without an installed /lib/modules/<release> the running
# system silently loses those drivers (sound card never registers, etc.).
# modules.order is produced by the modules target; modules_install alone
# fails with "No rule to make target 'modules.order'".
make -C sources/kernel O="$PROJECT/build/kernel" ARCH=arm64 LLVM=1 \
    -j"${JOBS:-12}" modules
make -C sources/kernel O="$PROJECT/build/kernel" ARCH=arm64 LLVM=1 \
    -j"${JOBS:-12}" INSTALL_MOD_PATH="$PROJECT/build/modroot" INSTALL_MOD_STRIP=1 \
    modules_install
tar -C build/modroot -czf artifacts/modules.tar.gz lib/modules
ls -lh artifacts/modules.tar.gz

cp build/kernel/arch/arm64/boot/Image artifacts/Image
cp build/kernel/arch/arm64/boot/dts/qcom/sm8750-lenovo-elden.dtb artifacts/sm8750-lenovo-elden.dtb
cp build/kernel/.config artifacts/kernel.config
: > build/empty-ramdisk
mkbootimg --header_version 4 --kernel artifacts/Image --ramdisk build/empty-ramdisk \
    --os_version 15.0.0 --os_patch_level 2026-08 \
    --cmdline "$(cat configs/cmdline.txt)" --output artifacts/boot.img
(cd artifacts && sha256sum Image sm8750-lenovo-elden.dtb kernel.config boot.img > SHA256SUMS)
echo "Built artifacts/boot.img. Test only with fastboot boot; do not flash it."
