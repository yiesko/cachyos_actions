#!/usr/bin/env bash
# Shared prepare chain for the kbuild (deb/rpm) build cells:
#   fetch signed tarball -> apply scheduler patches -> configure kernel
# -> make sure optional toolchains demanded by the config exist.
#
# Used by run-kbuild-build.sh and by the PR-time patch
# dry-run workflow. The Arch cell doesn't use this - makepkg resolves
# its own source=() array.
#
# Required env:
#   SRC_TAG        exact CachyOS/linux release tag (e.g. cachyos-7.2.0-1);
#                  empty = let fetch-cachyos-source.sh auto-resolve
#   PKGBUILD_DIR   upstream folder whose shipped base config we start from
#   SCHEDULER      _cpusched value (see config/variants.yml header)
#   ISA_NUM        1..4
#   WORKDIR        where the tarball lands / tree is extracted
# Optional env:
#   KCONFIG_MODE   generic|native|zen4 (default generic; custom `native`/`zen4`
#                  tunings use their authentic mode, see configure-kernel.sh)
set -euo pipefail

: "${PKGBUILD_DIR:?}"; : "${SCHEDULER:?}"; : "${ISA_NUM:?}"; : "${WORKDIR:?}"
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_FILE="${GITHUB_OUTPUT:-/dev/null}"

mkdir -p "$WORKDIR"
cd "$WORKDIR"

# Only reuse a present tree when it matches the requested SRC_TAG.
# A stale/corrupt tree from a failed run must never be silently reused:
# it makes patch/config failures non-reproducible across retries.
EXISTING="$(find . -maxdepth 1 -mindepth 1 -type d -name 'cachyos-*' -print -quit)"
if [[ -n "${SRC_TAG:-}" && -n "$EXISTING" && "$EXISTING" != "./${SRC_TAG}" && "$EXISTING" != "${SRC_TAG}" ]]; then
  echo "Existing tree ${EXISTING} does not match requested SRC_TAG=${SRC_TAG} - removing." >&2
  rm -rf "$EXISTING"
  EXISTING=""
fi
if [[ -z "$EXISTING" ]]; then
  FETCH_OUT="$(mktemp)"
  # shellcheck disable=SC2064
  trap "rm -f '$FETCH_OUT'" EXIT
  GITHUB_OUTPUT="$FETCH_OUT" bash "${SCRIPTS_DIR}/fetch-cachyos-source.sh" ${SRC_TAG:+"$SRC_TAG"}
  SRCDIR="$(sed -n 's/^srcdir=//p' "$FETCH_OUT" | head -n1)"
  trap - EXIT
  rm -f "$FETCH_OUT"
  if [[ -z "${SRCDIR:-}" ]]; then
    echo "error: fetch-cachyos-source.sh did not report srcdir." >&2
    exit 1
  fi
else
  SRCDIR="$EXISTING"
  echo "Source tree already present at ${SRCDIR} - skipping download."
fi

SRCDIR="${SRCDIR#./}"

# Derive major.minor for the kernel-patches series path.
# Handles stable (cachyos-7.2.0-1 -> 7.2) and RC (cachyos-7.2-rc7-1 -> 7.2).
BASE="${SRCDIR#cachyos-}"   # 7.2.0-1 / 7.2-rc7-1 / 6.18.42-1
BASE="${BASE%%-*}"           # 7.2.0 / 7.2 / 6.18.42
if [[ "$SRCDIR" == *"-rc"* ]]; then
  if [[ "$BASE" == *.*.* ]]; then
    MAJOR_MINOR="${BASE%.*}"
  else
    MAJOR_MINOR="$BASE"
  fi
else
  MAJOR_MINOR="${BASE%.*}"
fi
case "$MAJOR_MINOR" in
  [0-9]*.[0-9]*) : ;;
  *) echo "error: could not derive major.minor from '${SRCDIR}'." >&2; exit 1 ;;
esac
echo "series: ${MAJOR_MINOR} (from ${SRCDIR})"

# EXTRA_PATCHES: space-separated kernel-patches paths declared for this
# variant in config/variants.yml (mirrors its PKGBUILD source=() array).
# Patch rejections are hard failures: apply-patches.sh exits non-zero
# and the cell fails loudly instead of being marked skipped. (There is
# no drift-skip path any more - a half-patched tree must never build.)
set +e
# shellcheck disable=SC2086
bash "${SCRIPTS_DIR}/apply-patches.sh" "$SRCDIR" "$MAJOR_MINOR" ${EXTRA_PATCHES:-}
rc=$?
set -e
# NOTE: capture rc from the plain command: inside `if ! cmd; then`, $?
# is the status of `!` (always 0 on failure).
if (( rc != 0 )); then
  exit $rc
fi
# Rust toolchain must be in PATH before configure-kernel.sh runs
# olddefconfig: Kconfig probes for rustc/bindgen at config time and
# silently drops CONFIG_RUST (and dependents such as the Rust binder
# driver) when they are missing. Download the base config first so
# ensure-rust-bindgen.sh can see CONFIG_RUST=y and install it; the
# configure step below re-downloads the same file before toggling.
BASE_CONFIG_URL="https://raw.githubusercontent.com/CachyOS/linux-cachyos/master/${PKGBUILD_DIR}/config"
curl -fL --retry 3 --retry-delay 5 "$BASE_CONFIG_URL" -o "${SRCDIR}/.config"
BASE_RUST="$(grep -c '^CONFIG_RUST=y' "${SRCDIR}/.config" || true)"
BASE_BINDER_RUST="$(grep -c '^CONFIG_ANDROID_BINDER_IPC_RUST=y' "${SRCDIR}/.config" || true)"
bash "${SCRIPTS_DIR}/ensure-rust-bindgen.sh" "$SRCDIR"
[[ -d "$HOME/.cargo/bin" ]] && export PATH="$HOME/.cargo/bin:$PATH"

KCONFIG_MODE="${KCONFIG_MODE:-generic}" \
bash "${SCRIPTS_DIR}/configure-kernel.sh" "$SRCDIR" "$PKGBUILD_DIR" "$SCHEDULER" "$ISA_NUM"

# Fail loudly if olddefconfig silently dropped Rust symbols the base
# config asked for (toolchain missing at config time). Exempt the one
# deliberate case: old-series trees whose CONFIG_RUST depends on !LTO
# when DEBUG_INFO_BTF=y, where configure-kernel.sh disables Rust on
# LTO cells explicitly (RUST_LTO_CONFLICT note there) to keep
# BTF/sched-ext instead of losing the whole cell.
RUST_LTO_CONFLICT=0
if [[ "${USE_LTO:-none}" != "none" ]] \
   && grep -q 'PAHOLE_HAS_LANG_EXCLUDE && !LTO' "${SRCDIR}/init/Kconfig"; then
  RUST_LTO_CONFLICT=1
fi
if [[ "$BASE_RUST" != "0" && "$RUST_LTO_CONFLICT" != "1" ]] && ! grep -q '^CONFIG_RUST=y' "${SRCDIR}/.config"; then
  echo "error: base config requested CONFIG_RUST=y but it was dropped by olddefconfig - rustc/bindgen missing at config time (see ensure-rust-bindgen.sh)." >&2
  exit 1
fi
if [[ "$BASE_BINDER_RUST" != "0" && "$RUST_LTO_CONFLICT" != "1" ]] && ! grep -q '^CONFIG_ANDROID_BINDER_IPC_RUST=y' "${SRCDIR}/.config"; then
  echo "error: base config requested ANDROID_BINDER_IPC_RUST=y but it was dropped by olddefconfig - see CONFIG_RUST check above." >&2
  exit 1
fi

bash "${SCRIPTS_DIR}/ensure-rust-bindgen.sh" "$SRCDIR"

printf 'srcdir=%s\nmajor_minor=%s\n' "$SRCDIR" "$MAJOR_MINOR" >> "$OUT_FILE"
