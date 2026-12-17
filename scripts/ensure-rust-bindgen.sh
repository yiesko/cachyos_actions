#!/usr/bin/env bash
# Ensure a working Rust + bindgen toolchain IF the configured kernel
# actually needs it.
#
# VERIFIED FACT (Aug 2026): the per-variant `config` file CachyOS ships
# next to every PKGBUILD sets CONFIG_RUST=y. kbuild therefore needs
# rustc, cargo, bindgen and the Rust core sources on the deb/rpm build
# paths - the Arch/makepkg path doesn't need this script because the
# PKGBUILD's own makedepends pull them in.
#
# Strategy per distro family:
#   - Fedora: distro packages (dnf install rust cargo clang bindgen-cli)
#     - coherent, prebuilt, fast; falls back to rustup when the Fedora
#       sysroot lacks the core sources Kconfig requires.
#   - Debian/Ubuntu: rustup (stable) + `cargo install --locked bindgen-cli`
#     - apt's rustc/bindgen are too old for current kernels; rustup is
#       what the kernel docs themselves recommend for development builds.
#
# Usage: ensure-rust-bindgen.sh <srcdir>
set -euo pipefail

SRCDIR="${1:?usage: ensure-rust-bindgen.sh <srcdir>}"

if [[ ! -f "${SRCDIR}/.config" ]]; then
  echo "error: ${SRCDIR}/.config not found - run configure-kernel.sh first." >&2
  exit 1
fi
if ! grep -q '^CONFIG_RUST=y' "${SRCDIR}/.config"; then
  echo "CONFIG_RUST is not enabled - no Rust toolchain needed."
  exit 0
fi

echo "CONFIG_RUST=y detected - ensuring rustc/cargo/bindgen/core sources ..."

have() { command -v "$1" >/dev/null 2>&1; }

# Storm-proof fetch flags (same policy as fetch-cachyos-source.sh: CI
# bursts make rustup/crates.io hiccup) + generic retry runner so a
# transient failure doesn't kill a cell that already downloaded 250 MB.
FETCH_RETRY=(--retry 8 --retry-delay 10 --retry-max-time 300 --retry-all-errors)

retry_loop() { # retry_loop <tries> <desc> <cmd...>
  local tries="$1" desc="$2"
  shift 2
  local attempt=1
  while (( attempt <= tries )); do
    if "$@"; then return 0; fi
    if (( attempt < tries )); then
      echo "warning: $desc failed (attempt $attempt/$tries), retrying ..." >&2
      sleep $((attempt * 10))
    fi
    attempt=$((attempt + 1))
  done
  echo "error: $desc failed after $tries attempts." >&2
  return 1
}

# Persist a PATH entry for the CALLER too: `export` below dies with this
# script, so append to $GITHUB_PATH when running under Actions (observed
# bug: "Rust toolchain ready" printed, then `make` failed to find rustc).
persist_path() {
  local dir="$1"
  case ":${PATH}:" in
    *":${dir}:"*) : ;;
    *) export PATH="${dir}:${PATH}" ;;
  esac
  if [[ -n "${GITHUB_PATH:-}" ]]; then
    printf '%s\n' "$dir" >> "$GITHUB_PATH"
    echo "Persisted ${dir} to \$GITHUB_PATH for later steps."
  else
    echo "NOTE: export RUSTUP_HOME/CARGO path manually in the parent shell:" >&2
    echo "      export PATH=\"${dir}:\$PATH\"" >&2
  fi
}

if have dnf; then
  dnf install -y rust cargo clang bindgen-cli
  # Kconfig's rust_is_available.sh also requires the core library
  # sources in the rustc sysroot, which Fedora's system rustc does not
  # ship (no package provides them). Fall back to a rustup toolchain
  # for this user when the Fedora sysroot lacks them.
  if [[ ! -e "$(rustc --print sysroot)/lib/rustlib/src/rust/library/core/src/lib.rs" ]]; then
    if ! have rustup; then
      curl -fsSL "${FETCH_RETRY[@]}" https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
    fi
    persist_path "${HOME}/.cargo/bin"
    rustup component add rust-src
  fi
elif have apt-get; then
  if ! have rustc || ! have cargo; then
    curl -fsSL "${FETCH_RETRY[@]}" https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
    persist_path "${HOME}/.cargo/bin"
  fi
  if have rustup; then
    retry_loop 3 "rustup component add rust-src" rustup component add rust-src
  else
    echo "warning: rustup not found - cannot install rust-src component; hoping distro rustc ships it." >&2
  fi
  # bindgen must match what the kernel expects; a current release built
  # from crates.io is the safest bet against moving kernel requirements.
  if ! have bindgen; then
    retry_loop 3 "cargo install bindgen-cli" cargo install --locked bindgen-cli
    persist_path "${HOME}/.cargo/bin"
  fi
else
  cat >&2 <<'EOF'
error: CONFIG_RUST=y but this is neither a dnf nor apt system and no
Rust toolchain detection exists here. Install rustc, cargo, bindgen
and the rust core sources manually before building.
EOF
  exit 1
fi

# Fail now with a clear message instead of 40 minutes into the compile.
for tool in rustc cargo bindgen; do
  have "$tool" || { echo "error: '$tool' still missing after setup." >&2; exit 1; }
done

echo "Rust toolchain ready:"
rustc --version || true
bindgen --version || true

# Kernel-sanctioned check: verifies rustc/bindgen versions AND rust-src.
# Needs a resolved include/config/auto.conf; when called before the
# configure step (prepare-kernel-source.sh installs the toolchain
# first so olddefconfig can see it), defer the check to the post-
# configure call instead of failing on the missing generated file.
if [[ -f "${SRCDIR}/include/config/auto.conf" ]]; then
  if ! make -C "$SRCDIR" rustavailable; then
    echo "error: 'make rustavailable' failed - Rust toolchain unusable for this tree." >&2
    exit 1
  fi
  echo "make rustavailable: OK"
else
  echo "NOTE: include/config/auto.conf not generated yet - skipping 'make rustavailable' (checked after configure)."
fi
