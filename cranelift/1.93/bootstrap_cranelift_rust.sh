#!/usr/bin/env bash
# Bootstrap rust w/ a cranelift-only librustc_driver (no libLLVM
# DT_NEEDED), against the rust X.Y.Z source.
#
# Pieces of magic, all hard-won from the spike documented in
# cranelift_plan.md (kept out-of-tree, ralph-loop scratch):
#
#   1. source patches, applied from cranelift/1.93/patches/ via
#      `git apply` right after clone (standalone files, not inline sed):
#        0001 -- lower aarch64 max_atomic_width 128 -> 64. cranelift's
#                aarch64 backend lacks 128bit atomics; core won't
#                compile otherwise.
#        0002 -- are_upstream_rust_objects_already_included -> false, so
#                a requested `-C lto` doesn't make rustc drop the std
#                rlibs from the link (cranelift can't LTO -- cg_clif
#                warns and we make it harmless instead of a link error).
#
#   2. set CG_CLIF_FORCE_GNU_AS=1 when compiling cranelift itself,
#      so the cranelift backend uses the system `as` binary for
#      global_asm! / asm! instead of shelling out to an LLVM-backed
#      rustc (which doesn't exist in our cranelift-only config).
#
#   3. build `--stage 1`, not `--stage 2`. stage1 rustc is compiled
#      BY stage0 (the upstream rust 1.X tarball, which has LLVM),
#      so stage1's librustc_driver is small + optimised. but stage1
#      itself has codegen-backends = ["cranelift"] so the shipped
#      rustc has no libLLVM linkage. stage2 would be cranelift-
#      compiled and ~3x larger -- avoid.
#
# Plus size-opts in config.toml (sweet spot found 2026-05-26):
#   - lto = "fat"
#   - codegen-units = 1
#   - strip = true
# brings librustc_driver from 82 MB stripped to 63 MB stripped
# without breaking correctness (smoke + 4448 cg_clif tests pass).
#
# Standalone artifact -- intended to be invoked manually or by CI
# (.github/workflows/cranelift-build.yaml) on a beefy machine
# (~30 GB free disk, ~10 minutes wall clock on 12-core aarch64).
# The output tarballs land in <work-dir>/rust/build/dist/.
#
# Usage:
#   ./cranelift/1.93/bootstrap_cranelift_rust.sh [<work-dir>]
#
# Env overrides:
#   RUST_TAG=1.93.0   rust release tag to bootstrap (default 1.93.0)
#
# If <work-dir> is omitted, defaults to /tmp/rust-cranelift-bootstrap.
# spellchecker: ignore rustc cranelift LLVM

set -euo pipefail

RUST_TAG=${RUST_TAG:-1.93.0}
WORK=${1:-/tmp/rust-cranelift-bootstrap}

# Resolve the patches dir next to this script (before any cd). Patches
# are applied to the rust source tree right after clone -- see below.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PATCHES="$SCRIPT_DIR/patches"

case "$(uname -m)" in
    x86_64)  HOST_TRIPLE=x86_64-unknown-linux-gnu ;;
    aarch64) HOST_TRIPLE=aarch64-unknown-linux-gnu ;;
    *) echo "unsupported host arch: $(uname -m)" >&2; exit 1 ;;
esac

echo "[bootstrap] cloning rust@${RUST_TAG} into ${WORK}"
mkdir -p "$WORK"
cd "$WORK"
if [ ! -d rust ]; then
    # depth 2 (not 1) so bootstrap's git rev-parse HEAD^1 works
    # -- config.rs:1784 unwraps that call on every build, and
    # --depth 1 would leave HEAD with no parent.
    # No --recurse-submodules -- x.py lazily inits only the
    # submodules it actually needs. avoids cloning ~6 doc repos,
    # cargo, enzyme, rustc-perf, the gcc backend, and (with
    # download-ci-llvm = true) src/llvm-project. saves several
    # minutes of CI clone time.
    git clone --depth 2 --branch "$RUST_TAG" \
        https://github.com/rust-lang/rust.git

    # Apply our patches right after a fresh clone (once -- re-runs that
    # reuse an existing tree skip both clone and patching). Kept as
    # standalone files under cranelift/1.93/patches/ rather than inline
    # sed so they're reviewable and version-controlled:
    #   0001 -- lower aarch64 max_atomic_width 128 -> 64. cranelift's
    #           aarch64 backend lacks 128bit atomics, so core won't
    #           compile otherwise. harmless on x86_64 -- it only edits the
    #           aarch64 target spec, which this build doesn't compile.
    #   0002 -- are_upstream_rust_objects_already_included -> false, so a
    #           requested `-C lto` doesn't make rustc drop the std rlibs
    #           from the final link (cranelift can't LTO; cg_clif already
    #           warns "LTO is not supported"). without this, lto=true
    #           projects fail to link with undefined std symbols.
    ( cd rust
      for p in "$PATCHES"/*.patch; do
          echo "[bootstrap] git apply $p"
          git apply "$p"
      done )
fi
cd rust

echo "[bootstrap] writing config.toml (cranelift-only, no LLVM, target=$HOST_TRIPLE)"
cat > config.toml <<CONFIG
change-id = "ignore"
profile = "dist"

[llvm]
# pull precompiled LLVM from rust-lang's CI. rustc_llvm crate has
# FFI bindings that need libLLVM at compile time of stage1, even
# though our stage1 codegen-backends below excludes llvm so the
# shipped librustc_driver does not link libLLVM. downloading saves
# ~30 minutes vs compiling from source. correctness unchanged --
# the readelf gate later still confirms no libLLVM in DT_NEEDED.
download-ci-llvm = true

[build]
# Native arch only -- cross targets need their own gcc toolchains
# installed (e.g. x86_64-linux-gnu-gcc on arm64 host), which the
# bootstrap sanity-check enforces. CI matrix builds each arch
# natively so we never need cross from this script.
target = ["$HOST_TRIPLE"]
docs = false
extended = false
tools = []

[rust]
# THE key flag -- drops LLVM as a codegen backend from the shipped
# rustc. librustc_driver will not DT_NEEDED libLLVM.
#
# channel stays default (stable). channel = "dev" would let
# x.py dist produce a cranelift tarball (it's gated behind
# unstable_features() in dist.rs:1600), but dev also enables
# nightly-only paths in compiler-builtins that emit `asm! sym`
# operands -- which cranelift cannot lower. so we keep stable
# here and package the cranelift .so manually after bootstrap
# (see the `Add cranelift codegen tarball` step in
# cranelift-build.yaml).
codegen-backends = ["cranelift"]
# Don't build or ship rust-lld. On x86_64-unknown-linux-gnu rustc otherwise
# defaults to link-self-contained=+linker, i.e. it links with the bundled
# rust-lld -- which is an LLVM program (DT_NEEDED libLLVM) and the only
# thing forcing libLLVM into the shipped toolchain. with lld = false there
# is no bundled linker, the linker default falls back to the external cc/ld
# path, and this becomes a genuine bring-your-own-linker toolchain (the rock
# supplies wild; standalone users supply a system cc/ld).
lld = false
debug = false
debug-assertions = false
incremental = false
# size opts (sweet spot found 2026-05-26): fat LTO + 1 CGU + strip
# shrinks librustc_driver from 82 MB stripped to 63 MB stripped.
# default opt-level=3 stays -- opt-level=s + panic=abort were
# tried and either regressed sizes or had no effect.
lto = "fat"
codegen-units = 1
strip = true
CONFIG

# Patch (2): tell cranelift to use the system `as` (binutils) for
# global_asm! / asm! instead of forking rustc-w/-llvm. baked in at
# cranelift compile time via option_env!.
export CG_CLIF_FORCE_GNU_AS=1

# Patch (3): stage 1 not stage 2. stage1 librustc_driver is
# LLVM-compiled (stage0 has LLVM) and small (~63 MB stripped with
# size-opts); stage2 would be cranelift-compiled (~230 MB) and
# offset the libLLVM savings.
echo "[bootstrap] running ./x.py dist --stage 1 (CG_CLIF_FORCE_GNU_AS=1)"
./x.py dist --stage 1 rustc rust-std rustc_codegen_cranelift

# Sanity: the build produced a stage1 librustc_driver (the strip + tarball
# gate below need a successful build). The real libLLVM-linkage gate runs
# on the dist tarball contents, not the build tree -- what ships is all
# that matters, and stage1 also holds non-shipped host bits.
driver=$(find build -path '*/stage1/lib/librustc_driver-*.so' | head -n1)
test -n "$driver" || { echo "[bootstrap] FAIL: no librustc_driver.so produced" >&2; exit 1; }
ls -la "$driver"

# Slim the rustc tarball. libLLVM.so (~155 MB) is staged by download-ci-llvm
# for rustc_llvm's build-time FFI and bundled into the rustc component even
# though nothing in a cranelift-only build links it. (rust-lld, the other
# libLLVM-linking artefact, is no longer built -- see lld = false above.)
# Strip the file + its rust-installer manifest line so neither the release
# nor the rock carries it, and the strict no-libLLVM-linkage gate below
# stays green.
echo "[bootstrap] stripping libLLVM from rustc dist tarball"
rustc_tar="build/dist/rustc-${RUST_TAG}-${HOST_TRIPLE}.tar.xz"
test -f "$rustc_tar" || { echo "[bootstrap] FAIL: $rustc_tar not found" >&2; exit 1; }
strip_dir=$(mktemp -d)
tar -xJf "$rustc_tar" -C "$strip_dir"
top="$strip_dir/rustc-${RUST_TAG}-${HOST_TRIPLE}"
found=0
while IFS= read -r f; do
    found=1
    sub=${f#"$top"/}      # <component>/<rel> (e.g. rustc/lib/libLLVM-...so)
    comp=${sub%%/*}       # rust-installer component dir
    rel=${sub#*/}         # path under it, as listed in <comp>/manifest.in
    # rust-installer keeps the file list at <component>/manifest.in, one
    # `file:<rel>` line per file. drop the file AND its manifest line, or
    # install.sh later fails copying a file the manifest still references.
    man="$top/${comp}/manifest.in"
    test -f "$man" || { echo "[bootstrap] FAIL: manifest not found: $man" >&2; exit 1; }
    grep -qxF "file:${rel}" "$man" || { echo "[bootstrap] FAIL: no manifest line for $rel" >&2; exit 1; }
    rm -f "$f"
    sed -i "\|^file:${rel}\$|d" "$man"
    echo "[bootstrap]   dropped ${comp}: ${rel}"
done < <(find "$top" -path '*/lib/libLLVM*')
if [ "$found" -eq 0 ]; then
    echo "[bootstrap] NOTE: no libLLVM in rustc tarball -- nothing to strip"
else
    rm -f "$rustc_tar"
    tar -cJf "$rustc_tar" -C "$strip_dir" "rustc-${RUST_TAG}-${HOST_TRIPLE}"
    echo "[bootstrap] repacked $rustc_tar ($(du -h "$rustc_tar" | cut -f1))"
fi
rm -rf "$strip_dir"

# Gate: nothing the dist tarballs actually ship may link libLLVM. Scan the
# extracted tarball contents -- the packaged payload is all that matters
# (covers rustc + rust-std here; the cranelift backend .so is packaged and
# gated downstream in cranelift-build.yaml / the rock). Catches a libLLVM
# dep creeping into rustc, libstd, etc -- not just librustc_driver.
echo "[bootstrap] verifying no ELF in the dist tarballs links libLLVM"
gate_dir=$(mktemp -d)
for t in build/dist/*.tar.xz; do
    tar -xJf "$t" -C "$gate_dir"
done
bad=$(find "$gate_dir" -type f \( -name '*.so' -o -name '*.so.*' -o -perm -u+x \) \
    -exec sh -c 'readelf -dW "$1" 2>/dev/null | grep -qi "NEEDED.*libLLVM" && echo "$1"' _ {} \;)
if [ -n "$bad" ]; then
    echo "[bootstrap] FAIL: libLLVM in DT_NEEDED of packaged object(s):" >&2
    echo "$bad" | sed "s|^$gate_dir/||" >&2
    exit 1
fi
rm -rf "$gate_dir"
echo "[bootstrap] OK: no dist-tarball ELF object links libLLVM"

echo "[bootstrap] tarballs ready in build/dist/:"
ls -la build/dist/*.tar.xz
