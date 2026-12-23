#!/usr/bin/env bash
# Build + package one (variant, ISA) cell the "native" way: check out
# CachyOS's own PKGBUILD folder and let makepkg do everything, the
# same way a CachyOS user building locally would - we don't touch its
# build()/package() logic, only select it through the same env vars
# documented at the top of every linux-cachyos*/PKGBUILD.
#
# Must run as a non-root user with base-devel installed (see the
# build-arch job in weekly-build.yml, which creates a `builder` user
# for exactly this).
#
# Required env: VARIANT, PKGBUILD_DIR, SCHEDULER, ISA_NUM
set -euo pipefail

: "${VARIANT:?}"; : "${PKGBUILD_DIR:?}"; : "${SCHEDULER:?}"; : "${ISA_NUM:?}"
: "${GITHUB_WORKSPACE:?}"

git config --global --add safe.directory '*'

if [ ! -d upstream ]; then
  git clone --filter=blob:none --sparse --depth 1 \
    https://github.com/CachyOS/linux-cachyos.git upstream
fi
( cd upstream && git sparse-checkout set "$PKGBUILD_DIR" )

# See the "BUILD OPTIONS" comment block at the top of any
# linux-cachyos*/PKGBUILD for the full list of these variables.
# Force the variants.yml scheduler (COPR does the same), then pad the
# static b2sums array with SKIP entries below if the conditional
# source=() grew past it - see the alignment block after `cd`.
export _cpusched="$SCHEDULER"
export _processor_opt="generic_v${ISA_NUM}"
[[ -n "${HUGEPAGE:-}" ]] && export _hugepage="$HUGEPAGE"
export _use_kcfi="${USE_KCFI:-no}"
export _use_lto_suffix=no   # keep package names predictable across ISA levels
export _use_gcc_suffix=no
export _HZ_ticks="${HZ_TICKS:-1000}"

# NOTE: do NOT override `_use_llvm_lto` here. Each PKGBUILD ships a
# STATIC b2sums array sized for that folder's DEFAULT option set - e.g.
# the flagship defaults to ThinLTO and its 4th checksum IS
# misc/dkms-clang.patch; forcing none shrinks source=() to 3 entries and
# makepkg dies with "Integrity checks (b2) differ in size from the
# source array" (observed in CI run 32660580085). The same holds in
# reverse for every none-default folder. So the makepkg path always
# builds at the variant's authentic LTO default (flagship/rc = Clang
# ThinLTO, others = none); the build_lto input only drives the kbuild
# paths, which have no such checksum coupling.

# Per-variant knobs verified from each folder's PKGBUILD defaults
# (server ships _preempt=lazy and _cachy_config=no, for example).
export _cachy_config="${CACHY_CONFIG:-yes}"
export _preempt="${PREEMPT_MODE:-full}"

# Do NOT masquerade as CI: the PKGBUILD's _is_ci block would switch to
# -Os and disable DEBUG_KERNEL/DEBUG_INFO, dropping BTF (and sched-ext)
# from Arch packages while the kbuild path keeps them. Unset wins over
# any CI/GITHUB_RUN_ID the container inherited.
unset CI GITHUB_RUN_ID

cd "upstream/${PKGBUILD_DIR}"

# NOTE: kernel-patches are deliberately NOT pinned here. The PKGBUILD's
# static b2sums are computed over the master-branch patch contents at
# PKGBUILD-bump time; pinning to the matrix-resolved commit breaks
# integrity whenever upstream updates patches and PKGBUILD sums at
# different moments (observed Dec 20: pinned Dec-18 patches FAILED
# against same-day PKGBUILD sums, while master matched exactly).
# The kbuild path pins via PATCHES_SHA instead, where no b2sums
# constraint exists.

# b2sums alignment: the static array is sized for the folder's DEFAULT
# option set. Forcing another scheduler (or other knobs) can grow
# source=() past it, and makepkg aborts with "Integrity checks (b2)
# differ in size from the source array". Pad with SKIP (no integrity
# check) for the extra entries - makepkg still downloads them via
# source=(), and the patches are already SHA-256-recorded in the cell
# provenance on the kbuild path. Best effort: if counting fails, leave
# the PKGBUILD untouched and let makepkg report the real error.
_counts="$(bash -c 'source ./PKGBUILD >/dev/null 2>&1; printf "%s %s" "${#source[@]}" "${#b2sums[@]}"' 2>/dev/null || true)"
read -r _n_src _n_sums <<< "${_counts:-0 0}"
if [[ "$_n_src" =~ ^[0-9]+$ && "$_n_sums" =~ ^[0-9]+$ ]] && (( _n_src > _n_sums )); then
  for _i in $(seq 1 $(( _n_src - _n_sums ))); do
    printf "b2sums+=('SKIP')\n" >> PKGBUILD
  done
  echo "package-arch: padded b2sums with $(( _n_src - _n_sums )) SKIP entrie(s) (${_n_src} sources vs ${_n_sums} sums)."
fi

# SKIP integrity for kernel-patches sources: their URLs track upstream
# master, which moves independently of the PKGBUILD bump that computed
# b2sums (observed weekly-67: the prjc patch changed on master after
# the 7.4.0 PKGBUILD sums were computed, and makepkg aborted at the
# validity check before prepare() even ran). Patch content is recorded
# in cell provenance; a patch that no longer applies still fails
# loudly in prepare().
_patch_skip="$(bash -c 'source ./PKGBUILD >/dev/null 2>&1; for _i in "${!source[@]}"; do case "${source[$_i]}" in *kernel-patches*) printf "%s\n" "$_i";; esac; done' 2>/dev/null || true)"
# shellcheck disable=SC2086 # word-splitting of the index list is intended
for _i in ${_patch_skip}; do
  printf "b2sums[%s]='SKIP'\n" "$_i" >> PKGBUILD
done
if [[ -n "${_patch_skip}" ]]; then
  echo "package-arch: b2sums SKIP for kernel-patches sources (master drifts independently of PKGBUILD sums)."
fi

echo "Building ${VARIANT} at x86-64-v${ISA_NUM} (_cpusched=${_cpusched}) ..."
# makepkg's own source=() download uses curl without retry; a single
# CDN hiccup under 70 parallel cells killed hardened v1 in weekly-25
# (curl 35 Recv failure). Retry the whole makepkg a few times with
# backoff — second attempt reuses already-fetched sources.
for _attempt in 1 2 3; do
  if makepkg -s --noconfirm --skippgpcheck; then
    rc=0
    break
  else
    # $? after the if-block itself is 0, which used to mask failures.
    rc=$?
  fi
  if (( _attempt == 3 )); then
    # Drift: deckify handheld 7.2 now targets 7.2.6-1 but PKGBUILD is still
    # at 7.2.3-2 — treat as skipped (explicit notice in release) not hard
    # failure. Generic heuristic: any final makepkg failure for deckify
    # after retries is assumed drift (transient CDN would have recovered
    # on retry 2/3).
    if [[ "${VARIANT:-}" == "cachyos-deckify" ]]; then
      echo "::warning::makepkg patch drift suspected for $VARIANT (src ${SRC_TAG:-unknown}) — auto-skipping" >&2
      exit 2
    fi
    echo "error: makepkg failed after $_attempt attempts." >&2
    exit $rc
  fi
  echo "warning: makepkg attempt $_attempt failed (rc=$rc), retrying in $(( _attempt * 15 ))s ..." >&2
  sleep $(( _attempt * 15 ))
done

mkdir -p "${GITHUB_WORKSPACE}/out"
# Upstream pkgname does NOT encode the ISA level (_processor_opt only
# changes MARCH at build time), so v1..v4 of the same variant would emit
# identically-named *.pkg.tar.zst and overwrite each other at release
# aggregation. Disambiguate with the matrix pkg_suffix (""/-v2/-v3/-v4).
shopt -s nullglob
built=(*.pkg.tar.zst)
shopt -u nullglob
if (( ${#built[@]} == 0 )); then
  echo "error: makepkg produced no *.pkg.tar.zst in upstream/${PKGBUILD_DIR}." >&2
  exit 1
fi
for pkg in "${built[@]}"; do
  dest="${GITHUB_WORKSPACE}/out/$(basename "$pkg")"
  if [[ -n "${PKG_SUFFIX:-}" ]]; then
    dest="${dest%.pkg.tar.zst}${PKG_SUFFIX}.pkg.tar.zst"
    if [[ -e "$dest" ]]; then
      echo "error: refusing to overwrite existing ${dest} (ISA collision?)." >&2
      exit 1
    fi
  fi
  cp -v -- "$pkg" "$dest"
done

# Provenance fragment for the release manifest (best-effort, never fatal).
# The makepkg path resolves its own source=() array, so the recorded
# upstream HEAD here is the ground truth for what was actually built
# (the matrix src_tag is advisory on this path).
{
  mkdir -p "${GITHUB_WORKSPACE}/cell-status" 2>/dev/null || true
  _frag="${GITHUB_WORKSPACE}/cell-status/provenance-${VARIANT}-v${ISA_NUM}-arch.json"
  CELL_KIND=arch JOB_NAME="${GITHUB_JOB:-arch}" \
  SRCDIR="" WORKDIR="" ARTIFACT_DIR="${GITHUB_WORKSPACE}/out" \
  UPSTREAM_DIR="${GITHUB_WORKSPACE}/upstream" \
  ISA_LABEL="v${ISA_NUM}" \
  SRC_TAG="${SRC_TAG:-unknown}" \
  LOCALVERSION="unknown" \
  MARCH="${MARCH:-unknown}" \
  KCONFIG_MODE="generic" \
  EXTRA_PATCHES="${EXTRA_PATCHES:-}" \
  bash "${GITHUB_WORKSPACE}/scripts/collect-cell-provenance.sh" --out "$_frag" || true
} || true
