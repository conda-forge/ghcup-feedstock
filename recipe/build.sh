#!/usr/bin/env bash
set -euxo pipefail

export CABAL_DIR="$SRC_DIR/.cabal"

# ghc 9.6.7 osx-arm64 shipped unlit linked to a stale ghc-9.2.8 libiconv_compat path;
# no-op on ghc builds without the stale path (the awk match guards the rewrite)
if [[ "$(uname)" == "Darwin" ]]; then
  for u in "$BUILD_PREFIX"/lib/ghc-*/lib/bin/unlit "$BUILD_PREFIX"/lib/ghc-*/bin/unlit-ghc-*; do
    [[ -f "$u" ]] || continue
    old=$(otool -L "$u" | awk '/ghc-9\.2\.8\/lib\/libiconv_compat\.dylib/{print $1}')
    if [[ -n "$old" ]]; then
      install_name_tool -change "$old" "@rpath/ghc-9.6.7/lib/libiconv_compat.dylib" "$u"
      codesign -f -s - "$u" || true
    fi
  done
fi

if [[ "${target_platform:-}" == win-* ]]; then
  # rattler-build sets USERPROFILE to the work dir; getAppUserDataDirectory fails unless these exist
  mkdir -p "$USERPROFILE/AppData/Roaming" "$USERPROFILE/AppData/Local"
  export APPDATA="$USERPROFILE/AppData/Roaming"
  export LOCALAPPDATA="$USERPROFILE/AppData/Local"
fi

cabal update hackage.haskell.org,2026-12-18T00:00:00Z

cd "$SRC_DIR"

# The Hackage sdist ships no cabal.project; recreate upstream's release configuration.
cat > cabal.project <<'EOF'
packages: .

-- upstream release flags: curses-free TUI on, tar-based unpacking off
package ghcup
  flags: +tui -tar

-- keep key order stable, as upstream does
package aeson
  flags: +ordered-keymap

-- avoid the simdutf C++ dependency
package text
  flags: -simdutf

-- drop http support and network tests from dhall
package dhall
  flags: -with-http -network-tests

-- avoid the brotli C library dependency
package http-io-streams
  flags: -brotli

-- splitmix >= 0.1.2 needs getentropy, missing from the glibc 2.17 sysroot (same as cabal-feedstock)
constraints: splitmix <0.1.2
EOF

extra_ghc_opts=()
inst_dir="$PREFIX/bin"
inc_dir="$PREFIX/include"
lib_dir="$PREFIX/lib"
if [[ "${target_platform:-}" == win-* ]]; then
  inst_dir="$LIBRARY_BIN"
  inc_dir="$LIBRARY_INC"
  lib_dir="$LIBRARY_LIB"
  # no system zlib for the mingw ghc; build the bundled C zlib
  printf 'package zlib\n  flags: +bundled-c-zlib\n' >> cabal.project
  # conda libs live under Library/; pkgconf under m2-bash wants a mixed (C:/...) path
  export PKG_CONFIG_PATH="$(cygpath -m "$LIBRARY_PREFIX/lib/pkgconfig")${PKG_CONFIG_PATH:+;$PKG_CONFIG_PATH}"
  # ghc's windres wrapper mangles the manifest path; deps and build-tools (alex, happy) need the flag too
  printf 'package *\n  ghc-options: -fno-embed-manifest\n' >> cabal.project
  # autoconf eval under msys eats backslashes in native paths
  for v in CC CXX CPP LD AR NM RANLIB; do
    if [[ -n "${!v:-}" && "${!v}" != *" "* ]]; then
      export "$v=$(cygpath -m "${!v}")"
    fi
  done
  # cabal hands ghc's backslash gcc path to configure, whose msys eval eats the backslashes
  win_gcc="$(cygpath -m "$(command -v x86_64-w64-mingw32-gcc)")"
  extra_ghc_opts+=(--with-gcc="$win_gcc")
else
  export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  extra_ghc_opts+=(--ghc-options="-optl-Wl,-rpath,$PREFIX/lib")
  if [[ "$(uname)" == "Darwin" ]]; then
    # hsc2hs helper executables load host dylibs at build time
    export DYLD_FALLBACK_LIBRARY_PATH="$PREFIX/lib${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"
  fi
fi

# all platforms link conda-forge liblzma/libarchive via pkg-config (bundled sources are unbuildable on win and too old for arm64-apple-darwin)
printf '\npackage xz\n  flags: +system-xz\n' >> cabal.project
printf '\npackage libarchive\n  flags: +system-libarchive\n' >> cabal.project

cabal_args=(
  --installdir="$inst_dir"
  --install-method=copy
  --overwrite-policy=always
  --enable-executable-stripping
  --extra-include-dirs="$inc_dir"
  --extra-lib-dirs="$lib_dir"
  "${extra_ghc_opts[@]}"
)
if ! cabal install exe:ghcup --jobs="${CPU_COUNT:-2}" "${cabal_args[@]}"; then
  if [[ "${target_platform:-}" != win-* ]]; then
    exit 1
  fi
  echo "parallel cabal install failed on win; retrying serially with -v2"
  cabal install exe:ghcup --jobs=1 -v2 "${cabal_args[@]}"
fi

bash "$RECIPE_DIR/collect_licenses.sh"

# activation scripts
if [[ "${target_platform:-}" == win-* ]]; then
  act_dir="$(cygpath -u "$PREFIX")/etc/conda/activate.d"
  deact_dir="$(cygpath -u "$PREFIX")/etc/conda/deactivate.d"
  mkdir -p "$act_dir" "$deact_dir"
  {
    printf 'set "GHCUP_INSTALL_BASE_PREFIX=%s"\r\n' "$LIBRARY_PREFIX"
    printf 'set "GHCUP_SKIP_UPDATE_CHECK=1"\r\n'
  } > "$act_dir/ghcup.bat"
  {
    printf 'set "GHCUP_INSTALL_BASE_PREFIX="\r\n'
    printf 'set "GHCUP_SKIP_UPDATE_CHECK="\r\n'
  } > "$deact_dir/ghcup.bat"
else
  mkdir -p "$PREFIX/etc/conda/activate.d" "$PREFIX/etc/conda/deactivate.d"
  {
    echo "export GHCUP_INSTALL_BASE_PREFIX=$PREFIX"
    echo "export GHCUP_SKIP_UPDATE_CHECK=1"
  } > "$PREFIX/etc/conda/activate.d/ghcup.sh"
  {
    echo "unset GHCUP_INSTALL_BASE_PREFIX"
    echo "unset GHCUP_SKIP_UPDATE_CHECK"
  } > "$PREFIX/etc/conda/deactivate.d/ghcup.sh"
fi
