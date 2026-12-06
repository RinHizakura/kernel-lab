#!/usr/bin/env bash
#
# deploy-rpi-kernel.sh — Cross-build an upstream kernel tree and deploy it to a
#                 remote Raspberry Pi 4 (arm64) running Ubuntu, via the firmware
#                 A/B "tryboot" slot so a bad kernel can never brick the Pi.
#
# Boot layout (Ubuntu A/B), /boot/firmware/config.txt:
#   [all]      os_prefix=current/    <- normal boot (your active kernel)
#   [tryboot]  os_prefix=new/        <- booted ONCE on 'reboot "0 tryboot"'
#
# Flow:
#   ./deploy-rpi-kernel.sh            # build, stage new/, reboot once into it (tryboot)
#   ssh $DEPLOY_TARGET uname -r       # confirm it's your kernel
#   ./deploy-rpi-kernel.sh --promote  # make it permanent: new/ -> current/
#
# If the tryboot kernel fails to boot, just power-cycle: the firmware reverts to
# current/ automatically (tryboot is one-shot). current/ is only changed by
# --promote, which refuses unless the Pi is actually running the new kernel.
#
# The remote user needs passwordless sudo, and initramfs-tools (default on Ubuntu).
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Configuration (override via flags or environment)
# ---------------------------------------------------------------------------
: "${DEPLOY_TARGET:=pi@CHANGE-ME}"  # ssh target, e.g. pi@192.168.1.50
: "${ARCH:=arm64}"                        # CROSS_COMPILE defaults per ARCH (lib.sh)
: "${LLVM:=}"                             # set LLVM=1 to build with clang/lld
                                          # (required for arm64 KCOV with gcc < 12)
: "${JOBS:=$(nproc)}"
: "${DEFCONFIG:=defconfig}"               # in-tree defconfig (arch/arm64/configs/)
                                          # Pi downstream trees: DEFCONFIG=bcm2711_defconfig
: "${BOOT_DIR:=/boot/firmware}"           # Raspberry Pi boot partition mount
LOCALVERSION_USER="${LOCALVERSION+set}"
: "${LOCALVERSION:=}"
: "${SSH_OPTS:=-o ConnectTimeout=10}"
: "${KSRC:=}"  # kernel source tree (absolute path)
: "${CONFIG_FRAGMENTS:=}"  # space-separated .config fragments merged on top (e.g. syzkaller KCOV/KASAN)

SCRIPT_DIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
# shellcheck source=build_kernel.sh
source "$SCRIPT_DIR/build_kernel.sh"   # log/warn/die, kbuild_*
CONFIG_FRAGMENTS="$SCRIPT_DIR/config/kdump.config $SCRIPT_DIR/config/pm-debug.config${CONFIG_FRAGMENTS:+ $CONFIG_FRAGMENTS}"

DO_PROMOTE=0
DO_LIST=0
DO_SWITCH=""
DO_DELETE=""
DO_DEFCONFIG=auto      # auto = run defconfig only if .config is missing
DO_RT=""               # --rt: PREEMPT_RT instead of PREEMPT_LAZY
DO_DEBUG=""            # --debug: KASAN/LOCKDEP/kmemleak bug-hunting kernel

# SRC_DIR / STAGE_DIR are resolved from KSRC after argument parsing.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
ssh_pi() {
  ssh $SSH_OPTS "$DEPLOY_TARGET" "$@"
}

# require_space DF_PATH OVERWRITE_PATH NEEDED_KB LABEL
# Fail unless the Pi filesystem holding DF_PATH can fit NEEDED_KB. Space already
# used by OVERWRITE_PATH is credited back — it's replaced, not added, on deploy.
require_space() {
  local df_path="$1" owr_path="$2" need="$3" label="$4" avail used budget
  avail=$(ssh_pi "df -Pk '$df_path' | awk 'NR==2{print \$4}'") \
    || die "could not check free space on the Pi ($df_path)"
  used=$(ssh_pi "du -sk '$owr_path' 2>/dev/null | cut -f1" || true)
  budget=$(( avail + ${used:-0} ))
  (( need <= budget )) || die "Not enough space on the Pi for $label: need ${need}KB, have ${budget}KB at $df_path (free ${avail} + reclaimable ${used:-0}). Free up space and retry."
  log "  space OK ($label): need ${need}KB <= ${budget}KB at $df_path"
}

# stage_copy SRC NAME [DEPLOYED]
# Put local file SRC at $REMOTE_TMP/NAME for the install step. If DEPLOYED (a path
# already on the Pi) is byte-identical (md5), reuse it with a Pi-local cp instead
# of re-uploading over the network; otherwise scp. Omit DEPLOYED to always scp.
stage_copy() {
  local src="$1" name="$2" deployed="${3:-}"
  if [ -n "$deployed" ]; then
    local lsum rsum
    lsum=$(md5sum "$src" | cut -d' ' -f1)
    rsum=$(ssh_pi "md5sum '$deployed' 2>/dev/null | cut -d' ' -f1" || true)
    if [ -n "$rsum" ] && [ "$lsum" = "$rsum" ]; then
      log "  unchanged: $name (reuse Pi copy)"
      ssh_pi "cp '$deployed' '$REMOTE_TMP/$name'"
      return
    fi
  fi
  log "  uploading: $name"
  # shellcheck disable=SC2086
  scp $SSH_OPTS "$src" "$DEPLOY_TARGET:$REMOTE_TMP/$name"
}

usage() {
  sed -n '2,/^[^#]/p' "${BASH_SOURCE[0]}" | sed '/^[^#]/d; s/^#//; s/^ //'
  cat <<EOF

Flags:
  --target USER@HOST   SSH target (default: \$DEPLOY_TARGET)
  --localversion STR   Version suffix appended to KREL (default: $LOCALVERSION)
  --defconfig          Force 'make \$DEFCONFIG' before building (default: $DEFCONFIG)
  --rt                 Build a PREEMPT_RT (real-time) kernel instead of PREEMPT_LAZY
  --debug              Build a bug-hunting kernel: KASAN, UBSAN_BOUNDS, DEBUG_LIST,
                       PROVE_LOCKING, DEBUG_ATOMIC_SLEEP, KMEMLEAK
  --promote            Make the tryboot kernel permanent (new/ -> current/); skips build
  --list               Show kernels on the Pi (running, boot slots, --switch candidates,
                       un-promoted leftovers); skips build
  --switch KREL        Tryboot into an installed kernel (/boot/vmlinuz-KREL); skips build.
                       Verify with 'uname -r', then --promote — same flow as a deploy.
  --delete KREL        Remove a kernel from the Pi (refuses the running kernel and the
                       one current/ boots; dpkg-managed kernels go through apt purge)
  -h, --help           This help
EOF
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --target)       DEPLOY_TARGET="$2"; shift 2;;
    --localversion) LOCALVERSION="$2"; LOCALVERSION_USER=set; shift 2;;
    --defconfig)    DO_DEFCONFIG=force; shift;;
    --rt)           DO_RT=1; shift;;
    --debug)        DO_DEBUG=1; shift;;
    --promote)      DO_PROMOTE=1; shift;;
    --list)         DO_LIST=1; shift;;
    --switch)       DO_SWITCH="$2"; shift 2;;
    --delete)       DO_DELETE="$2"; shift 2;;
    -h|--help)      usage; exit 0;;
    *)              die "Unknown argument: $1 (try --help)";;
  esac
done

[ "$DEPLOY_TARGET" = "pi@CHANGE-ME" ] && \
  die "Set the SSH target: --target pi@HOST  (or export DEPLOY_TARGET)"

# ---------------------------------------------------------------------------
# List: show kernels on the Pi (running, boot slots, --switch candidates), no build.
# ---------------------------------------------------------------------------
if [ "$DO_LIST" = 1 ]; then
  ssh_pi "sh -euc '
    BOOT=\"$BOOT_DIR\"
    echo \"running:   \$(uname -r)\"
    for slot in current new; do
      krel=\$(cat \"\$BOOT/\$slot/.deploy-krel\" 2>/dev/null || echo \"-\")
      echo \"\$slot/:  \$krel\"
    done
    echo \"switchable:\"
    for f in /boot/vmlinuz-*; do
      [ -e \"\$f\" ] || continue
      k=\${f#/boot/vmlinuz-}
      [ -d \"/lib/modules/\$k\" ] && [ -d \"/boot/slot-\$k\" ] && echo \"  \$k\"
    done
    # modules left by a deploy that was never promoted (new/ got overwritten):
    # not bootable, not switchable, only reclaimable with --delete
    echo \"leftovers:\"
    for d in /lib/modules/*/; do
      k=\$(basename \"\$d\")
      [ \"\$k\" = \"\$(uname -r)\" ] && continue
      [ \"\$k\" = \"\$(cat \"\$BOOT/current/.deploy-krel\" 2>/dev/null)\" ] && continue
      [ \"\$k\" = \"\$(cat \"\$BOOT/new/.deploy-krel\" 2>/dev/null)\" ] && continue
      [ -d \"/boot/slot-\$k\" ] && continue
      dpkg-query -W \"linux-image-\$k\" >/dev/null 2>&1 && continue
      echo \"  \$k  (\$(du -sh \"\$d\" | cut -f1))\"
    done
  '" || die "Cannot reach $DEPLOY_TARGET over SSH"
  exit 0
fi

# ---------------------------------------------------------------------------
# Delete: remove a kernel from the Pi, no build. Refuses the running kernel
# and whatever current/ boots. dpkg-managed kernels go through apt purge so
# the package database stays consistent.
# ---------------------------------------------------------------------------
if [ -n "$DO_DELETE" ]; then
  log "Deleting kernel $DO_DELETE on $DEPLOY_TARGET"
  ssh_pi "sudo sh -euc '
    set -eu
    K=\"$DO_DELETE\"
    BOOT=\"$BOOT_DIR\"
    run=\$(uname -r)
    cur=\$(cat \"\$BOOT/current/.deploy-krel\" 2>/dev/null || echo \"\")
    [ \"\$K\" != \"\$run\" ] || { echo \"REFUSING: \$K is the running kernel\"; exit 1; }
    [ \"\$K\" != \"\$cur\" ] || { echo \"REFUSING: \$K is what current/ boots\"; exit 1; }
    if dpkg-query -W -f \"\\\${db:Status-Abbrev}\" \"linux-image-\$K\" 2>/dev/null | grep -q \"^ii\"; then
      echo \"dpkg-managed kernel -> apt purge\"
      DEBIAN_FRONTEND=noninteractive apt-get purge -y \"linux-image-\$K\" \"linux-modules-\$K\"
    elif [ -d \"/lib/modules/\$K\" ] || [ -f \"/boot/vmlinuz-\$K\" ]; then
      rm -rf \"/lib/modules/\$K\" \"/boot/vmlinuz-\$K\" \"/boot/initrd.img-\$K\" \
             \"/boot/System.map-\$K\" \"/boot/config-\$K\"
    else
      echo \"no such kernel on the Pi: \$K (try --list)\"; exit 1
    fi
    rm -rf \"/boot/slot-\$K\"
    echo \"deleted: \$K\"
  '"
  exit 0
fi

# ---------------------------------------------------------------------------
# Switch: stage an already-installed kernel (/boot/vmlinuz-KREL) into the new/
# tryboot slot and boot it once, no build. Same safety as a deploy: current/
# is untouched, a failed boot power-cycles back, --promote makes it permanent.
# ---------------------------------------------------------------------------
if [ -n "$DO_SWITCH" ]; then
  log "Checking connectivity to $DEPLOY_TARGET"
  ssh_pi true || die "Cannot reach $DEPLOY_TARGET over SSH"
  log "Verifying A/B tryboot layout on the Pi"
  ssh_pi "test -d '$BOOT_DIR/current' && grep -q 'tryboot_a_b=1' '$BOOT_DIR/autoboot.txt' && grep -q 'os_prefix=new/' '$BOOT_DIR/config.txt'" \
    || die "Pi is not using the current//new/ A/B tryboot layout — aborting to stay brick-safe."
  log "Staging $DO_SWITCH into new/ (tryboot slot; current/ untouched)"
  ssh_pi "sudo sh -euc '
    set -eu
    K=\"$DO_SWITCH\"
    BOOT=\"$BOOT_DIR\"
    [ -f \"/boot/vmlinuz-\$K\" ] || { echo \"no /boot/vmlinuz-\$K on the Pi — try --list\"; exit 1; }
    [ -d \"/lib/modules/\$K\" ]  || { echo \"no /lib/modules/\$K on the Pi — kernel not usable\"; exit 1; }
    [ -d \"/boot/slot-\$K\" ]    || { echo \"no /boot/slot-\$K on the Pi — only kernels promote has parked are switchable\"; exit 1; }
    # restore the slot parked at promote time — the exact cmdline/DTB/overlay
    # state this kernel last booted with
    rm -rf \"\$BOOT/new\"
    mkdir \"\$BOOT/new\"
    rsync -a \"/boot/slot-\$K/\" \"\$BOOT/new/\"
    install -m644 \"/boot/vmlinuz-\$K\" \"\$BOOT/new/vmlinuz\"
    if [ -f \"/boot/initrd.img-\$K\" ]; then
      install -m644 \"/boot/initrd.img-\$K\" \"\$BOOT/new/initrd.img\"
    else
      mkinitramfs -o \"\$BOOT/new/initrd.img\" \"\$K\"
    fi
    printf %s \"\$K\" > \"\$BOOT/new/.deploy-krel\"
    echo \"new/ slot ready: \$K\"
  '"
  log "Rebooting once into the new/ slot via tryboot"
  ssh_pi "sudo reboot '0 tryboot'" || true
  log "After it comes back: ssh $DEPLOY_TARGET uname -r  (expect $DO_SWITCH), then $0 --promote"
  exit 0
fi

# ---------------------------------------------------------------------------
# Promote: new/ -> current/, no build. The replaced kernel is kept bootable
# (image/initrd/boot-slot parked in /boot for --switch; remove with --delete).
# Refuses unless the Pi is actually running the kernel staged in new/.
# ---------------------------------------------------------------------------
if [ "$DO_PROMOTE" = 1 ]; then
  log "Checking connectivity to $DEPLOY_TARGET"
  ssh_pi true || die "Cannot reach $DEPLOY_TARGET over SSH"
  log "Promoting new/ -> current/ (replaced kernel kept; --delete to reclaim)"
  ssh_pi "sudo sh -euc '
    set -eu
    BOOT=\"$BOOT_DIR\"
    [ -d \"\$BOOT/new\" ] || { echo \"no \$BOOT/new to promote — deploy first\"; exit 1; }
    want=\$(cat \"\$BOOT/new/.deploy-krel\" 2>/dev/null || echo \"\")
    run=\$(uname -r)
    if [ -z \"\$want\" ] || [ \"\$want\" != \"\$run\" ]; then
      echo \"REFUSING: new/ holds \${want:-?} but the Pi is running \$run.\"
      echo \"Boot the new kernel first:  sudo reboot \\\"0 tryboot\\\"  then re-run --promote.\"
      exit 1
    fi
    # keep the replaced kernel: park its image/initrd under /boot (its modules/
    # System.map/config are already there) so --switch can boot it again later.
    # Reclaim space explicitly with --delete.
    old=\$(cat \"\$BOOT/current/.deploy-krel\" 2>/dev/null || echo \"\")
    if [ -n \"\$old\" ] && [ \"\$old\" != \"\$run\" ]; then
      install -m600 \"\$BOOT/current/vmlinuz\"    \"/boot/vmlinuz-\$old\"
      install -m600 \"\$BOOT/current/initrd.img\" \"/boot/initrd.img-\$old\"
      # park the rest of the slot too (cmdline/DTBs/overlays) so --switch can
      # restore the exact boot state instead of re-synthesizing it
      rm -rf \"/boot/slot-\$old\"
      rsync -a --exclude=vmlinuz --exclude=initrd.img \"\$BOOT/current/\" \"/boot/slot-\$old/\"
      echo \"kept old kernel \$old: vmlinuz/initrd/slot parked in /boot (reclaim with --delete)\"
    fi
    rm -rf \"\$BOOT/current\"
    mv \"\$BOOT/new\" \"\$BOOT/current\"
    echo \"promoted: current/=\$run\"
  '"
  log "Done. Normal reboots now run your kernel from current/."
  exit 0
fi

# ---------------------------------------------------------------------------
# Resolve kernel source tree (KSRC) + pre-flight
# ---------------------------------------------------------------------------
SRC_DIR=$(cd "$KSRC" 2>/dev/null && pwd) \
  || die "KSRC not set or not a directory: '${KSRC}'  (edit KSRC at the top, or export it)"
KSRC="$SRC_DIR"
kbuild_check_tree            # also settles KOUT (O= build dir, default $KSRC/build-$ARCH)
STAGE_DIR="${KOUT}/.deploy-staging"
KSELF_STAGE="${KOUT}/.deploy-kselftest"  # `make ... install` output: binaries + run_kselftest.sh, no .c
log "Kernel source: $SRC_DIR"
log "Build dir    : $KOUT"

kbuild_check_tools

finalize_localversion() {
  if [ -n "$LOCALVERSION_USER" ]; then return; fi
  [ -f "$KOUT/.config" ] || die "no .config yet — cannot derive version hash"
  local cfg head
  cfg="$(sha1sum "$KOUT/.config" | cut -c1-8)"
  head="$(git -C "$SRC_DIR" rev-parse --short=8 HEAD 2>/dev/null || echo nogit)"
  LOCALVERSION="${DO_DEBUG:+-debug}${DO_RT:+-rt}-g${cfg}-${head}"
  log "Auto version suffix: $LOCALVERSION (.config sha1 + git HEAD)"
}

# ---------------------------------------------------------------------------
# Kernel config: one function per concern, via kbuild_enable/kbuild_disable
# ---------------------------------------------------------------------------

# Deployment tweaks on top of the stock defconfig:
#   - disable LOCALVERSION_AUTO so KREL stays a stable "X.Y.Z$LOCALVERSION"
#     (no git hash / -dirty suffix) -> predictable module path on the Pi.
#   - enable SQUASHFS_XZ: bcm2711_defconfig sets SQUASHFS=y but leaves the xz
#     decompressor off. Ubuntu snaps are xz-compressed squashfs, so without
#     this they fail to mount ("Filesystem uses xz compression. This is not
#     supported") and systemd hangs at boot. SQUASHFS_XZ selects XZ_DEC,
#     which olddefconfig pulls in.
config_defconfig_tweaks() {
  log "Applying config tweaks (disable LOCALVERSION_AUTO; enable SQUASHFS_XZ)"
  kbuild_disable LOCALVERSION_AUTO
  kbuild_enable SQUASHFS_XZ
}

# Ensure the netfilter/routing features Tailscale needs, on TOP of whatever
# .config we ended up with (fresh defconfig OR reused).
config_tailscale() {
  log "Ensuring Tailscale/netfilter kernel options (=y)"
  kbuild_enable \
    NF_TABLES NFT_COMPAT \
    NF_CONNTRACK NF_NAT \
    NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_MARK \
    NETFILTER_XT_MATCH_CONNTRACK \
    NETFILTER_XT_MATCH_CONNMARK NETFILTER_XT_TARGET_CONNMARK \
    NETFILTER_XT_TARGET_MASQUERADE \
    IP_ADVANCED_ROUTER IP_MULTIPLE_TABLES \
    WIREGUARD
}

# Firmware in /lib/firmware/brcm on the Pi is untouched by the kernel build.
# The distro ships brcmfmac firmware ZSTD-compressed (.zst); without the
# compressed-firmware loader the kernel only looks for the uncompressed names,
# gets -ENOENT, and wlan0 never appears. FW_LOADER_COMPRESS_ZSTD lets it
# decompress them in place.
config_wifi() {
  log "Ensuring Pi onboard wifi (brcmfmac) + ZSTD firmware loader are built"
  kbuild_enable \
    CFG80211 MAC80211 \
    BRCMUTIL BRCMFMAC \
    FW_LOADER_COMPRESS FW_LOADER_COMPRESS_ZSTD
}

config_hz_1000() {
  log "Ensuring HZ=1000"
  kbuild_disable HZ_250
  kbuild_enable HZ_1000
}

# PREEMPT_RT is one choice in the same "Preemption Model" menu (needs EXPERT,
# excludes PREEMPT_DYNAMIC), so --rt just picks a different member.
config_preempt_sched() {
  kbuild_disable PREEMPT_NONE PREEMPT_VOLUNTARY PREEMPT PREEMPT_LAZY PREEMPT_RT PREEMPT_DYNAMIC
  if [ "$DO_RT" = 1 ]; then
    log "Ensuring PREEMPT_RT (real-time)"
    kbuild_enable EXPERT PREEMPT_RT
  else
    log "Ensuring PREEMPT_LAZY (dynamic)"
    kbuild_enable PREEMPT_LAZY PREEMPT_DYNAMIC
  fi
}

# arm64 defconfig aligns functions to 4 bytes, so any code-size change anywhere
# reshuffles every hot function's cache-line alignment. Forcing 64B alignment
# removes that lottery (+1% image size) so kernel-to-kernel comparisons
# measure code, not layout. Needs EXPERT.
config_function_align64() {
  log "Ensuring 64B function alignment (DEBUG_FORCE_FUNCTION_ALIGN_64B)"
  kbuild_enable EXPERT DEBUG_FORCE_FUNCTION_ALIGN_64B
}

# Enable the timerlat tracer (FTRACE, TIMERLAT_TRACER) so the suite can measure
config_tracing() {
  log "Ensuring rtla tracers (FTRACE, TIMERLAT_TRACER, OSNOISE_TRACER, HIST_TRIGGERS)"
  kbuild_enable FTRACE TIMERLAT_TRACER OSNOISE_TRACER HIST_TRIGGERS  # rtla osnoise hist needs the hist trigger
}

# arm64 defconfig ships THP in "always" mode, which is a net win on a desktop/server
# with lots of RAM and a TLB that can hold 2MB entries. On the Pi 4, THP is a net
# loss: every 2MB fault zeroes 2MB at ~8GB/s (~250us), fork pays huge page COW/split,
# khugepaged scans in the background — and nothing in the suite is TLB-bound enough
# to earn it back.
config_no_thp() {
  log "Ensuring THP off (TRANSPARENT_HUGEPAGE)"
  kbuild_disable TRANSPARENT_HUGEPAGE
}

# slowpoke's bio benchmark runs fio against /dev/nullb0: the block layer with no media behind it
config_null_blk() {
  log "Ensuring null_blk (BLK_DEV_NULL_BLK=y)"
  kbuild_enable BLK_DEV_NULL_BLK
}

# --debug: detectors for workload soak runs
config_debug() {
  if [ "$DO_DEBUG" != 1 ]; then
    # PROVE_LOCKING/DEBUG_LIST select user-visible symbols that survive a later
    # non-debug build and re-select LOCKDEP via olddefconfig; clear them too.
    kbuild_disable KASAN UBSAN DEBUG_LIST LIST_HARDENED PROVE_LOCKING LOCKDEP DEBUG_LOCK_ALLOC \
      DEBUG_WW_MUTEX_SLOWPATH DEBUG_SPINLOCK DEBUG_MUTEXES DEBUG_RT_MUTEXES DEBUG_RWSEMS \
      DEBUG_ATOMIC_SLEEP DEBUG_KMEMLEAK
    return
  fi
  log "Ensuring debug detectors (KASAN, UBSAN_BOUNDS, DEBUG_LIST, PROVE_LOCKING, DEBUG_ATOMIC_SLEEP, KMEMLEAK)"
  kbuild_enable KASAN KASAN_OUTLINE KASAN_VMALLOC UBSAN UBSAN_BOUNDS DEBUG_LIST \
    PROVE_LOCKING DEBUG_ATOMIC_SLEEP DEBUG_KMEMLEAK
  kbuild_disable KASAN_INLINE KASAN_STACK
  if [ -n "$LLVM" ]; then
    kbuild_disable KASAN_GENERIC; kbuild_enable KASAN_SW_TAGS
  else
    kbuild_disable KASAN_SW_TAGS; kbuild_enable KASAN_GENERIC
  fi
}

# ---------------------------------------------------------------------------
# 1. Build
# ---------------------------------------------------------------------------
  # Force-apply the tryboot patch before building (idempotent). Without it,
  # `reboot "0 tryboot"` is a no-op on mainline and the A/B deploy silently
  # never boots new/. tryboot/ holds one version per kernel series whose
  # context differs (7.3.patch, 7.4.patch, ...); the first that is already
  # applied or applies cleanly wins, so one tree can be checked out at any of
  # them. None fitting means a rebase moved the context: add a new version
  # rather than build a half-patched kernel.
  applied=""
  for KERNEL_PATCH in "$SCRIPT_DIR"/tryboot/*.patch; do
    if git -C "$SRC_DIR" apply --reverse --check "$KERNEL_PATCH" 2>/dev/null; then
      log "tryboot patch already applied (${KERNEL_PATCH##*/})"; applied=1; break
    elif git -C "$SRC_DIR" apply "$KERNEL_PATCH" 2>/dev/null; then
      log "Applied tryboot patch (${KERNEL_PATCH##*/})"; applied=1; break
    fi
  done
  [ -n "$applied" ] || die "no tryboot patch in $SCRIPT_DIR/tryboot/ applies to $SRC_DIR"

  if [ "$DO_DEFCONFIG" = force ] || { [ "$DO_DEFCONFIG" = auto ] && [ ! -f "$KOUT/.config" ]; }; then
    log "Generating .config from $DEFCONFIG"
    kbuild_make "$DEFCONFIG"
    config_defconfig_tweaks
    kbuild_make olddefconfig
  else
    log "Reusing existing .config"
  fi

  # Apply extra config tweaks
  config_tailscale
  config_wifi
  config_hz_1000
  config_preempt_sched
  config_function_align64
  config_tracing
  config_no_thp
  config_null_blk
  config_debug

  # Apply any extra fragments provided by the user (e.g. syzkaller KCOV/KASAN)
  kbuild_merge_fragments

  kbuild_make olddefconfig

  finalize_localversion

  log "Building Image.gz, modules and DTBs (-j$JOBS)"
  # Image.gz (not raw Image): the RPi firmware detects the gzip magic and
  # decompresses on load, so the boot-partition vmlinuz shrinks ~3-4x.
  kbuild_make Image.gz modules dtbs

  log "Installing modules into staging dir"
  rm -rf "$STAGE_DIR"
  kbuild_make INSTALL_MOD_PATH="$STAGE_DIR" INSTALL_MOD_STRIP=1 modules_install

  # kselftests: `install` stages only the runnable artifacts (compiled binaries,
  # scripts, run_kselftest.sh) into KSELF_STAGE — no .c sources. Cross-compiling
  # the full suite is best-effort: a target that won't build for arm64 must not
  # abort the kernel deploy.
  log "Building kselftests (cross-compile is best-effort)"
  rm -rf "$KSELF_STAGE"
  kbuild_make headers
  if make -C "$SRC_DIR/tools/testing/selftests" O="$KOUT" \
       ARCH="$(arch_name kernel "$ARCH")" CROSS_COMPILE="$CROSS_COMPILE" ${LLVM:+LLVM="$LLVM"} -j"$JOBS" \
       install INSTALL_PATH="$KSELF_STAGE"; then
    log "kselftests staged -> $KSELF_STAGE"
  else
    warn "kselftest build had failures — deploying whatever installed"
  fi

KREL="$(kbuild_make -s kernelrelease 2>/dev/null)"
[ -n "$KREL" ] || die "Could not determine kernel release (build first?)"
log "Kernel release: $KREL  ->  $BOOT_DIR/new/ (tryboot slot; current/ untouched)"

IMAGE="$(kbuild_kimg).gz"
CONFIG_SRC="$KOUT/.config"
SYSMAP_SRC="$KOUT/System.map"
DTB_NAME="bcm2711-rpi-4-b.dtb"
DTB_SRC="$KOUT/arch/arm64/boot/dts/broadcom/$DTB_NAME"

# Vendor overlays in config.txt (vc4-kms-v3d/disable-bt/dwc2) are written against
# downstream labels; the firmware part-applies them to the upstream DTB and the
# kernel dies before console. The upstream DTB already enables vc4 KMS in-tree, so
# replace each with a no-op overlay in the new/ slot.
NEUTRALIZE_OVERLAYS="vc4-kms-v3d disable-bt dwc2"
DTC_BIN="$(command -v dtc || echo "$KOUT/scripts/dtc/dtc")"

[ -f "$IMAGE" ]      || die "Missing $IMAGE — run the build first."
[ -f "$CONFIG_SRC" ] || die "Missing $CONFIG_SRC — run the build first."
[ -f "$SYSMAP_SRC" ] || die "Missing $SYSMAP_SRC — run the build first."
[ -f "$DTB_SRC" ]    || die "Missing $DTB_SRC — build dtbs first (make dtbs)."
[ -x "$DTC_BIN" ] || command -v "$DTC_BIN" >/dev/null 2>&1 \
  || die "dtc not found — install device-tree-compiler, or build the kernel (scripts/dtc/dtc)"

# Stage the upstream DTB + a no-op overlay on the build host ($DTB_WORK also holds
# the cmdline). The no-op replaces the incompatible vendor overlays in new/.
DTB_WORK="$KOUT/.deploy-dtb"
DTB_OUT="$DTB_WORK/$DTB_NAME"
NOOP_DTBO="$DTB_WORK/noop.dtbo"
rm -rf "$DTB_WORK"; mkdir -p "$DTB_WORK"
cp "$DTB_SRC" "$DTB_OUT"
printf '/dts-v1/;\n/plugin/;\n/ { };\n' | "$DTC_BIN" -@ -I dts -O dtb -o "$NOOP_DTBO" 2>/dev/null \
  || die "dtc: failed to build no-op overlay"

# Sanity-check the staging dir exists here.
[ -d "$STAGE_DIR/lib/modules/$KREL" ] || die "No staged modules at $STAGE_DIR/lib/modules/$KREL"

# ---------------------------------------------------------------------------
# 2. Deploy into the new/ tryboot slot (current/ stays untouched)
# ---------------------------------------------------------------------------
log "Checking connectivity to $DEPLOY_TARGET"
ssh_pi true || die "Cannot reach $DEPLOY_TARGET over SSH"

log "Verifying A/B tryboot layout on the Pi"
ssh_pi "test -d '$BOOT_DIR/current' && grep -q 'tryboot_a_b=1' '$BOOT_DIR/autoboot.txt' && grep -q 'os_prefix=new/' '$BOOT_DIR/config.txt'" \
  || die "Pi is not using the current//new/ A/B tryboot layout — aborting to stay brick-safe."

log "Verifying initramfs tooling on the Pi"
ssh_pi "command -v mkinitramfs >/dev/null 2>&1" \
  || die "mkinitramfs missing on the Pi — run: sudo apt install initramfs-tools"

command -v rsync >/dev/null 2>&1 || die "rsync not found locally"
ssh_pi "command -v rsync >/dev/null 2>&1" \
  || die "rsync missing on the Pi — run: sudo apt install rsync"

REMOTE_TMP="/tmp/kdeploy.$$"
ssh_pi "mkdir -p '$REMOTE_TMP'"

# Build new/cmdline.txt from the golden current/ one: drop whatever serial
# console it uses (console=serial0 / ttyAMA0 / ttyS0) and point it at our
# mainline mini-uart ($SERIAL_TTY) so the login getty lands on the 40-pin header.
SERIAL_TTY="ttyS1"
log "Preparing cmdline (console=$SERIAL_TTY)"
NEW_CMDLINE="$(ssh_pi "cat '$BOOT_DIR/current/cmdline.txt'" \
  | sed -E "s/console=(serial[0-9]|ttyAMA[0-9]|ttyS[0-9]),[0-9]+//g; s/  +/ /g; s/^ //; s/ *\$//")"
case "$NEW_CMDLINE" in
  *"console=$SERIAL_TTY,"*) ;;
  *) NEW_CMDLINE="$NEW_CMDLINE console=$SERIAL_TTY,115200" ;;
esac
printf '%s' "$NEW_CMDLINE" > "$DTB_WORK/cmdline.txt"
log "  -> $NEW_CMDLINE"

# Rootfs (ext4, 29G): the big module tree installs here; vmlinuz/System.map/
# config also transit REMOTE_TMP (/tmp) — sum them. The boot-slot (FAT) check is
# deferred until after the initrd is built.
log "Checking free space on the Pi rootfs"
ROOTFS_KB=$(du -skc "$STAGE_DIR/lib/modules/$KREL" "$IMAGE" "$SYSMAP_SRC" "$CONFIG_SRC" | tail -1 | cut -f1)
require_space "/lib/modules" "/lib/modules/$KREL" "$ROOTFS_KB" "modules + System.map + vmlinuz"

log "Copying artifacts to the Pi (md5-skip unchanged)"
stage_copy "$IMAGE"      vmlinuz            "$BOOT_DIR/new/vmlinuz"
stage_copy "$SYSMAP_SRC" "System.map-$KREL" "/boot/System.map-$KREL"
stage_copy "$CONFIG_SRC" "config-$KREL"     "/boot/config-$KREL"
stage_copy "$DTB_OUT"    "$DTB_NAME"        "$BOOT_DIR/new/$DTB_NAME"      # upstream DTB
stage_copy "$NOOP_DTBO"  noop.dtbo
stage_copy "$DTB_WORK/cmdline.txt" cmdline.txt

# rsync delta straight into /lib/modules on the Pi
# --rsync-path runs the remote side as root so it can write under /lib.
log "Syncing modules -> /lib/modules/$KREL (rsync delta)"
# shellcheck disable=SC2086
rsync -a --delete --info=progress2 -e "ssh $SSH_OPTS" --rsync-path="sudo rsync" \
  "$STAGE_DIR/lib/modules/$KREL/" "$DEPLOY_TARGET:/lib/modules/$KREL/"

# kselftests -> Pi:~/kselftest (run with: cd kselftest && sudo ./run_kselftest.sh)
if [ -d "$KSELF_STAGE" ]; then
  log "Syncing kselftests -> $DEPLOY_TARGET:~/kselftest (rsync delta)"
  # shellcheck disable=SC2086
  rsync -a --delete --info=progress2 -e "ssh $SSH_OPTS" \
    "$KSELF_STAGE/" "$DEPLOY_TARGET:kselftest/"
fi

# Build the initrd on the roomy rootfs (REMOTE_TMP is under /tmp), NOT straight
# into the tight FAT slot — so its real size is known before we commit anything
# to /boot/firmware. depmod + config/System.map must land first: mkinitramfs
# reads them (config -> compression check; depmod -> module dep metadata).
log "Building initrd on the Pi (staged on rootfs, not the boot slot)"
ssh_pi "sudo sh -euc '
  set -eu
  depmod \"$KREL\"
  install -m644 \"$REMOTE_TMP/config-$KREL\" \"/boot/config-$KREL\"
  install -m600 \"$REMOTE_TMP/System.map-$KREL\" \"/boot/System.map-$KREL\"
  mkinitramfs -o \"$REMOTE_TMP/initrd.img\" \"$KREL\"
'"

log "Checking free space on the Pi boot slot (measured)"
CLONE_KB=$(ssh_pi "b='$BOOT_DIR/current'; echo \$(( \$(du -sk \"\$b\" | cut -f1) - \$(du -sk \"\$b/vmlinuz\" 2>/dev/null | cut -f1 || echo 0) - \$(du -sk \"\$b/initrd.img\" 2>/dev/null | cut -f1 || echo 0) ))")
NEWFILES_KB=$(ssh_pi "du -skc \"$REMOTE_TMP/vmlinuz\" \"$REMOTE_TMP/initrd.img\" | tail -1 | cut -f1")
require_space "$BOOT_DIR" "$BOOT_DIR/new" "$(( CLONE_KB + NEWFILES_KB ))" "boot new/ slot"

log "Staging new/ slot on the Pi (current/ untouched)"
ssh_pi "sudo sh -euc '
  set -eu
  BOOT=\"$BOOT_DIR\"
  [ -d \"\$BOOT/current\" ] || { echo \"no \$BOOT/current slot\"; exit 1; }
  rm -rf \"\$BOOT/new\"
  mkdir \"\$BOOT/new\"
  rsync -a --exclude=vmlinuz --exclude=initrd.img \"\$BOOT/current/\" \"\$BOOT/new/\"
  install -m644 \"$REMOTE_TMP/vmlinuz\"    \"\$BOOT/new/vmlinuz\"
  install -m644 \"$REMOTE_TMP/initrd.img\" \"\$BOOT/new/initrd.img\"
  install -m644 \"$REMOTE_TMP/$DTB_NAME\"  \"\$BOOT/new/$DTB_NAME\"
  install -m644 \"$REMOTE_TMP/cmdline.txt\" \"\$BOOT/new/cmdline.txt\"
  # neutralise vendor overlays that corrupt the upstream DTB (no-op, per-slot)
  for ov in $NEUTRALIZE_OVERLAYS; do
    [ -e \"\$BOOT/new/overlays/\$ov.dtbo\" ] && \
      install -m644 \"$REMOTE_TMP/noop.dtbo\" \"\$BOOT/new/overlays/\$ov.dtbo\"
  done
  printf %s \"$KREL\" > \"\$BOOT/new/.deploy-krel\"
  rm -rf \"$REMOTE_TMP\"
  echo \"new/ slot ready: $KREL \"
'"

# ---------------------------------------------------------------------------
# 3. Tryboot: boot the new/ slot once (one-shot; auto-reverts if it fails)
# ---------------------------------------------------------------------------
log "Rebooting once into the new/ slot via tryboot"
ssh_pi "sudo reboot '0 tryboot'" || true

cat <<EOF

$(log "Tryboot issued — the Pi boots new/ exactly once.")
  After it comes back, verify:
      ssh $DEPLOY_TARGET 'uname -r'      # expect: $KREL
  Run the kselftests on it (run_kselftest.sh: -l list, -c COLLECTION, -t COLLECTION:TEST):
      ssh $DEPLOY_TARGET 'cd kselftest && sudo ./run_kselftest.sh -c net'
      ssh $DEPLOY_TARGET 'cd kselftest && sudo ./run_kselftest.sh -t net:reuseport_bpf'
  If it booted and looks good, make it permanent:
      $0 --promote
  If it did NOT come back (or shows the old kernel), it failed safely — the
  firmware reverted to current/. Power-cycle if needed; nothing was promoted.
EOF
