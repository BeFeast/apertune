#!/usr/bin/env bash
# Apertune macOS build, sign, verify and (optionally) install.
#
# Builds universal (arm64 + x86_64) Release CLAP / VST3 / AU bundles, runs the
# unit tests, signs every bundle with a Developer ID Application identity
# (Hardened Runtime + secure timestamp), verifies the signatures and prints a
# receipt. See docs/macos-build.md.
#
# Usage:
#   APERTUNE_SIGN_IDENTITY="Developer ID Application: ..." scripts/macos-build-sign.sh [options]
#
# Options:
#   --install        copy the signed bundles into ~/Library/Audio/Plug-Ins/
#                    (replacing older ones), refresh the AU registry, run auval
#   --no-build       skip configure / build / ctest; re-sign existing artefacts
#   --adhoc          sign ad hoc ("-") instead of APERTUNE_SIGN_IDENTITY (dev only)
#   --receipt FILE   also write the receipt block to FILE
#   -h, --help       this help
#
# Env:
#   APERTUNE_SIGN_IDENTITY  codesign identity (required unless --adhoc)
#   APERTUNE_BUILD_DIR      build directory (default: build-macos)
#   APERTUNE_JOBS           parallel build jobs (default: CPU count)
#
# Bash 3.2 compatible (the macOS system bash).

set -euo pipefail

usage() {
  sed -n '2,/^# Bash 3.2/p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

DO_INSTALL=0
DO_BUILD=1
ADHOC=0
RECEIPT_FILE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --install) DO_INSTALL=1 ;;
    --no-build) DO_BUILD=0 ;;
    --adhoc) ADHOC=1 ;;
    --receipt)
      [ $# -ge 2 ] || die "--receipt needs a file argument"
      RECEIPT_FILE="$2"
      shift
      ;;
    --receipt=*) RECEIPT_FILE="${1#--receipt=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

if [ "$(uname -s)" != "Darwin" ]; then
  die "this script builds and signs macOS bundles and only runs on macOS (uname: $(uname -s))"
fi

for tool in cmake ctest codesign ditto shasum xcrun; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

BUILD_DIR="${APERTUNE_BUILD_DIR:-build-macos}"
JOBS="${APERTUNE_JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"

if [ "$ADHOC" -eq 1 ]; then
  SIGN_IDENTITY="-"
else
  SIGN_IDENTITY="${APERTUNE_SIGN_IDENTITY:-}"
  [ -n "$SIGN_IDENTITY" ] || die "APERTUNE_SIGN_IDENTITY is not set. List identities with: security find-identity -v -p codesigning (or pass --adhoc for a dev-only ad hoc signature)"
  [ "$SIGN_IDENTITY" != "-" ] || die "ad hoc signing requires the explicit --adhoc flag"
fi

VERSION="$(sed -n '/^project(Apertune/,/)/s/^[[:space:]]*VERSION[[:space:]]\{1,\}\([0-9][0-9.]*\).*/\1/p' CMakeLists.txt | head -n 1)"
[ -n "$VERSION" ] || VERSION="unknown"
GIT_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  GIT_DIRTY="yes"
else
  GIT_DIRTY="no"
fi

ARTEFACTS="$BUILD_DIR/Apertune_artefacts/Release"
# format | artefact subdir | bundle name | install dir under ~/Library/Audio/Plug-Ins
BUNDLES="AU|AU|Apertune.component|Components
VST3|VST3|Apertune.vst3|VST3
CLAP|CLAP|Apertune.clap|CLAP"

# --- build -----------------------------------------------------------------

if [ "$DO_BUILD" -eq 1 ]; then
  step "Configure Release ($BUILD_DIR, universal arm64;x86_64, macOS 11.0+)"
  cmake -S . -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0

  step "Build CLAP / VST3 / AU and tests"
  cmake --build "$BUILD_DIR" --config Release \
    --target Apertune_CLAP Apertune_VST3 Apertune_AU apertune_pitch_math_tests \
    --parallel "$JOBS"

  step "Run tests"
  ctest --test-dir "$BUILD_DIR" -C Release --output-on-failure
else
  step "Skipping build (--no-build); using existing artefacts in $ARTEFACTS"
fi

# --- sign + verify -----------------------------------------------------------

AUTHORITY=""
SHA_LINES=""

bundle_binary() {
  # $1 = bundle path; prints the main executable inside Contents/MacOS
  local exe
  exe="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist" 2>/dev/null || true)"
  [ -n "$exe" ] || exe="Apertune"
  printf '%s/Contents/MacOS/%s\n' "$1" "$exe"
}

while IFS='|' read -r fmt subdir name _install; do
  bundle="$ARTEFACTS/$subdir/$name"
  [ -d "$bundle" ] || die "$fmt bundle not found: $bundle (build first or drop --no-build)"

  step "Sign $fmt: $bundle"
  if [ "$ADHOC" -eq 1 ]; then
    # Secure timestamps are not available for ad hoc signatures.
    codesign --force --options runtime --timestamp=none --sign - "$bundle"
  else
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$bundle"
  fi

  step "Verify $fmt"
  codesign --verify --strict --verbose=2 "$bundle"

  info="$(codesign -dv --verbose=2 "$bundle" 2>&1 || true)"
  auth="$(printf '%s\n' "$info" | sed -n 's/^Authority=//p' | head -n 1)"
  if [ -z "$auth" ]; then
    if printf '%s\n' "$info" | grep -q '^Signature=adhoc'; then
      auth="ad hoc"
    else
      auth="unknown"
    fi
  fi
  printf '    authority: %s\n' "$auth"
  printf '%s\n' "$info" | grep -E '^(Identifier|Format|TeamIdentifier|Timestamp|Runtime Version)=' | sed 's/^/    /' || true

  if [ -z "$AUTHORITY" ]; then
    AUTHORITY="$auth"
  elif [ "$AUTHORITY" != "$auth" ]; then
    AUTHORITY="$AUTHORITY / $fmt: $auth"
  fi

  bin="$(bundle_binary "$bundle")"
  [ -f "$bin" ] || die "$fmt main binary not found: $bin"
  sha="$(shasum -a 256 "$bin" | awk '{print $1}')"
  archs="$(lipo -archs "$bin" 2>/dev/null || echo '?')"
  SHA_LINES="${SHA_LINES}  ${fmt}: ${sha}  (${archs})
"
done <<EOF
$BUNDLES
EOF

# --- install + auval ---------------------------------------------------------

AUVAL_VERDICT="not run (no --install)"

if [ "$DO_INSTALL" -eq 1 ]; then
  PLUGIN_ROOT="$HOME/Library/Audio/Plug-Ins"
  while IFS='|' read -r fmt subdir name install_dir; do
    src="$ARTEFACTS/$subdir/$name"
    dest_dir="$PLUGIN_ROOT/$install_dir"
    dest="$dest_dir/$name"
    step "Install $fmt -> $dest"
    mkdir -p "$dest_dir"
    rm -rf "$dest"
    ditto "$src" "$dest"
    codesign --verify --strict "$dest" || die "installed $fmt bundle failed signature verification"
  done <<EOF
$BUNDLES
EOF

  step "Refresh the AU registry"
  killall -9 AudioComponentRegistrar >/dev/null 2>&1 || true

  step "auval -v aufx Aptn Bfst (GUI session domain)"
  AUVAL_LOG="$(mktemp "${TMPDIR:-/tmp}/apertune-auval.XXXXXX")"
  set +e
  launchctl asuser "$(id -u)" auval -v aufx Aptn Bfst >"$AUVAL_LOG" 2>&1
  auval_rc=$?
  set -e
  cat "$AUVAL_LOG"
  # auval can print PASS and then be killed during cold-open profiling when the
  # launchd domain has no GUI session; the printed verdict is authoritative.
  if grep -q -e 'AU VALIDATION SUCCEEDED' -e '\* \* PASS' "$AUVAL_LOG"; then
    if [ "$auval_rc" -eq 0 ]; then
      AUVAL_VERDICT="PASS"
    else
      AUVAL_VERDICT="PASS (auval exited $auval_rc after reporting success)"
    fi
  else
    AUVAL_VERDICT="FAIL (exit $auval_rc)"
  fi
  rm -f "$AUVAL_LOG"
fi

# --- receipt -----------------------------------------------------------------

RECEIPT="Apertune macOS build receipt
  version:   $VERSION
  commit:    $GIT_COMMIT
  dirty:     $GIT_DIRTY
  built:     $([ "$DO_BUILD" -eq 1 ] && echo yes || echo 'no (--no-build)')
  installed: $([ "$DO_INSTALL" -eq 1 ] && echo yes || echo no)
  authority: $AUTHORITY
  auval:     $AUVAL_VERDICT
  main binary SHA-256:
${SHA_LINES}"

step "Receipt"
printf '%s' "$RECEIPT"

if [ -n "$RECEIPT_FILE" ]; then
  printf '%s' "$RECEIPT" >"$RECEIPT_FILE"
  printf 'receipt written to %s\n' "$RECEIPT_FILE"
fi

case "$AUVAL_VERDICT" in
  FAIL*) exit 1 ;;
esac
