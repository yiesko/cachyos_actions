#!/usr/bin/env bash
# One (variant, ISA) kbuild cell producing BOTH .deb and .rpm from a
# SINGLE compiled tree.
#
# Why merged: bindeb-pkg and binrpm-pkg only *package* an already-built
# tree - running them back-to-back costs one full compile plus two fast
# packaging passes, versus two full compiles when they were separate
# matrix jobs. Both formats are distro-generic kbuild outputs; the RPM
# side uses Ubuntu's own rpmbuild (apt package 'rpm'), which handles the
# kernel's generated spec fine.
#
# Required env: VARIANT, PKGBUILD_DIR, SCHEDULER, ISA_NUM, MARCH
# Optional env: SRC_TAG, USE_LTO, CACHY_CONFIG, PREEMPT_MODE, HZ_TICKS,
#               KCONFIG_MODE, ISA_LABEL, PKG_FORMAT, EXTRA_PATCHES,
#               CCACHE_DIR, CCACHE_MAXSIZE
#   ISA_NUM stays the Kconfig selector (1..4, passed to prepare/configure).
#   ISA_LABEL is the human/package label (default "v<ISA_NUM>", custom e.g.
#     "v2-ivybridge"): it drives LOCALVERSION/ISA passed to package-*.sh so
#     tuned builds never collide with generic ones. Lowercase, dpkg-safe.
#   PKG_FORMAT=all|deb|rpm (default all): custom single builds may want
#     only one family; weekly matrix always builds both.
set -euo pipefail

# Provenance: cell wall-clock start for the release manifest fragment.
CELL_START_EPOCH="$(date +%s 2>/dev/null || echo 0)"
export CELL_START_EPOCH

: "${VARIANT:?}"; : "${PKGBUILD_DIR:?}"; : "${SCHEDULER:?}"
: "${ISA_NUM:?}"; : "${MARCH:?}"

# Fail fast on package-name-illegal characters: bindeb-pkg only surfaces
# dpkg's lowercase rule AFTER the full compile (~1h wasted per cell).
# Reconstruct the effective LOCALVERSION with the same rules as
# package-deb.sh/package-rpm.sh and refuse uppercase up front (dpkg
# requires [a-z0-9][-+.:a-z0-9]+). RPM would tolerate more, but every
# kbuild cell builds BOTH formats from one tree.
case "${USE_LTO:-none}" in
  none) _lto_suffix="" ;;
  thin|thin-dist|full) _lto_suffix="-${USE_LTO}" ;;
  *) echo "error: unknown USE_LTO value: ${USE_LTO:-}" >&2; exit 1 ;;
esac
# Builder tag auto-normalization: bare `yieskow` -> `-yieskow` so uname -r
# always carries it after the config suffixes; empty stays empty (opt-out).
# NOTE: ${VAR-default} (no colon) so BUILDER_SUFFIX="" truly disables.
BUILDER_SUFFIX="${BUILDER_SUFFIX--yieskow}"
if [[ -n "$BUILDER_SUFFIX" && "$BUILDER_SUFFIX" != [-+._]* ]]; then
  BUILDER_SUFFIX="-$BUILDER_SUFFIX"
fi
export BUILDER_SUFFIX
_effective_localversion="-${VARIANT}-${ISA_LABEL:-${ISA_NUM:+v}${ISA_NUM:-}}${_lto_suffix}${BUILDER_SUFFIX}"
if [[ "$_effective_localversion" == *[A-Z]* ]]; then
  echo "error: LOCALVERSION '$_effective_localversion' contains uppercase - dpkg package names must be lowercase." >&2
  exit 1
fi
if [[ "${_effective_localversion}" == *" "* ]]; then
  echo "error: LOCALVERSION '$_effective_localversion' contains spaces." >&2
  exit 1
fi
# ISA label for the packaging passes: weekly "vN", custom "vN-tuning".
ISA_LABEL="${ISA_LABEL:-v${ISA_NUM}}"

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPTS_DIR")"

# Provenance: patch applier records per-patch hashes here; the cell
# collector below picks it up. Explicit path (not the applier default)
# so kbuild, dry-runs and custom builds all agree.
export PROVENANCE_RECORD="${ROOT_DIR}/kernel-src/applied-patches.tsv"

# Base toolchain + kbuild's declared debian build-deps (kernel 7.x
# hard-fails bindeb-pkg without them - observed in CI) + rpm tooling for
# the second packaging pass. LTO cells additionally need LLVM.
PKGS=(build-essential debhelper libdw-dev bc bison cpio dwarves flex
      libelf-dev libssl-dev perl python3 zstd dpkg-dev ccache
      ca-certificates curl git gpg rpm elfutils)
if [[ "${USE_LTO:-none}" != "none" ]]; then
  PKGS+=(clang lld llvm)
fi

export DEBIAN_FRONTEND=noninteractive
if [[ "$(id -u)" -eq 0 ]]; then
  APT=(apt-get)
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  # GitHub Actions runners: non-root user with passwordless sudo.
  APT=(sudo apt-get)
else
  echo "warning: no root/sudo available - assuming deps are preinstalled." >&2
  APT=()
fi
if (( ${#APT[@]} )); then
  # One transient mirror failure must not kill a 2h cell: retry the update.
  for attempt in 1 2 3; do
    if "${APT[@]}" update -qq; then
      break
    elif (( attempt == 3 )); then
      echo "error: apt-get update failed 3 times - aborting before the build." >&2
      exit 1
    fi
    sleep 15
  done
  "${APT[@]}" install -y -qq "${PKGS[@]}"
fi

# Fail fast on a full disk: a kernel tree + 2 packaging passes needs
# ~12 GB or more; GitHub runners only have ~14 GB free AFTER the cleanup
# step, so the 12 GB floor below is the hard minimum observed to work.
echo "--- disk preflight ---"
df -h / /tmp
avail_kb="$(df -k / --output=avail | tail -n1 | tr -d ' ')"
if (( avail_kb < 12 * 1024 * 1024 )); then
  echo "error: less than 12 GB free on / - kernel build will hit ENOSPC." >&2
  exit 1
fi

export PATH="/usr/lib/ccache:${PATH}"
export CCACHE_DIR="${CCACHE_DIR:-${ROOT_DIR}/ccache}"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-3G}"
mkdir -p "$CCACHE_DIR"
ccache -M "$CCACHE_MAXSIZE" >/dev/null || echo "warning: ccache unavailable - building without cache." >&2
# Stats discipline: zero counters now so the end-of-cell readout below is
# THIS cell's hit rate (not lifetime), answering whether ccache earns its
# ~10GB repo quota across weekly version bumps.
ccache -z >/dev/null 2>&1 || true
echo "--- ccache baseline ---"
ccache -s 2>&1 | head -n 12 || true

bash "${SCRIPTS_DIR}/set-march.sh" "$MARCH"

# prepare may exit 2 for drift (patch vs src_tag mismatch) — turn it into a
# skipped cell (explicit notice in release) instead of a hard failure.
set +e
WORKDIR="${ROOT_DIR}/kernel-src" \
SRC_TAG="${SRC_TAG:-}" \
PKGBUILD_DIR="$PKGBUILD_DIR" \
SCHEDULER="$SCHEDULER" \
ISA_NUM="$ISA_NUM" \
KCONFIG_MODE="${KCONFIG_MODE:-generic}" \
bash "${SCRIPTS_DIR}/prepare-kernel-source.sh"
_prepare_rc=$?
set -e
if (( _prepare_rc == 2 )); then
  echo "::warning::Skipping kbuild cell $VARIANT/$ISA_LABEL: patch drift (see provenance skipped_reason)" >&2
  _ws="${GITHUB_WORKSPACE:-$ROOT_DIR}"
  mkdir -p "${_ws}/cell-status" 2>/dev/null || true
  case "${USE_LTO:-none}" in none) _sk_suf="" ;; *) _sk_suf="-${USE_LTO}" ;; esac
  echo "skipped:drift: patch $MAJOR vs $SRC_TAG" > "${_ws}/cell-status/${VARIANT}-${ISA_LABEL}-kbuild${_sk_suf}.txt" 2>/dev/null || true
  # Still emit a provenance fragment so the release can list the skip explicitly
  {
    _frag="${_ws}/cell-status/provenance-${VARIANT}-${ISA_LABEL}${_sk_suf}.json"
    _sk_tag="${SRC_TAG:-unknown}"
    _sk_reason="drift: patch series vs src_tag $_sk_tag"
    SKIPPED_REASON="$_sk_reason" \
    CELL_KIND=kbuild JOB_NAME="${GITHUB_JOB:-kbuild}" \
    SRCDIR="${ROOT_DIR}/kernel-src/$_sk_tag" WORKDIR="${ROOT_DIR}/kernel-src" ARTIFACT_DIR="" \
    LOCALVERSION="$_effective_localversion" UPSTREAM_DIR="" \
    bash "${SCRIPTS_DIR}/collect-cell-provenance.sh" --out "$_frag" || true
  } || true
  echo "kbuild cell skipped (drift) — not a failure"
  exit 0
elif (( _prepare_rc != 0 )); then
  exit $_prepare_rc
fi

# ensure-rust-bindgen may have installed a rustup toolchain under
# ~/.cargo/bin during prepare; that export does not propagate from
# the prepare child shell, so add it here for the packaging passes.
[[ -d "$HOME/.cargo/bin" ]] && export PATH="$HOME/.cargo/bin:$PATH"

SRCDIR="$(find "${ROOT_DIR}/kernel-src" -maxdepth 1 -mindepth 1 -type d -name 'cachyos-*' -print -quit)"
if [[ -z "${SRCDIR:-}" ]]; then
  echo "error: no cachyos-* source tree under ${ROOT_DIR}/kernel-src after prepare." >&2
  exit 1
fi
if [[ "$(find "${ROOT_DIR}/kernel-src" -maxdepth 1 -mindepth 1 -type d -name 'cachyos-*' | wc -l)" -gt 1 ]]; then
  echo "error: multiple cachyos-* trees under ${ROOT_DIR}/kernel-src - refusing to guess." >&2
  find "${ROOT_DIR}/kernel-src" -maxdepth 1 -mindepth 1 -type d -name 'cachyos-*' >&2
  exit 1
fi

CELL_ENV=(
  VARIANT="$VARIANT"
  SCHEDULER="$SCHEDULER"
  MARCH="$MARCH"
  SRCDIR="$SRCDIR"
  GITHUB_WORKSPACE="${GITHUB_WORKSPACE:-$ROOT_DIR}"
)

echo "=== Packaging (.deb/.rpm from one compile; PKG_FORMAT=${PKG_FORMAT:-all}) ==="
case "${PKG_FORMAT:-all}" in
  all|deb)
    echo "=== Packaging pass: .deb ==="
    env "${CELL_ENV[@]}" ISA="$ISA_LABEL" \
      bash "${SCRIPTS_DIR}/package-deb.sh"
    ;;
esac
case "${PKG_FORMAT:-all}" in
  all|rpm)
    echo "=== Packaging pass: .rpm (tree already built - fast) ==="
    env "${CELL_ENV[@]}" ISA="$ISA_LABEL" \
      bash "${SCRIPTS_DIR}/package-rpm.sh"
    ;;
esac
case "${PKG_FORMAT:-all}" in
  all|deb|rpm) : ;;
  *) echo "error: unknown PKG_FORMAT: ${PKG_FORMAT:-}" >&2; exit 1 ;;
esac

OUT_DIR="${GITHUB_WORKSPACE:-$ROOT_DIR}/out"
shopt -s nullglob
staged_pkgs=("$OUT_DIR"/*.deb "$OUT_DIR"/*.rpm)
shopt -u nullglob
if (( ${#staged_pkgs[@]} == 0 )); then
  echo "error: kbuild cell finished with zero packages staged in ${OUT_DIR}." >&2
  exit 1
fi
echo "kbuild cell complete: ${#staged_pkgs[@]} package(s) staged."
echo "--- ccache final (this cell) ---"
ccache -s 2>&1 | head -n 12 || true

# Provenance fragment for the release manifest (best-effort, never fatal).
# Lands in cell-status/ so it uploads with the existing cell artifact.
{
  _ws="${GITHUB_WORKSPACE:-$ROOT_DIR}"
  mkdir -p "${_ws}/cell-status" 2>/dev/null || true
  case "${USE_LTO:-none}" in
    none) _frag_suffix="" ;;
    *) _frag_suffix="-${USE_LTO}" ;;
  esac
  _frag="${_ws}/cell-status/provenance-${VARIANT}-${ISA_LABEL}${_frag_suffix}.json"
  CELL_KIND=kbuild JOB_NAME="${GITHUB_JOB:-kbuild}" \
  SRCDIR="$SRCDIR" WORKDIR="${ROOT_DIR}/kernel-src" ARTIFACT_DIR="$OUT_DIR" \
  LOCALVERSION="$_effective_localversion" \
  UPSTREAM_DIR="" \
  bash "${SCRIPTS_DIR}/collect-cell-provenance.sh" --out "$_frag" || true
} || true
