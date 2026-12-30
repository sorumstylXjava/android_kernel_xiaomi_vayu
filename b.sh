#!/usr/bin/env bash
set -Eeuo pipefail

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
if [[ "$OUT_DIR" = /* ]]; then
  OUT_PATH="$OUT_DIR"
else
  OUT_PATH="$KERNEL_DIR/$OUT_DIR"
fi
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"

# Lokasi toolchain. Default mengikuti layout di mesin ini:
#   $TOOLS_DIR/clang-r416183b
#   $TOOLS_DIR/aarch64-linux-android-4.9
#   $TOOLS_DIR/arm-linux-androideabi-4.9
if [ -z "${TOOLS_DIR:-}" ]; then
  for d in "$HOME/toolchain" "$HOME/toolchains" "/home/java/toolchain" "/home/java/toolchains"; do
    if [ -d "$d" ]; then
      TOOLS_DIR="$d"
      break
    fi
  done
fi
TOOLS_DIR="${TOOLS_DIR:-$HOME/toolchain}"

find_first_dir() {
  local fallback="$1"
  shift
  if [ -d "$fallback" ]; then
    printf '%s\n' "$fallback"
    return
  fi
  local d
  for d in "$@"; do
    if [ -d "$d" ]; then
      printf '%s\n' "$d"
      return
    fi
  done
  printf '%s\n' "$fallback"
}

if [ -z "${CLANG_DIR:-}" ]; then
  CLANG_DIR="$(find_first_dir "$TOOLS_DIR/clang-r416183b" "$TOOLS_DIR"/clang-r* "$TOOLS_DIR"/clang-*)"
fi
if [ -z "${GCC64_DIR:-}" ]; then
  GCC64_DIR="$(find_first_dir "$TOOLS_DIR/aarch64-linux-android-4.9" "$TOOLS_DIR"/aarch64-linux-android-* "$TOOLS_DIR"/aarch64-linux-gnu-*)"
fi
if [ -z "${GCC32_DIR:-}" ]; then
  GCC32_DIR="$(find_first_dir "$TOOLS_DIR/arm-linux-androideabi-4.9" "$TOOLS_DIR"/arm-linux-androideabi-* "$TOOLS_DIR"/arm-linux-gnueabi-*)"
fi

CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-android-}"
CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32:-arm-linux-androideabi-}"
CLANG_TRIPLE="${CLANG_TRIPLE:-aarch64-linux-gnu-}"

TEMPLATE_ZIP="${TEMPLATE_ZIP:-}"
TEMPLATE_DIR="${TEMPLATE_DIR:-$KERNEL_DIR/TEMPLATE}"
SUPPORTED_VERSIONS="${SUPPORTED_VERSIONS:-13 - 17}"
BUILD_LOG="$OUT_PATH/build.log"

if [ -f "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/vayu.config" ]; then
  KERNEL_FLAVOR="lineage"
  DEFCONFIG="${DEFCONFIG:-vendor/sm8150-perf_defconfig}"
  CONFIG_FRAGMENTS=(
    "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/sm8150-common.config"
    "$KERNEL_DIR/arch/arm64/configs/vendor/xiaomi/vayu.config"
  )
  DTB_REL="dts/qcom/sm8150-v2-xiaomi.dtb"
  # Urutan sama dengan DTB asli ROM/SanREmore:
  # sm8150 v2, sm8150p v2, sm8150p v1, sm8150 v1.
  DTB_LIST=(
    "dts/qcom/sm8150-v2-xiaomi.dtb"
    "dts/qcom/sm8150p-v2-xiaomi.dtb"
    "dts/qcom/sm8150p-xiaomi.dtb"
    "dts/qcom/sm8150-xiaomi.dtb"
  )
  DTBO_OVERLAY_REL="dts/qcom/vayu-sm8150-overlay.dtbo"
  ASSEMBLED_DTB_REL="arch/arm64/boot/dtb"
  ASSEMBLED_KERNEL_REL="arch/arm64/boot/Image.gz-dtb"
  ASSEMBLED_DTBO_REL="arch/arm64/boot/dtbo-vayu.img"
  # `dtbs` membangun 4 base DTB Xiaomi (dependensi overlay) + semua overlay.
  BUILD_TARGETS=(Image dtbs)
else
  KERNEL_FLAVOR="legacy"
  DEFCONFIG="${DEFCONFIG:-vayu_defconfig}"
  CONFIG_FRAGMENTS=()
  DTB_REL="dts/qcom/sm8150-v2.dtb"
  DTB_LIST=("$DTB_REL")
  DTBO_OVERLAY_REL=""
  ASSEMBLED_DTB_REL="arch/arm64/boot/dtb"
  ASSEMBLED_KERNEL_REL="arch/arm64/boot/Image.gz-dtb"
  ASSEMBLED_DTBO_REL="arch/arm64/boot/dtbo.img"
  BUILD_TARGETS=(Image qcom/sm8150-v2.dtb dtbo.img)
fi

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

ensure_python2() {
  # Kernel 4.14 memanggil `python2` untuk mkdtboimg.py. Kalau python2 tidak
  # terpasang, pakai wrapper python3 + salinan mkdtboimg.py yang sudah
  # disesuaikan ke python3.
  if command -v python2 >/dev/null 2>&1; then
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || die "python3 tidak tersedia"
  local py2dir="$OUT_PATH/.bin"
  mkdir -p "$py2dir"
  python3 - "$KERNEL_DIR/scripts/dtc/libfdt/mkdtboimg.py" "$py2dir/mkdtboimg.py" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src).read()
s = s.replace('xrange(', 'range(')
s = s.replace("array('c', ' ' * self.__metadata_size)",
              "bytearray(b' ' * self.__metadata_size)")
s = s.replace('dt_entry_buf = ""', 'dt_entry_buf = b""')
s = s.replace("offset = self.dt_entries_offset / 4",
              "offset = self.dt_entries_offset // 4")
s = s.replace("self.dt_entries_offset - self._DT_TABLE_HEADER_SIZE) / 4",
              "self.dt_entries_offset - self._DT_TABLE_HEADER_SIZE) // 4")
open(dst, 'w').write(s)
PY
  cat > "$py2dir/python2" <<'EOF'
#!/usr/bin/env python3
import os
import runpy
import sys
import warnings

warnings.filterwarnings("ignore", category=SyntaxWarning)
if len(sys.argv) < 2:
    sys.exit("usage: python2 <script.py> [args...]")
script = sys.argv[1]
if script.endswith("scripts/dtc/libfdt/mkdtboimg.py"):
    compat = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          "mkdtboimg.py")
    if os.path.exists(compat):
        script = compat
sys.argv = sys.argv[1:]
runpy.run_path(script, run_name="__main__")
EOF
  chmod +x "$py2dir/python2"
  export PATH="$py2dir:$PATH"
}

assemble_payload() {
  local img="$OUT_PATH/arch/arm64/boot/Image"
  local dtb_out="$OUT_PATH/$ASSEMBLED_DTB_REL"
  local kimg_out="$OUT_PATH/$ASSEMBLED_KERNEL_REL"
  local dtbo_out="$OUT_PATH/$ASSEMBLED_DTBO_REL"
  local f tmp overlay

  [ -s "$img" ] || die "Image tidak ditemukan: $img"
  for f in "${DTB_LIST[@]}"; do
    [ -s "$OUT_PATH/arch/arm64/boot/$f" ] || \
      die "dtb tidak ditemukan: $f (jalankan ./b.sh build)"
  done

  # 1) dtb gabungan 4 varian Xiaomi (format QCDT multi-FDT di boot.img).
  tmp="${dtb_out}.tmp"
  : > "$tmp"
  for f in "${DTB_LIST[@]}"; do
    cat "$OUT_PATH/arch/arm64/boot/$f" >> "$tmp"
  done
  mv -f "$tmp" "$dtb_out"

  # 2) Image.gz-dtb = gzip Image + appended dtb gabungan.
  tmp="${kimg_out}.tmp"
  gzip -n -f -9 -c "$img" > "$tmp"
  cat "$dtb_out" >> "$tmp"
  mv -f "$tmp" "$kimg_out"

  # 3) dtbo.img khusus vayu (1 entry overlay, bukan 13 overlay semua device).
  if [ -n "$DTBO_OVERLAY_REL" ]; then
    overlay="$OUT_PATH/arch/arm64/boot/$DTBO_OVERLAY_REL"
    [ -s "$overlay" ] || die "overlay dtbo vayu tidak ditemukan: $DTBO_OVERLAY_REL"
    ensure_python2
    tmp="${dtbo_out}.tmp"
    rm -f "$tmp"
    python2 "$KERNEL_DIR/scripts/dtc/libfdt/mkdtboimg.py" \
      create "$tmp" --page_size=4096 "$overlay" >/dev/null || {
      rm -f "$tmp"
      die "Gagal membuat dtbo.img vayu"
    }
    mv -f "$tmp" "$dtbo_out"
  fi
}

prepare_toolchain() {
  [ -x "$CLANG_DIR/bin/clang" ] || die "AOSP clang tidak ditemukan di $CLANG_DIR/bin/clang (set CLANG_DIR)"
  [ -x "$CLANG_DIR/bin/ld.lld" ] || die "ld.lld tidak ditemukan di $CLANG_DIR/bin/ld.lld"

  # Pastikan bin lokal (dtc, bc, zip, dll) ikut terbaca.
  [ -d "$HOME/.local/bin" ] && PATH="$HOME/.local/bin:$PATH"
  [ -d "/home/java/.local/bin" ] && PATH="/home/java/.local/bin:$PATH"
  export PATH="$CLANG_DIR/bin:$GCC64_DIR/bin:$GCC32_DIR/bin:$PATH"

  # Cek cross compiler sesuai prefix yang dipakai.
  command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1 || \
    die "Cross compiler ${CROSS_COMPILE}gcc tidak ditemukan (cek GCC64_DIR=$GCC64_DIR)"
  command -v "${CROSS_COMPILE_ARM32}gcc" >/dev/null 2>&1 || \
    die "Cross compiler ${CROSS_COMPILE_ARM32}gcc tidak ditemukan (cek GCC32_DIR=$GCC32_DIR)"

  CC_BIN="clang"
  LD_BIN="ld.lld"
  AR_BIN="llvm-ar"
  NM_BIN="llvm-nm"
  OBJCOPY_BIN="llvm-objcopy"
  OBJDUMP_BIN="llvm-objdump"
  STRIP_BIN="llvm-strip"
  DTC_BIN="${DTC_BIN:-dtc}"

  local b
  for b in "$CC_BIN" "$LD_BIN" "$AR_BIN" "$NM_BIN" \
           "$OBJCOPY_BIN" "$OBJDUMP_BIN" "$STRIP_BIN" \
           "$DTC_BIN" make bc bison flex perl; do
    command -v "$b" >/dev/null 2>&1 || die "$b tidak ditemukan di PATH"
  done
  command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || \
    die "python tidak ditemukan di PATH"

  ensure_python2

  log "Toolchain"
  printf '  Clang       : %s\n' "$("$CC_BIN" --version | head -n 1)"
  printf '  Clang dir   : %s\n' "$CLANG_DIR"
  printf '  GCC 64-bit  : %s\n' "$(command -v "${CROSS_COMPILE}gcc")"
  printf '  GCC 32-bit  : %s\n' "$(command -v "${CROSS_COMPILE_ARM32}gcc")"
}

prepare_kernelsu() {
  if [ ! -e "$KERNEL_DIR/KernelSU" ]; then
    log "Menyiapkan KernelSU/BakaSU"
    git clone https://github.com/Baka-SU/BakaSU "$KERNEL_DIR/KernelSU" || \
      die "Gagal clone KernelSU/BakaSU"
  fi

  if [ "$KERNEL_FLAVOR" = "lineage" ]; then
    # Layout yang diminta Kbuild: drivers/kernelsu -> ../KernelSU/kernel.
    # Kalau sebelumnya berupa salinan direktori, rapikan jadi symlink.
    if [ -d "$KERNEL_DIR/drivers/kernelsu" ] && [ ! -L "$KERNEL_DIR/drivers/kernelsu" ]; then
      if [ -d "$KERNEL_DIR/KernelSU/kernel" ] && \
         diff -rq "$KERNEL_DIR/drivers/kernelsu" "$KERNEL_DIR/KernelSU/kernel" >/dev/null 2>&1; then
        log "Merapikan drivers/kernelsu menjadi symlink ke ../KernelSU/kernel"
        rm -rf "$KERNEL_DIR/drivers/kernelsu"
        ln -s ../KernelSU/kernel "$KERNEL_DIR/drivers/kernelsu"
      else
        die "drivers/kernelsu bukan symlink dan isinya berbeda dengan KernelSU/kernel"
      fi
    elif [ ! -e "$KERNEL_DIR/drivers/kernelsu" ]; then
      ln -s ../KernelSU/kernel "$KERNEL_DIR/drivers/kernelsu"
    fi

    # Kbuild BakaSU membaca versi dari metadata git induk folder kernel.
    # Repo ini menyimpan source BakaSU tanpa .git, jadi buat repo lokal tipis.
    if [ ! -e "$KERNEL_DIR/KernelSU/.git" ]; then
      log "Menyiapkan metadata git BakaSU (sekali saja)"
      git -C "$KERNEL_DIR/KernelSU" init -q
      git -C "$KERNEL_DIR/KernelSU" config user.email "build@local"
      git -C "$KERNEL_DIR/KernelSU" config user.name "b.sh"
      git -C "$KERNEL_DIR/KernelSU" add -f kernel >/dev/null
      git -C "$KERNEL_DIR/KernelSU" commit -qm "BakaSU kernel source" >/dev/null
      git -C "$KERNEL_DIR/KernelSU" tag -f v4.2.0 >/dev/null 2>&1 || true
    fi
  fi
}

make_cmd() {
  make O="$OUT_DIR" ARCH=arm64 SUBARCH=arm64 \
    CC="$CC_BIN" LD="$LD_BIN" AR="$AR_BIN" NM="$NM_BIN" \
    OBJCOPY="$OBJCOPY_BIN" OBJDUMP="$OBJDUMP_BIN" STRIP="$STRIP_BIN" \
    DTC="$DTC_BIN" CLANG_TRIPLE="$CLANG_TRIPLE" \
    CROSS_COMPILE="$CROSS_COMPILE" CROSS_COMPILE_ARM32="$CROSS_COMPILE_ARM32" "$@"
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
  [ -s "$OUT_PATH/arch/arm64/boot/Image" ] || die "Image tidak ditemukan"
  [ -s "$OUT_PATH/$ASSEMBLED_DTB_REL" ] || die "dtb gabungan tidak ditemukan (jalankan build)"
  [ -s "$OUT_PATH/$ASSEMBLED_KERNEL_REL" ] || die "Image.gz-dtb tidak ditemukan (jalankan build)"
  [ -s "$OUT_PATH/$ASSEMBLED_DTBO_REL" ] || die "dtbo.img vayu tidak ditemukan (jalankan build)"
}

build_kernel() {
  prepare_toolchain
  prepare_kernelsu
  prepare_config

  log "Compile kernel + 4 dtb + overlay vayu (jobs=$JOBS)"
  make_cmd -j"$JOBS" "KCFLAGS=${KCFLAGS:--w -Wno-error}" "${BUILD_TARGETS[@]}" 2>&1 | tee "$BUILD_LOG"

  log "Menyusun payload (dtb gabungan, Image.gz-dtb, dtbo vayu)"
  assemble_payload
  check_outputs
  log "Hasil build"
  ls -lh \
    "$OUT_PATH/$ASSEMBLED_KERNEL_REL" \
    "$OUT_PATH/$ASSEMBLED_DTB_REL" \
    "$OUT_PATH/$ASSEMBLED_DTBO_REL"
}

find_local_template() {
  local d f
  for d in "$HOME/Downloads" "/home/java/Downloads"; do
    [ -d "$d" ] || continue
    for f in "$d"/SilonT*Vayu*.zip "$d"/SilonT*vayu*.zip "$d"/*AnyKernel3*.zip "$d"/*anykernel*.zip; do
      if [ -s "$f" ]; then
        TEMPLATE_ZIP="$f"
        return 0
      fi
    done
  done
  return 1
}

prepare_template_dir() {
  if [ -f "$TEMPLATE_DIR/anykernel.sh" ] && [ -f "$TEMPLATE_DIR/tools/ak3-core.sh" ]; then
    return 0
  fi

  if [ -z "$TEMPLATE_ZIP" ] || [ ! -s "$TEMPLATE_ZIP" ]; then
    if ! find_local_template; then
      die "Template AnyKernel tidak ditemukan. Letakkan zip template di ~/Downloads atau set TEMPLATE_ZIP"
    fi
  fi

  command -v unzip >/dev/null 2>&1 || die "unzip tidak tersedia"
  log "Menyiapkan folder template: $TEMPLATE_DIR"
  mkdir -p "$TEMPLATE_DIR"
  unzip -oq "$TEMPLATE_ZIP" -d "$TEMPLATE_DIR" || die "Gagal extract template"
  # Buang payload kernel lama; payload baru disalin tiap package.
  rm -f "$TEMPLATE_DIR"/Image "$TEMPLATE_DIR"/Image.* "$TEMPLATE_DIR"/*-dtb \
        "$TEMPLATE_DIR"/dtb "$TEMPLATE_DIR"/dtb.img \
        "$TEMPLATE_DIR"/dtbo "$TEMPLATE_DIR"/dtbo.img
  [ -f "$TEMPLATE_DIR/anykernel.sh" ] || die "Template tidak valid: anykernel.sh tidak ditemukan"
}

write_banner() {
  cat > "$TEMPLATE_DIR/banner" <<'EOF'
__   __  ___   ____    _____   _____  __  __
\ \ / / / _ \ |  _ \  |_   _| | ____| \ \/ /
 \ V /  | | | | |_) |   | |   |  _|    \  /
  \ /   | |_| |  _ <    | |   | |___   /  \
  \_/   \___/ |_| \_\   |_|   |_____| /_/\_\
============================================
       VORTEX KERNEL  |  VAYU SM8150
EOF
}

package_zip() {
  assemble_payload
  check_outputs
  prepare_template_dir
  command -v zip >/dev/null 2>&1 || die "zip tidak tersedia"

  local kver zip_name zip_path
  # Payload kernel baru langsung diganti di folder template (tanpa unzip ulang).
  rm -f "$TEMPLATE_DIR"/Image "$TEMPLATE_DIR"/Image.* "$TEMPLATE_DIR"/*-dtb \
        "$TEMPLATE_DIR"/dtb "$TEMPLATE_DIR"/dtb.img \
        "$TEMPLATE_DIR"/dtbo "$TEMPLATE_DIR"/dtbo.img
  cp -f "$OUT_PATH/$ASSEMBLED_KERNEL_REL" "$TEMPLATE_DIR/Image.gz-dtb"
  cp -f "$OUT_PATH/$ASSEMBLED_DTB_REL" "$TEMPLATE_DIR/dtb"
  cp -f "$OUT_PATH/$ASSEMBLED_DTBO_REL" "$TEMPLATE_DIR/dtbo.img"

  sed -i "s/^kernel\.string=.*/kernel.string=${KERNEL_NAME} Kernel/" "$TEMPLATE_DIR/anykernel.sh"
  if grep -q '^supported\.versions=' "$TEMPLATE_DIR/anykernel.sh"; then
    sed -i "s/^supported\.versions=.*/supported.versions=${SUPPORTED_VERSIONS}/" "$TEMPLATE_DIR/anykernel.sh"
  else
    sed -i "/^device\.name2=/a supported.versions=${SUPPORTED_VERSIONS}" "$TEMPLATE_DIR/anykernel.sh"
  fi
  write_banner

  kver="$(cat "$OUT_DIR/include/config/kernel.release" 2>/dev/null || echo "4.14.336")"
  printf 'v%s | %s Kernel | %s\n' "$kver" "$KERNEL_NAME" "$(date +%Y-%m-%d)" > "$TEMPLATE_DIR/version"
  zip_name="${KERNEL_NAME}-8150-vayu-${kver}-$(date +%Y%m%d).zip"
  zip_path="$KERNEL_DIR/$OUT_DIR/$zip_name"
  rm -f "$zip_path"
  (
    cd "$TEMPLATE_DIR"
    zip -qr9 "$zip_path" . -x '.git*'
  )

  log "Zip siap"
  ls -lh "$zip_path"
  md5sum "$zip_path"
}

usage() {
  printf 'Usage: %s [build|zip|all|clean]\n' "$0"
  printf '  build  compile Image, 4 dtb, overlay vayu, Image.gz-dtb, dtbo.img (default)\n'
  printf '  zip    package hasil build menjadi zip installer\n'
  printf '  all    build lalu package zip\n'
  printf '  clean  hapus folder out\n'
  printf '\nEnvironment:\n'
  printf '  KERNEL_DIR   pilih source kernel manual\n'
  printf '  JOBS         jumlah job compile (default %s)\n' "$JOBS"
  printf '  OUT_DIR      folder output (default out)\n'
  printf '  KERNEL_NAME  nama kernel/localversion (default Vortex)\n'
  printf '  TOOLS_DIR    root toolchain (default %s)\n' "$TOOLS_DIR"
  printf '  CLANG_DIR    lokasi AOSP clang (default %s)\n' "$CLANG_DIR"
  printf '  GCC64_DIR    lokasi GCC aarch64 (default %s)\n' "$GCC64_DIR"
  printf '  GCC32_DIR    lokasi GCC arm (default %s)\n' "$GCC32_DIR"
  printf '  TEMPLATE_ZIP  zip template AnyKernel (default cari di ~/Downloads)\n'
  printf '  TEMPLATE_DIR  folder template permanen (default %s)\n' "$TEMPLATE_DIR"
  printf '  SUPPORTED_VERSIONS  batas Android di anykernel.sh (default %s)\n' "$SUPPORTED_VERSIONS"
}

case "${1:-build}" in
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
    rm -rf "$OUT_DIR"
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
