#!/usr/bin/env bash
# Apertune macOS build, sign, verify and (optionally) install.
#
# Builds universal (arm64 + x86_64) Release CLAP / VST3 / AU bundles, runs the
# unit tests, signs every bundle with a Developer ID Application identity
# (Hardened Runtime + secure timestamp), verifies the signatures and prints a
# receipt. With --package it also writes release zips and checksums. See
# docs/macos-build.md and docs/releasing.md.
#
# Usage:
#   APERTUNE_SIGN_IDENTITY="Developer ID Application: ..." scripts/macos-build-sign.sh [options]
#
# Options:
#   --install        copy the signed bundles into ~/Library/Audio/Plug-Ins/
#                    (replacing older ones), refresh the AU registry, run auval
#   --notarize       submit signed bundles to Apple notarization service via
#                    xcrun notarytool, staple tickets and validate them
#   --no-build       skip configure / build / ctest; re-sign existing artefacts
#   --adhoc          sign ad hoc ("-") instead of APERTUNE_SIGN_IDENTITY (dev only)
#   --receipt FILE   also write the receipt block to FILE
#   --package DIR    write Apertune-<version>-macOS-{AU,VST3,CLAP}.zip (ditto,
#                    signed & notarized bundles) and SHA256SUMS-macos into DIR;
#                    requires --notarize, Developer ID signature, and a clean
#                    committed build
#   -h, --help       this help
#
# Env:
#   APERTUNE_SIGN_IDENTITY   codesign identity (required unless --adhoc)
#   APERTUNE_NOTARY_PROFILE  notarytool keychain profile (required with --notarize)
#   APERTUNE_NOTARY_KEYCHAIN optional keychain path for notarytool profile
#   APERTUNE_BUILD_DIR       build directory (default: build-macos)
#   APERTUNE_JOBS            parallel build jobs (default: CPU count)
#
# Bash 3.2 compatible (the macOS system bash).

set -euo pipefail

usage() {
  sed -n '2,/^# Bash 3.2/p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

DO_INSTALL=0
DO_NOTARIZE=0
DO_BUILD=1
ADHOC=0
RECEIPT_FILE=""
PACKAGE_DIR=""
INVOKE_DIR="$(pwd)"

while [ $# -gt 0 ]; do
  case "$1" in
    --install) DO_INSTALL=1 ;;
    --notarize) DO_NOTARIZE=1 ;;
    --no-build) DO_BUILD=0 ;;
    --adhoc) ADHOC=1 ;;
    --receipt)
      [ $# -ge 2 ] || die "--receipt needs a file argument"
      RECEIPT_FILE="$2"
      shift
      ;;
    --receipt=*) RECEIPT_FILE="${1#--receipt=}" ;;
    --package)
      [ $# -ge 2 ] || die "--package needs a directory argument"
      PACKAGE_DIR="$2"
      shift
      ;;
    --package=*) PACKAGE_DIR="${1#--package=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

if [ "$DO_NOTARIZE" -eq 1 ]; then
  [ "$ADHOC" -eq 0 ] || die "--notarize needs a Developer ID signature; drop --adhoc"
fi

if [ -n "$PACKAGE_DIR" ]; then
  [ "$ADHOC" -eq 0 ] || die "--package needs a Developer ID signature; drop --adhoc"
  [ "$DO_NOTARIZE" -eq 1 ] || die "--package requires --notarize so distributed bundles pass Gatekeeper"
  # Relative to where the script was started, not the repo root.
  case "$PACKAGE_DIR" in
    /*) ;;
    *) PACKAGE_DIR="$INVOKE_DIR/$PACKAGE_DIR" ;;
  esac
fi

AUVAL_LOG=""
NOTARY_DIR=""
CHECK_DIR=""
cleanup() {
  [ -z "$AUVAL_LOG" ] || rm -f "$AUVAL_LOG"
  [ -z "$NOTARY_DIR" ] || rm -rf "$NOTARY_DIR"
  [ -z "$CHECK_DIR" ] || rm -rf "$CHECK_DIR"
}
trap cleanup EXIT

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

NOTARY_PROFILE="${APERTUNE_NOTARY_PROFILE:-}"
NOTARY_KEYCHAIN="${APERTUNE_NOTARY_KEYCHAIN:-}"
if [ "$DO_NOTARIZE" -eq 1 ]; then
  [ -n "$NOTARY_PROFILE" ] || die "APERTUNE_NOTARY_PROFILE is not set (required with --notarize). Create one with: xcrun notarytool store-credentials <profile>"
fi

# Only Developer ID Application signatures are eligible for notarization and
# release packaging (not Apple Development or ad hoc signatures).
DEVID_REQ='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'

SRC_VERSION="$(sed -n '/^project(Apertune/,/)/s/^[[:space:]]*VERSION[[:space:]]\{1,\}\([0-9][0-9.]*\).*/\1/p' CMakeLists.txt | head -n 1)"
[ -n "$SRC_VERSION" ] || SRC_VERSION="unknown"
SRC_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
  SRC_DIRTY="yes"
else
  SRC_DIRTY="no"
fi

ARTEFACTS="$BUILD_DIR/Apertune_artefacts/Release"
# format | artefact subdir | bundle name | install dir under ~/Library/Audio/Plug-Ins
BUNDLES="AU|AU|Apertune.component|Components
VST3|VST3|Apertune.vst3|VST3
CLAP|CLAP|Apertune.clap|CLAP"
PROVENANCE_FILE="$BUILD_DIR/apertune-build-provenance"

# --- build -----------------------------------------------------------------

if [ "$DO_BUILD" -eq 1 ]; then
  # Drop old provenance first: a failed build must not leave artefacts that a
  # later --no-build run attributes to an earlier commit.
  rm -f "$PROVENANCE_FILE"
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

  # Provenance of these artefacts, read back by later --no-build runs.
  printf 'commit=%s\ndirty=%s\n' "$SRC_COMMIT" "$SRC_DIRTY" >"$PROVENANCE_FILE"
  GIT_COMMIT="$SRC_COMMIT"
  GIT_DIRTY="$SRC_DIRTY"
else
  step "Skipping build (--no-build); using existing artefacts in $ARTEFACTS"
  GIT_COMMIT="unknown"
  GIT_DIRTY="unknown"
  if [ -f "$PROVENANCE_FILE" ]; then
    GIT_COMMIT="$(sed -n 's/^commit=//p' "$PROVENANCE_FILE" | head -n 1)"
    GIT_DIRTY="$(sed -n 's/^dirty=//p' "$PROVENANCE_FILE" | head -n 1)"
    [ -n "$GIT_COMMIT" ] || GIT_COMMIT="unknown"
    [ -n "$GIT_DIRTY" ] || GIT_DIRTY="unknown"
  fi
fi

# --- sign + verify -----------------------------------------------------------

AUTHORITY=""
SHA_LINES=""
VERSION=""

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

  # Version comes from the built bundle, not from the current source tree.
  bver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist" 2>/dev/null || true)"
  [ -n "$bver" ] || bver="unknown"
  if [ -z "$VERSION" ]; then
    VERSION="$bver"
  elif [ "$VERSION" != "$bver" ]; then
    VERSION="$VERSION / $fmt: $bver"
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

# --- notarize + staple -------------------------------------------------------

NOTARIZED="no"

staple_with_retry() {
  local target="$1"
  local attempt=1
  local delay
  for delay in 5 10 15 20 30 0; do
    if xcrun stapler staple "$target" </dev/null; then
      return 0
    fi
    if [ "$delay" -eq 0 ]; then
      return 1
    fi
    printf '    stapler staple failed (attempt %d/6); retrying in %ds...\n' "$attempt" "$delay" >&2
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

notarytool_cmd() {
  if [ -n "$NOTARY_KEYCHAIN" ]; then
    xcrun notarytool "$@" --keychain-profile "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN"
  else
    xcrun notarytool "$@" --keychain-profile "$NOTARY_PROFILE"
  fi
}

if [ "$DO_NOTARIZE" -eq 1 ]; then
  while IFS='|' read -r fmt subdir name _install; do
    codesign --verify --strict -R="$DEVID_REQ" "$ARTEFACTS/$subdir/$name" ||
      die "$fmt bundle is not signed with a Developer ID Application identity; not notarizing"
  done <<EOF
$BUNDLES
EOF

  NOTARY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/apertune-notarize.XXXXXX")"
  NOTARY_STAGE="$NOTARY_DIR/payload"
  NOTARY_ZIP="$NOTARY_DIR/apertune-notarize.zip"
  NOTARY_JSON="$NOTARY_DIR/notary-result.json"
  mkdir -p "$NOTARY_STAGE"

  while IFS='|' read -r fmt subdir name _install; do
    ditto "$ARTEFACTS/$subdir/$name" "$NOTARY_STAGE/$name"
  done <<EOF
$BUNDLES
EOF

  step "Create notarization archive"
  ditto -c -k "$NOTARY_STAGE" "$NOTARY_ZIP"

  step "Submit to Apple notarization service (--wait --timeout 30m)"
  set +e
  notarytool_cmd submit "$NOTARY_ZIP" --wait --timeout 30m --output-format json >"$NOTARY_JSON" </dev/null
  notary_rc=$?
  set -e
  cat "$NOTARY_JSON"

  notary_id="$(sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$NOTARY_JSON" | head -n 1)"
  if [ "$notary_rc" -ne 0 ] || ! grep -q '"status"[[:space:]]*:[[:space:]]*"Accepted"' "$NOTARY_JSON"; then
    if [ -n "$notary_id" ]; then
      step "Fetch notarization log ($notary_id)"
      notarytool_cmd log "$notary_id" </dev/null || true
    fi
    die "notarization did not reach Accepted (exit $notary_rc; check 'xcrun notarytool history' if interrupted)"
  fi
  rm -rf "$NOTARY_DIR"
  NOTARY_DIR=""

  while IFS='|' read -r fmt subdir name _install; do
    bundle="$ARTEFACTS/$subdir/$name"
    step "Staple and validate $fmt: $bundle"
    staple_with_retry "$bundle" || die "xcrun stapler staple failed for $fmt"
    xcrun stapler validate "$bundle" </dev/null || die "xcrun stapler validate failed for $fmt"
    codesign --verify --deep --strict -R="$DEVID_REQ" "$bundle" || die "$fmt failed codesign verification after stapling"
  done <<EOF
$BUNDLES
EOF

  NOTARIZED="yes"
fi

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
  # Only the final summary line counts: intermediate checks also print
  # "* * PASS". auval can report AU VALIDATION SUCCEEDED and then be killed
  # during cold-open profiling when the launchd domain has no GUI session;
  # that one case is accepted with the exit code shown in the verdict.
  if grep -q 'AU VALIDATION FAILED' "$AUVAL_LOG"; then
    AUVAL_VERDICT="FAIL (exit $auval_rc)"
  elif grep -q 'AU VALIDATION SUCCEEDED' "$AUVAL_LOG"; then
    if [ "$auval_rc" -eq 0 ]; then
      AUVAL_VERDICT="PASS"
    else
      AUVAL_VERDICT="PASS (auval exited $auval_rc after AU VALIDATION SUCCEEDED)"
    fi
  else
    AUVAL_VERDICT="FAIL (exit $auval_rc, no AU VALIDATION SUCCEEDED line)"
  fi
  rm -f "$AUVAL_LOG"
  AUVAL_LOG=""
fi

# --- package -----------------------------------------------------------------

PACKAGED="no"
case "$AUVAL_VERDICT" in
  # Keep the receipt; the exit status below reports the failure.
  FAIL*) [ -z "$PACKAGE_DIR" ] || PACKAGED="skipped (auval failed)"; PACKAGE_DIR="" ;;
esac

if [ -n "$PACKAGE_DIR" ]; then
  [ "$GIT_DIRTY" = "no" ] || die "refusing to package artefacts with dirty=$GIT_DIRTY (commit $GIT_COMMIT); package a clean build of a commit"
  case "$VERSION" in
    *[!0-9.]*|"") die "bundles disagree on or lack a version ($VERSION); not packaging" ;;
  esac

  while IFS='|' read -r fmt subdir name _install; do
    codesign --verify --strict -R="$DEVID_REQ" "$ARTEFACTS/$subdir/$name" ||
      die "$fmt bundle is not signed with a Developer ID Application identity; not packaging"
  done <<EOF
$BUNDLES
EOF

  mkdir -p "$PACKAGE_DIR"
  SUMS="SHA256SUMS-macos"
  ZIP_NAMES=""
  CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/apertune-package.XXXXXX")"
  while IFS='|' read -r fmt subdir name _install; do
    zip_name="Apertune-${VERSION}-macOS-${fmt}.zip"
    step "Package $fmt -> $PACKAGE_DIR/$zip_name"
    rm -f "$PACKAGE_DIR/$zip_name"
    ditto -c -k --keepParent "$ARTEFACTS/$subdir/$name" "$PACKAGE_DIR/$zip_name"
    # Unpack and re-verify: the zip must carry an intact signature (and ticket if notarized).
    mkdir -p "$CHECK_DIR/$fmt"
    ditto -x -k "$PACKAGE_DIR/$zip_name" "$CHECK_DIR/$fmt"
    codesign --verify --strict -R="$DEVID_REQ" "$CHECK_DIR/$fmt/$name" || die "$fmt bundle in $zip_name failed signature verification"
    if [ "$DO_NOTARIZE" -eq 1 ]; then
      xcrun stapler validate "$CHECK_DIR/$fmt/$name" </dev/null || die "$fmt bundle in $zip_name failed stapler validation"
    fi
    ZIP_NAMES="$ZIP_NAMES $zip_name"
  done <<EOF
$BUNDLES
EOF
  rm -rf "$CHECK_DIR"
  CHECK_DIR=""

  step "Write $PACKAGE_DIR/$SUMS"
  # ZIP_NAMES is unquoted on purpose: the names have no spaces.
  # shellcheck disable=SC2086
  (cd "$PACKAGE_DIR" && shasum -a 256 $ZIP_NAMES >"$SUMS" && shasum -a 256 -c "$SUMS")
  PACKAGED="$PACKAGE_DIR"
fi

# --- receipt -----------------------------------------------------------------

RECEIPT="Apertune macOS build receipt
  version:   $VERSION (source tree: $SRC_VERSION @ $SRC_COMMIT)
  commit:    $GIT_COMMIT
  dirty:     $GIT_DIRTY
  built:     $([ "$DO_BUILD" -eq 1 ] && echo yes || echo 'no (--no-build)')
  installed: $([ "$DO_INSTALL" -eq 1 ] && echo yes || echo no)
  authority: $AUTHORITY
  notarized: $NOTARIZED
  auval:     $AUVAL_VERDICT
  packaged:  $PACKAGED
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
