# AGENTS.md — Catatan Kerja Kernel Vortex Vayu

## Identitas proyek
- Repo: `/home/java/android_kernel_xiaomi_vayu` (kernel Xiaomi vayu, 4.14.336).
- Build utama: `./b.sh build`, `./b.sh zip`, `./b.sh all`, `./b.sh clean`.
- Toolchain: AOSP Clang `/home/java/toolchain/clang-r416183b` + GCC 4.9 aarch64/arm.
- `JOBS` default wajib `$(nproc)` (jangan dikurangi/dipaksa `nice`).
- Tuning aktif di `arch/arm64/configs/vendor/xiaomi/vayu.config`:
  `CONFIG_SDCARD_FS=y`, ThinLTO (`CONFIG_LTO_CLANG=y`, `CONFIG_THINLTO=y`),
  `schedutil`, `CONFIG_HZ_300=y`, BakaSU/KernelSU (`CONFIG_KSU=y`),
  proteksi thermal tidak dinonaktifkan. RAM: ZRAM aktif di defconfig +
  kompresor `CONFIG_CRYPTO_LZ4/LZ4HC/ZSTD=y`, `CONFIG_PAGE_OWNER` dimatikan.

## Struktur payload zip (acuan: SanREmore, TANPA ikut anykernel.sh-nya)
Zip installer harus berisi:
- `Image.gz-dtb` = gzip `Image` + appended DTB gabungan 4 FDT.
- `dtb` = gabungan 4 DTB Xiaomi dengan urutan asli ROM/SanREmore:
  1. `sm8150-v2-xiaomi.dtb` (SM8150 v2)
  2. `sm8150p-v2-xiaomi.dtb` (SM8150P v2)
  3. `sm8150p-xiaomi.dtb` (SM8150P v1)
  4. `sm8150-xiaomi.dtb` (SM8150 v1)
- `dtbo.img` = HANYA overlay vayu (`vayu-sm8150-overlay.dtbo`), 1 entry
  (`model = "VAYU"`, `qcom,board-id = <0x2f 0x00>`).
  JANGAN pakai `out/arch/arm64/boot/dtbo.img` hasil target kernel Makefile,
  karena itu berisi 13 overlay semua device (entry pertama `andromeda`).

Payload final disimpan di folder permanen `TEMPLATE/` (hasil ekstrak template
SilonT sekali saja); `b.sh zip`/`all` langsung mengganti payload di sana tanpa
unzip ulang tiap packaging.

## anykernel.sh
- Tetap pakai template AnyKernel3 milik kita, JANGAN tiru `anykernel.sh`
  custom SanREmore (menu volume key, `patch_cmdline`, `e404_args`, dll).
- Setting wajib:
  - `kernel.string=Vortex Kernel`
  - `device.name1=vayu`, `device.name2=bhima`
  - `supported.versions=13 - 17`
- Template kita memakai `write_boot;` yang otomatis memanggil `flash_dtbo`.
  Karena itu `dtbo.img` di zip wajib benar-benar overlay vayu 1 entry.

## Penyebab bootloop zip lama (jangan diulang)
Zip Vortex lama (4.14.336) yang di-flash di HP user (Infinity/HyperOS 4,
Android 17, SDK 37, OrangeFox R12.0) bootloop karena:
- `dtb` di boot.img cuma 1 FDT (`sm8150-v2-xiaomi.dtb`, 501 KB), bukan 4 FDT.
- `dtbo.img` yang di-flash berukuran 3.79 MB berisi 13 overlay semua device
  (entry[0] `andromeda-sm8150-overlay.dtbo`), menimpa dtbo vayu asli.
- Kernel yang dipaket bukan format `Image.gz-dtb` (gzip Image + appended DTB).

Backup boot+dtbo asli dari OrangeFox sebelum flash tersimpan di perangkat:
`/sdcard1/Fox/BACKUPS/ef3c008a/2026-12-26--05-57-35_CP2A260605016_release-keys/`
(`boot.emmc.win`, `dtbo.emmc.win`). Backup boot tersebut berisi kernel
`4.19.707-SanREmore` (HP sebelumnya terpasang kernel SanREmore), walau user
menyebut kernel default ROM Infinity 4.14. Setelah flash zip baru, selalu
backup boot + dtbo dulu di OrangeFox; kalau bootloop restore keduanya.

## Status uji ROM (26 Des 2026)
- Zip baru (`Image.gz-dtb` 23.7 MB, `dtb` 4 FDT, `dtbo.img` vayu 1 entry)
  sudah di-flash dan **booting normal di ArrowOS 13** (`TQ3A.230901.001`,
  SDK 33): kernel `4.14.336-Vortex+`, sdcardfs aktif, governor `schedutil`,
  `CONFIG_LTO_CLANG=y`/`CONFIG_THINLTO=y`, `CONFIG_HZ_300=y`,
  `CONFIG_SDCARD_FS=y`, `CONFIG_KSU=y`.
- Di Infinity/HyperOS 4 Android 17 (SDK 37) zip baru masih bootloop walau
  payload boot terverifikasi benar (kernel Vortex + appended dtb 4 FDT cocok,
  dtbo partisi valid 1 entry). Jadi masalahnya bukan struktur payload zip,
  melainkan kompatibilitas kernel 4.14.336 dengan ROM Android 17 tersebut
  (sebelumnya ROM itu jalan dengan SanREmore 4.19.707 / kernel 4.14.357).
  Kalau mau dukung Android 17, perlu investigasi lanjut (config/DTB/vendor
  module/ABI).

## Verifikasi payload
Payload yang benar (build 4.14.336-Vortex+):
- `dtb` ± 2,001,112 byte, berisi 4 FDT.
- `Image.gz-dtb` ± 23.7 MB; setelah gzip didekompresi = raw `Image`, dan sisa
  appended DTB-nya identik dengan `dtb`.
- `dtbo.img` ± 339,254 byte, `dt_table_header`: `dt_entry_count = 1`.
- Cek cepat: `python3 out/.bin/mkdtboimg.py dump out/arch/arm64/boot/dtbo-vayu.img`.
- Output zip: `out/Vortex-8150-vayu-4.14.336-Vortex+-YYYYMMDD.zip`.

## Kebersihan Git
- Jangan commit `out/` (build output) atau `TEMPLATE/` (template + payload
  lokal); keduanya sudah di-ignore di `.gitignore` root.
- Jangan sentuh/revert perubahan working tree lain yang sudah ada sebelumnya
  (banyak status `D`/`T` pre-existing) dan jangan commit perubahan yang tidak
  diminta.
