#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -n "${KERNEL_DIR:-}" ] && [ -f "${KERNEL_DIR}/Makefile" ]; then
  :
elif [ -f "$ROOT/Makefile" ] && [ -d "$ROOT/arch/arm64" ]; then
  KERNEL_DIR="$ROOT"
elif [ -f "$ROOT/Kernel_xiaomi_vayu_lineage/Makefile" ]; then
  KERNEL_DIR="$ROOT/Kernel_xiaomi_vayu_lineage"
elif [ -f "$ROOT/Kernel_xiaomi_sm8150_vayu/Makefile" ]; then
  KERNEL_DIR="$ROOT/Kernel_xiaomi_sm8150_vayu"
else
  echo "ERROR: Source kernel tidak ditemukan" >&2
  exit 1
fi

cd "$KERNEL_DIR"

KERNEL_NAME="${KERNEL_NAME:-Vortex}"
OUT_DIR="${OUT_DIR:-out}"
JOBS="${JOBS:-8}"
TOOLS_DIR="${TOOLS_DIR:-$HOME/toolchains}"
GCC_CROSS="${GCC_CROSS:-$TOOLS_DIR/gcc-cross}"
CLANG_DIR="${CLANG_DIR:-$TOOLS_DIR/clang-r416183b}"
CLANG_URL="${CLANG_URL:-https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/refs/tags/android-12.0.0_r1/clang-r416183b.tar.gz}"
TEMPLATE_NAME="${TEMPLATE_NAME:-LawRun-8150-vayu-10.0.zip}"
TEMPLATE_ZIP="${TEMPLATE_ZIP:-$TOOLS_DIR/vayu-template-10.0.zip}"
BUILD_LOG="$OUT_DIR/build.log"

if [ -f "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/vayu.config" ]; then
  KERNEL_FLAVOR="lineage"
  DEFCONFIG="${DEFCONFIG:-vendor/sm8150-perf_defconfig}"
  CONFIG_FRAGMENTS=(
    "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/sm8150-common.config"
    "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/vayu.config"
  )
  DTB_REL="dts/qcom/sm8150-v2-xiaomi.dtb"
  BUILD_TARGETS=(Image qcom/sm8150-v2-xiaomi.dtb dtbo.img)
else
  KERNEL_FLAVOR="legacy"
  DEFCONFIG="${DEFCONFIG:-vayu_defconfig}"
  CONFIG_FRAGMENTS=()
  DTB_REL="dts/qcom/sm8150-v2.dtb"
  BUILD_TARGETS=(Image qcom/sm8150-v2.dtb dtbo.img)
fi

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

install_cross_toolchain() {
  if [ -x "$GCC_CROSS/usr/bin/aarch64-linux-gnu-gcc" ] && [ -x "$GCC_CROSS/usr/bin/arm-linux-gnueabi-gcc" ]; then
    return 0
  fi
  command -v apt-get >/dev/null 2>&1 || die "apt-get tidak tersedia"
  command -v dpkg-deb >/dev/null 2>&1 || die "dpkg-deb tidak tersedia"
  log "Download cross toolchain ke $GCC_CROSS"
  mkdir -p "$GCC_CROSS"
  local tmp
  tmp="$(mktemp -d)"
  (
    cd "$tmp"
    apt-get download \
      gcc-aarch64-linux-gnu gcc-11-aarch64-linux-gnu cpp-11-aarch64-linux-gnu cpp-aarch64-linux-gnu \
      binutils-aarch64-linux-gnu libgcc-11-dev-arm64-cross libc6-dev-arm64-cross \
      linux-libc-dev-arm64-cross libgcc-s1-arm64-cross libc6-arm64-cross \
      gcc-arm-linux-gnueabi gcc-11-arm-linux-gnueabi cpp-11-arm-linux-gnueabi cpp-arm-linux-gnueabi \
      binutils-arm-linux-gnueabi libgcc-11-dev-armel-cross libc6-dev-armel-cross \
      linux-libc-dev-armel-cross libgcc-s1-armel-cross libc6-armel-cross
  ) || {
    rm -rf "$tmp"
    die "Gagal download cross toolchain"
  }
  local f
  for f in "$tmp"/*.deb; do
    dpkg-deb -x "$f" "$GCC_CROSS"
  done
  rm -rf "$tmp"
}

install_aosp_clang() {
  if [ -x "$CLANG_DIR/bin/clang" ] && [ -x "$CLANG_DIR/bin/ld.lld" ]; then
    return 0
  fi
  command -v curl >/dev/null 2>&1 || die "curl tidak tersedia"
  command -v tar >/dev/null 2>&1 || die "tar tidak tersedia"
  log "Download AOSP clang 12.0.5 (r416183b) ke $CLANG_DIR"
  mkdir -p "$TOOLS_DIR" "$CLANG_DIR"
  local tarball
  tarball="$(mktemp "$TOOLS_DIR/.clang-r416183b.XXXXXX.tar.gz")"
  curl -fL --retry 3 -o "$tarball" "$CLANG_URL" || {
    rm -f "$tarball"
    die "Gagal download AOSP clang 12.0.5"
  }
  tar -xzf "$tarball" -C "$CLANG_DIR" || {
    rm -f "$tarball"
    die "Gagal extract AOSP clang 12.0.5"
  }
  rm -f "$tarball"
  [ -x "$CLANG_DIR/bin/clang" ] || die "clang tidak ditemukan di $CLANG_DIR/bin"
}

prepare_toolchain() {
  install_cross_toolchain
  install_aosp_clang

  export PATH="$CLANG_DIR/bin:$GCC_CROSS/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$GCC_CROSS/usr/lib/x86_64-linux-gnu:$CLANG_DIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

  CC_BIN="clang"
  LD_BIN="ld.lld"
  AR_BIN="llvm-ar"
  NM_BIN="llvm-nm"
  OBJCOPY_BIN="llvm-objcopy"
  OBJDUMP_BIN="llvm-objdump"
  STRIP_BIN="llvm-strip"
  DTC_BIN="${DTC_BIN:-dtc}"

  local b
  for b in "$CC_BIN" "$LD_BIN" "$AR_BIN" "$NM_BIN" "$OBJCOPY_BIN" "$OBJDUMP_BIN" "$STRIP_BIN" \
           "$DTC_BIN" aarch64-linux-gnu-gcc aarch64-linux-gnu-ld arm-linux-gnueabi-gcc arm-linux-gnueabi-ld \
           make bc bison flex perl python3 python2; do
    command -v "$b" >/dev/null 2>&1 || die "$b tidak ditemukan"
  done
}

prepare_kernelsu() {
  if [ ! -e "$KERNEL_DIR/KernelSU" ]; then
    log "Menyiapkan BakaSU"
    git clone https://github.com/Baka-SU/BakaSU "$KERNEL_DIR/KernelSU"
  fi
  if [ "$KERNEL_FLAVOR" = "lineage" ] && [ ! -e "$KERNEL_DIR/drivers/kernelsu" ]; then
    ln -s ../KernelSU/kernel "$KERNEL_DIR/drivers/kernelsu"
  fi
}

make_cmd() {
  make O="$OUT_DIR" ARCH=arm64 SUBARCH=arm64 \
    CC="$CC_BIN" LD="$LD_BIN" AR="$AR_BIN" NM="$NM_BIN" \
    OBJCOPY="$OBJCOPY_BIN" OBJDUMP="$OBJDUMP_BIN" STRIP="$STRIP_BIN" \
    DTC="$DTC_BIN" CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- "$@"
}

prepare_config() {
  mkdir -p "$OUT_DIR"
  export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-negrroo}"
  export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-lawrun}"

  log "Config $DEFCONFIG ($KERNEL_FLAVOR)"
  make_cmd "$DEFCONFIG" >/dev/null

  if [ "$KERNEL_FLAVOR" = "lineage" ]; then
    scripts/kconfig/merge_config.sh -m -O "$OUT_DIR" "$OUT_DIR/.config" "${CONFIG_FRAGMENTS[@]}" >/dev/null
  fi

  "$KERNEL_DIR/scripts/config" --file "$OUT_DIR/.config" -d CC_WERROR 2>/dev/null || true
  "$KERNEL_DIR/scripts/config" --file "$OUT_DIR/.config" --set-str LOCALVERSION "-$KERNEL_NAME"
  make_cmd olddefconfig >/dev/null
}

check_outputs() {
  [ -s "$OUT_DIR/arch/arm64/boot/Image" ] || die "Image tidak ditemukan"
  [ -s "$OUT_DIR/arch/arm64/boot/$DTB_REL" ] || die "dtb tidak ditemukan: $DTB_REL"
  [ -s "$OUT_DIR/arch/arm64/boot/dtbo.img" ] || die "dtbo.img tidak ditemukan"
}

build_kernel() {
  prepare_toolchain
  prepare_kernelsu
  prepare_config

  log "Compile kernel + dtb + dtbo"
  make_cmd -j"$JOBS" KCFLAGS='-w -Wno-error' "${BUILD_TARGETS[@]}" 2>&1 | tee "$BUILD_LOG"

  check_outputs
  log "Hasil build"
  ls -lh \
    "$OUT_DIR/arch/arm64/boot/Image" \
    "$OUT_DIR/arch/arm64/boot/$DTB_REL" \
    "$OUT_DIR/arch/arm64/boot/dtbo.img"
}

fetch_template() {
  if [ -s "$TEMPLATE_ZIP" ]; then
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || die "python3 tidak tersedia"
  command -v curl >/dev/null 2>&1 || die "curl tidak tersedia"
  local url
  url="$(python3 - "$TEMPLATE_NAME" <<'PY'
import json, sys, urllib.request
want = sys.argv[1]
data = json.load(urllib.request.urlopen("https://api.kde-look.org/ocs/v1/content/data/2046747?format=json", timeout=30))["data"][0]
for i in range(1, 200):
    if data.get("downloadname%d" % i) == want:
        print(data["downloadlink%d" % i])
        break
PY
)"
  [ -n "$url" ] || die "Template $TEMPLATE_NAME tidak ditemukan"
  mkdir -p "$(dirname "$TEMPLATE_ZIP")"
  log "Download template installer $TEMPLATE_NAME"
  curl -fL --retry 3 -o "$TEMPLATE_ZIP" "$url" || die "Gagal download template"
}

package_zip() {
  check_outputs
  fetch_template
  command -v unzip >/dev/null 2>&1 || die "unzip tidak tersedia"
  command -v zip >/dev/null 2>&1 || die "zip tidak tersedia"

  local tmp dest kver zip_name zip_path
  tmp="$(mktemp -d)"
  unzip -q "$TEMPLATE_ZIP" -d "$tmp" || {
    rm -rf "$tmp"
    die "Gagal extract template"
  }
  dest="$tmp/LawRun-Kernel/kernel/Old"
  mkdir -p "$dest"
  cp -f "$OUT_DIR/arch/arm64/boot/Image" "$dest/Image"
  cp -f "$OUT_DIR/arch/arm64/boot/$DTB_REL" "$dest/dtb.img"
  cp -f "$OUT_DIR/arch/arm64/boot/dtbo.img" "$dest/dtbo.img"

  sed -i 's/^kernel.string=.*/kernel.string=Vortex Kernel/' "$tmp/anykernel.sh"
  sed -i 's/This is LawRun-Kernel Installation/This is Vortex Kernel Installation/' "$tmp/LawRun-Kernel/Setup/LawRun.sh"
  kver="$(cat "$OUT_DIR/include/config/kernel.release" 2>/dev/null || echo "4.14.336")"
  printf 'v%s | %s Kernel | %s\n' "$kver" "$KERNEL_NAME" "$(date +%Y-%m-%d)" > "$tmp/version"
  zip_name="${KERNEL_NAME}-8150-vayu-${kver}-$(date +%Y%m%d).zip"
  zip_path="$KERNEL_DIR/$OUT_DIR/$zip_name"
  rm -f "$zip_path"
  (
    cd "$tmp"
    zip -qr9 "$zip_path" . -x '.git*'
  )
  rm -rf "$tmp"

  log "Zip siap"
  ls -lh "$zip_path"
  md5sum "$zip_path"
}

usage() {
  printf 'Usage: %s [build|zip|all|clean]\n' "$0"
  printf '  build  compile Image, dtb, dtbo.img\n'
  printf '  zip    package hasil build menjadi zip installer\n'
  printf '  all    build lalu package zip (default)\n'
  printf '  clean  hapus folder out\n'
  printf '\nEnvironment:\n'
  printf '  KERNEL_DIR   pilih source kernel manual\n'
  printf '  JOBS         jumlah job compile (default 8)\n'
  printf '  CLANG_DIR    lokasi AOSP clang 12.0.5 (default %s)\n' "$CLANG_DIR"
}

case "${1:-all}" in
  build)
    build_kernel
    ;;
  zip)
    package_zip
    ;;
  all)
    build_kernel
    package_zip
    ;;
  clean)
    rm -rf "$KERNEL_DIR/$OUT_DIR"
    log "Folder $OUT_DIR dihapus"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    usage
    exit 1
    ;;
esac
