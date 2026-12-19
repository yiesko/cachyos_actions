# CachyOS kernel builds for GitHub Actions

[![Weekly build](https://github.com/yiesko/cachyos_actions/actions/workflows/weekly-build.yml/badge.svg)](https://github.com/yiesko/cachyos_actions/actions/workflows/weekly-build.yml)
[![Validate](https://github.com/yiesko/cachyos_actions/actions/workflows/validate-patches.yml/badge.svg)](https://github.com/yiesko/cachyos_actions/actions/workflows/validate-patches.yml)
[![Latest release](https://img.shields.io/github/v/release/yiesko/cachyos_actions?display_name=tag&label=release)](https://github.com/yiesko/cachyos_actions/releases)

Weekly, automated builds of [CachyOS-flavoured Linux kernels](https://github.com/CachyOS/linux-cachyos)
for every x86-64 microarchitecture level (v1/v2/v3/v4), packaged for
**Arch**, **Debian/Ubuntu** and **Fedora**, and published as installable
GitHub Releases.

## What this is

- **A build pipeline, not a kernel fork.** Nothing is vendored here: every
  run downloads CachyOS sources, patches and configs and rebuilds them.
  This repository owns only the build matrix and its glue scripts.
- **Built for people outside Arch.** Fedora (RPM), Debian/Ubuntu (.deb),
  older CPUs (a real x86-64-v2 tier that upstream does not ship), or
  simply unattended, reproducible weekly rebuilds.
- **What a release contains:** `kernel` plus `devel`/`headers` (RPM),
  `linux-image` plus `linux-headers` (.deb), and Arch `pkg.tar.zst`
  packages, with `SHA256SUMS`, `MD5SUMS` and a per-cell build report.

## What this is not

- Not affiliated with or supported by CachyOS. The kernels are
  **unsigned** and come with no warranty - see [Secure Boot](#secure-boot-sign-it-yourself).
- Not a replacement for the [official CachyOS Kernel Manager](https://github.com/CachyOS/wiki/blob/next/src/content/docs/features/kernel_manager.mdx)
  (interactive, Arch-only) or the [CachyOS COPR](https://github.com/CachyOS/copr-linux-cachyos)
  (Fedora, x86-64-v3 and up). This project adds unattended weekly
  rebuilds, v1/v2 tiers, Debian packages and per-variant upstream
  tracking on top of what they already do.

## What a run produces

```text
CachyOS source -> variant definition -> patch validation -> kernel config
    -> kernel build (40 Arch + 120 kbuild cells, incl. ThinLTO/Full extras)
    -> RPM / DEB / Arch packages
    -> checksums + per-cell report in a stable GitHub Release
```

Just want a kernel? Pick your ISA below, grab the files from the
[latest release](https://github.com/yiesko/cachyos_actions/releases/latest),
verify, install. Prefer the terminal? `contrib/fetch-kernel.sh` downloads
and verifies for you (no `gh` login needed).

## Variants and ISA levels

### 1. Pick your ISA level

```sh
/lib64/ld-linux-x86-64.so.2 --help | grep supported
```

Lines ending in `(supported, searched)` show what your CPU can run. When in
doubt choose **v3** (any CPU from about 2013 on). **v2** exists because
older hardware deserves the CachyOS patches too - CachyOS itself publishes
no v2 tier; building it is one of the reasons this project exists.

### 2. Pick a variant

Ten flavours are enabled (the upstream `linux-cachyos-eac` folder is deliberately not built - it requires an EAC-trusted signing key this pipeline cannot provide):

| Variant | Scheduler | Base series | Notes |
|---|---|---|---|
| `cachyos` | BORE | main | flagship |
| `cachyos-bore` | BORE | main | classic gaming/latency pick |
| `cachyos-eevdf` | EEVDF | main | explicitly named plain build |
| `cachyos-bmq` | BMQ | main | Project C scheduler; no sched-ext |
| `cachyos-rt-bore` | BORE + PREEMPT_RT | main | low-latency/real-time |
| `cachyos-lts` | BORE | **LTS (6.18.x)** | long-term series |
| `cachyos-hardened` | BORE + hardening patches | resolved live | security-focused |
| `cachyos-server` | EEVDF, lazy preemption | main | `CONFIG_CACHY` off, 300 Hz tick, madvise THP, like upstream |
| `cachyos-deckify` | BORE | main | Steam Deck / handheld patches included |
| `cachyos-rc` | BORE | current `-rcN` cycle | churns weekly by design |

Every variant is reproduced against **its own source series tag**, resolved
live from that folder's PKGBUILD - not from the flagship's. lts and rc, for
example, track entirely different series. Patch lists are declared per
variant in `config/variants.yml`, mirroring what each upstream PKGBUILD's
`source=()` array actually adds for its default scheduler.

That yields 40 Arch cells and 120 kbuild cells per run (10 variants x 4
ISA levels, plus 80 ThinLTO/Full extra kbuild cells - every variant gets
both Clang flavours), about **160 builds per run**. The matrix is sized for
a public repository's unlimited Linux minutes. Cron runs Monday and
Thursday; runs without upstream changes are skipped by the freshness gate
(no empty release is created).

## Installing

Verify first: every asset is covered by `SHA256SUMS` (and `MD5SUMS`). When
the repository has GPG signing configured there are also signed RPMs and a
`RPM-GPG-KEY-cachyos-ci.asc` public key.

```sh
sha256sum -c SHA256SUMS --ignore-missing
# Covers the whole release: a missing file was simply not downloaded.
```

**Fedora**

```sh
sudo dnf install ./kernel-*v3*.rpm   # kernel + devel + headers for your ISA
# SELinux only, needed once so modules can load:
sudo setsebool -P domain_kernel_load_modules on
```

**Debian / Ubuntu**

```sh
sudo dpkg -i ./linux-image-*.deb ./linux-headers-*.deb
```

**Arch**

```sh
sudo pacman -U ./linux-cachyos-*.pkg.tar.zst
```

Then reboot, keeping your stock kernel as a fallback boot entry.

The debug-symbols `.deb` (`linux-image-...-dbg`) is not published: it only
duplicates `vmlinux` debug info and is about 1.5 GB per cell.

### Verifying a release

Every release ships a `provenance.json` manifest next to the packages - the
machine-readable backing for every claim in the release notes:

| Claim in the notes | Where to check it |
|---|---|
| Variant / scheduler / base tag | `variants.<id>.src_tag` plus per-cell `pkgbuild_dir`, `scheduler` |
| Exact upstream commits | `variants.<id>.linux_commit` (`CachyOS/linux` tag), `.pkgbuild_sha` (`linux-cachyos` PKGBUILD), `.patches_sha` (`kernel-patches` series) |
| "GPG-verified" source | per-cell `source`: tarball URL, `tarball_sha256`, `gpg_verify` outcome. Keys are CachyOS's published ones from the PKGBUILD `validpgpkeys`: `E18447AC...B63C4` (Eric Naim), `E8B9AA39...654FE` and `FA8F4EED...BCA90F` (Peter Jung). Verification is strict - a failure aborts the cell |
| Patches applied | per-cell `patches[]`: exact `kernel-patches` path, SHA256 and result (patches are served over TLS, not GPG-signed upstream) |
| Kernel config | per-cell `config`: base and final `.config` SHA256, `kernelrelease` and toggles |
| Toolchain and runner | per-cell `toolchain` (gcc/clang/rustc/bindgen), `runner`, `built_at_utc` |
| Which file came from which cell | per-cell `artifacts[]` plus top-level `artifacts[]` (name, SHA256, size) |
| Build outcome per cell | `statuses` (`ok` / `fail:<step>`) and `cells[]` detail |

Honest limits, also stated in each release: Arch cells build via
`makepkg --skippgpcheck`, so the GPG tarball guarantee covers the kbuild
(`.deb`/`.rpm`) path; kernels ship **unsigned** (self-sign for Secure
Boot); `SHA256SUMS` proves integrity only as far as you trust the release
publication itself.

## Secure Boot: sign it yourself

These kernels are **unsupported and unsigned**. With Secure Boot enabled
the kernel will not start unless *you* sign it and enroll your own key
(mokutil, sbctl or pesign - your choice; this project deliberately stays
out of that).

`contrib/sign-kernel-mok.sh` is a worked example from a real Fedora +
Secure Boot + TPM2 (PCR 7) + LUKS setup: it generates a MOK (once), signs
the installed `vmlinuz` (`sbsign`) and every module (`sign-file`, handling
`.ko.zst`/`.xz`/plain), runs `depmod`, and can audit (`--check`) or request
enrollment (`--enroll`, confirmed in MOK Manager on the next boot). It
also detects your CPU's x86-64 level and refuses a kernel built above it.
Fedora-focused; other distros are welcome to adapt it.

```sh
sudo bash contrib/sign-kernel-mok.sh --enroll 7.3.9-cachyos-bore-v2
sudo systemctl reboot   # enroll the MOK in the blue screen
```

It does not re-enroll TPM2-sealed LUKS for you. Enrolling a MOK appends to
`MokList`, which is measured into **PCR 7**, so a LUKS token sealed to PCR 7
stops matching and the next boot asks for your passphrase. This happens
once per MOK enrollment, not per kernel. Record `tpm2_pcrread` before and
after, then re-enroll with the **same bank** your existing token uses
(`systemd-cryptenroll --tpm2-pcrs=7:sha1` on our systemd 257/SHA1 setup;
newer versions default to SHA256). Always keep a passphrase slot as the
recovery path.

## Updating

Releases land as stable `weekly-N` tags (Monday and Thursday; changeless
runs publish nothing). MOK enrollment and TPM2 sealing are one-time - per
new version you only fetch, install and sign again:

```sh
bash contrib/fetch-kernel.sh cachyos-bore          # verified, right ISA
cd cachyos-cachyos-bore-v2/
sudo dnf install ./kernel-<ver>_...rpm              # kernel only: -devel/-headers replace stock ones
KVER=$(ls /lib/modules | grep cachyos | sort -V | tail -1); echo "$KVER"
sudo bash /path/to/repo/contrib/sign-kernel-mok.sh "$KVER"
sudo systemctl reboot   # pick it in GRUB; keep a stock entry as fallback
```

`contrib/fetch-kernel.sh` uses only the public GitHub API and `curl`. It
autodetects your distro's format (`rpm`/`deb`/`arch`) and your CPU's x86-64
level, verifies SHA256 and MD5, and refuses an ISA above what your CPU can
execute:

```sh
bash contrib/fetch-kernel.sh cachyos-bore          # auto ISA + format
bash contrib/fetch-kernel.sh --format deb cachyos-eevdf v3
bash contrib/fetch-kernel.sh --list cachyos-lts v4  # only print URLs
```

## How the pipeline works

```text
generate-matrix      reads config/*.yml, resolves the live CachyOS kernel version
    |
    +-> build-arch    archlinux container | makepkg | CachyOS's own PKGBUILD
    +-> build-kbuild  ubuntu host | one compile | bindeb-pkg + binrpm-pkg
    |
    +-> release       checksums + optional GPG signing
                      optional DNF repo on GitHub Pages (experimental)
validate-patches.yml  PR gate: shellcheck + per-variant patch dry-runs, no compiling
```

- One matrix cell per enabled variant x ISA level; all packaging jobs share
  the same matrix, so every distro gets identical sources.
- The freshness gate runs first: resolved source tags are compared with
  `versions.json` from the latest stable release, so unchanged weeks skip
  the builds entirely.
- Source tarballs are fetched by release tag (for example
  `cachyos-7.3.9-1`) and **GPG-verified** against CachyOS's published keys;
  a failure aborts the cell.
- The kbuild path replicates the upstream `prepare()` toggles
  (scheduler, ISA via `_processor_opt=generic_vN`, HZ, preemption,
  hugepages, panic QR screen, IMA, LSM order) and builds with
  `INSTALL_MOD_STRIP=1` so module debug info stays out of the packages.
- The Arch path runs the upstream PKGBUILD through makepkg with the same
  scheduler selection as the matrix, padding its static `b2sums` array
  with `SKIP` entries when a forced option adds sources. It builds at the
  PKGBUILD's own LTO default, because makepkg's checksum array pins the
  source set.
- The Rust toolchain cache is refreshed monthly, and
  `configure-kernel.sh` fails loudly if a base config's
  `CONFIG_RUST`/`CONFIG_ANDROID_BINDER_IPC_RUST` would be silently
  dropped.
- Patches are pinned to the resolved `kernel-patches` commit whenever the
  matrix provides one, and a patch rejection is a hard failure, not a
  skipped cell.
- AutoFDO and Propeller cannot be replicated in CI: they need perf
  profiles collected from real workloads on upstream infrastructure.

## Running it yourself

Dispatch `.github/workflows/weekly-build.yml` manually, or let the
Monday/Thursday cron do it:

| Input | Meaning |
|---|---|
| `variants` | comma-separated ids (blank = all enabled), e.g. `cachyos-bore` |
| `isa_levels` | comma-separated levels, e.g. `v2,v3` (blank = all) |
| `build_lto` | Clang ThinLTO for ALL kbuild cells (slower, memory-hungry; legacy whole-run mode) |
| `lto_variants` | variants gaining extra ThinLTO+Full kbuild cells (default: every variant; Arch excluded - makepkg pins LTO per PKGBUILD) |
| `builder_suffix` | builder tag in `uname -r` (default `-yieskow`; blank = none; kbuild only, Arch ignores) |
| `publish_repo` | publish RPMs as a browsable DNF repo on GitHub Pages |
| `force_rebuild` | bypass the freshness gate |

The freshness gate compares every enabled variant's live source tag with
`versions.json` from the latest stable release before burning hours of
build time. No upstream movement means build and release jobs skip with a
`SKIP` note, and no empty release is created. Any moved variant, a new
one, or a missing manifest rebuilds the full matrix - fail open by design.

Cost facts: the repository must be public for the full matrix. Private
repositories get only a few thousand free Actions minutes per month and a
single kernel compile takes 60-120+ minutes. Per-job timeouts (350 min)
stay under GitHub's 6-hour cap. After a change, smoke-test one cell first
(`variants=cachyos-bore`, `isa_levels=v3`).

### Custom single build (manual tuning)

Dispatch `.github/workflows/custom-kernel.yml` for one kernel with your
exact CPU tuning - for example a CachyOS `.rpm` at x86-64-v2 with ThinLTO
tuned for `ivybridge`:

| Input | Meaning |
|---|---|
| `variant` | id from `config/variants.yml`, e.g. `cachyos-bore` |
| `base_isa` | `v1..v4` Kconfig base (must equal the tuning's floor) |
| `cpu_tuning` | id from `config/cpu-tunings.yml`, e.g. `ivybridge`, `haswell`, `zen3` |
| `lto` | `none` (GCC), `thin`, `thin-dist` or `full` (Clang+LLVM) |
| `use_kcfi` | enable kernel CFI (needs a Clang LTO mode; off by default like upstream) |
| `pkg_format` | `all`, `deb` or `rpm` (one compile serves both) |
| `src_tag` | blank = resolve live per variant, or pin e.g. `cachyos-7.3.9-1` |
| `builder_suffix` | lowercase tag in `uname -r` (default `-yieskow`) |
| `native_ack` | required `yes` for `cpu_tuning=native` (host-dependent build) |
| `publish_release` | create a `custom-...` Release with checksums (marked prerelease, never "latest") |

Example: `v2-ivybridge` produces `uname -r` ending in
`7.3.9-cachyos-bore-v2-ivybridge-thin-yieskow`. Custom builds are
kbuild-only (`.deb`/`.rpm`): arbitrary tunings have no makepkg
`_processor_opt` equivalent, so there is no Arch cell. Kconfig stays
generic at `base_isa` (except `native` -> `X86_NATIVE_CPU` and
`zen4` -> `MZEN4`); the tuning itself is `-march=`. New CPUs are added by
appending to `config/cpu-tunings.yml` (see its header) - no workflow
changes needed.

## Requirements and toolchain

- Runners: `ubuntu-latest` (26.04), `ubuntu-24.04` for the kbuild jobs,
  and the `archlinux:base-devel` container for makepkg cells.
- Compilers: GCC >= 11 or Clang >= 12 for the v4 target; ThinLTO cells
  add clang/lld/llvm. The Arch container bootstraps the CachyOS keyring
  and the patched `pahole` from the CachyOS binary repo (best effort; the
  LTO-default PKGBUILDs require it).
- Python 3.x with PyYAML pinned in every workflow; Rust stable plus
  bindgen for `CONFIG_RUST`.
- Lint gate: shellcheck, `bash -n`, `py_compile`.
- GitHub Actions versions float on majors and are kept current by
  Dependabot (weekly).

## Repository layout

```text
.github/workflows/   weekly-build, custom-kernel, validate-patches (+ dependabot)
config/              variants.yml, isa-levels.yml, cpu-tunings.yml - the matrix
scripts/             the pipeline: matrix, fetch, patches, configure, package
contrib/             standalone user tools: fetch-kernel, sign-kernel-mok
```

## Design notes

Checked against CachyOS's live repositories, documentation and APIs:

- CachyOS publishes prebuilt tiers for generic x86-64 (kernels only),
  x86-64-v3, x86-64-v4 and znver4. There is no official v2 tier anywhere;
  v2 here is real, buildable, and produced by this kind of CI.
- The `GENERIC_CPU`/`X86_64_VERSION` Kconfig knobs come from CachyOS's own
  patch, not mainline (mainline only has `CONFIG_X86_NATIVE_CPU`). They
  work here because the sources are CachyOS's.
- Upstream's scheduler-patch application is per-PKGBUILD, not global: the
  flagship and lts apply no BORE patch for their `cachyos` default (their
  shipped kernels are plain EEVDF, and their own `-e SCHED_BORE` is a
  silent no-op there), while bore, rt-bore, hardened and deckify do. This
  pipeline declares each variant's patch list individually instead of
  assuming one mapping.
- Variants can track different kernel series (lts on 6.18.x, rc on the
  current `-rcN` cycle), so source tags are resolved per variant from each
  PKGBUILD (`_major`/`_minor`/`_tagrel`, plus `_rcver` for RC tags).
- CachyOS ships no official `.deb` at all; the Debian path uses kbuild's
  native `bindeb-pkg` from the same patched source tree.
- Their shipped config sets `CONFIG_RUST=y`, so builds provision
  rustc/bindgen automatically (distro packages on Fedora, rustup on
  Ubuntu).
- On Fedora, the maintained [COPR](https://github.com/CachyOS/copr-linux-cachyos)
  is the more polished option (x86-64-v3 floor, v2 for lts/server). Both
  build the same CachyOS sources and configs, so kernel features travel
  together (BORE, sched-ext, Cachy Sauce, ZSTD patchset, BFQ, BBRv3,
  Clear Linux picks, NTSync and more). The differences are packaging
  choices: this project adds v1/v2 tiers, Debian output and Full LTO
  builds, while the COPR bundles userland addons (cachyos-settings,
  scx-scheds, ananicy-cpp) and the out-of-tree `v4l2loopback` module -
  none of that ships here.

## Known limitations

- No APT or pacman repository hosting yet; artifacts are Release assets
  for manual installs. The DNF repository on GitHub Pages is experimental
  and Pages is not enabled.
- Kernels and modules are unsigned by design; Secure Boot users must
  self-sign.
- ThinLTO/Full cells may run out of memory on constrained runners; ccache
  hit rates drop for LTO builds. Full LTO links single-threaded and is
  slower and hungrier than Thin for marginal gains.
- The `cachyos-rc` series is inherently volatile: when upstream rebases
  onto the next `-rc1`, a weekly run may fail until matching patches land.

## Extending

Enable a disabled variant or point a new one at any folder in
[CachyOS/linux-cachyos](https://github.com/CachyOS/linux-cachyos) by
editing `config/variants.yml` - no workflow changes. ISA levels live in
`config/isa-levels.yml` and CPU tunings in `config/cpu-tunings.yml`.

## License

Pipeline scripts and workflows: MIT-style, no warranty. Everything they
fetch and build remains GPL-2.0-only (Linux) plus whatever each CachyOS
patch series carries. This repository redistributes none of it.
