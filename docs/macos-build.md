# macOS build, sign and install

`scripts/macos-build-sign.sh` is the repeatable way to produce signed macOS Apertune
bundles. It builds universal (`arm64` + `x86_64`, macOS 11.0+) Release CLAP, VST3 and AU
bundles, runs the unit tests, signs each bundle with a Developer ID Application identity
(Hardened Runtime, secure timestamp), verifies the signatures and prints a receipt. With
`--install` it also replaces the bundles in your user plug-in folders and runs `auval`.
With `--notarize` it submits the signed bundles to Apple's notarization service
(`xcrun notarytool submit --wait`), staples the tickets (`xcrun stapler staple`), and
validates them before installing or packaging. With `--package DIR` it writes the release
zips and checksums (see [releasing.md](releasing.md)).

Local development builds without `--notarize` are not quarantined when installed directly
from the build directory; distributed release builds should pass `--notarize` so browser
downloads pass Gatekeeper without user workarounds.

## Prerequisites

- Xcode Command Line Tools: `xcode-select --install` (full Xcode also works).
- CMake 3.22 or newer, from `mise use -g cmake` or the official binary from
  [cmake.org](https://cmake.org/download/). Do not use Homebrew or MacPorts.
- Git (ships with the Command Line Tools) and network access on the first configure: CMake
  fetches JUCE and the CLAP JUCE wrapper.
- A **Developer ID Application** identity (certificate and private key) in the login
  keychain. Find its exact name with:

  ```bash
  security find-identity -v -p codesigning
  ```

  Use the quoted string, for example `"Developer ID Application: Example Org (ABCDE12345)"`,
  or the 40-character SHA-1 hash printed before it.

## Usage

Build, test, sign and verify (bundles stay in the build directory):

```bash
export APERTUNE_SIGN_IDENTITY="Developer ID Application: Example Org (ABCDE12345)"
scripts/macos-build-sign.sh
```

Build, sign, install into `~/Library/Audio/Plug-Ins/{Components,VST3,CLAP}` and validate the
AU, writing the receipt to a file:

```bash
scripts/macos-build-sign.sh --install --receipt apertune-receipt.txt
```

Re-sign and reinstall the artefacts of an earlier build without rebuilding:

```bash
scripts/macos-build-sign.sh --no-build --install
```

Build, sign, notarize, install, validate and package for a release (`DIR` is relative to
the current directory; `dist/` is ignored by git):

```bash
export APERTUNE_NOTARY_PROFILE="your-notarytool-profile"
scripts/macos-build-sign.sh --notarize --install --package dist/macos
```

`--notarize` requires `APERTUNE_NOTARY_PROFILE` (a keychain profile created with
`xcrun notarytool store-credentials`), refuses `--adhoc`, waits for Apple notarization
(`Accepted`), staples tickets onto all three bundles, and validates them. `--package` zips
each bundle with `ditto`, unpacks the zip and checks the signature (and stapled ticket when
`--notarize` is set), then writes `SHA256SUMS-macos`. It refuses `--adhoc`, a dirty working
tree (or `--no-build` artefacts without clean provenance) and bundles whose versions
disagree. If auval fails, nothing is packaged.

Developer-only ad hoc signature (no identity needed; not for distribution, no timestamp):

```bash
scripts/macos-build-sign.sh --adhoc --install
```

Options and environment:

| Option / variable        | Meaning                                                      |
| ------------------------ | ------------------------------------------------------------ |
| `--install`              | Replace installed bundles, refresh the AU registry, run auval |
| `--notarize`             | Submit signed bundles to Apple notary service, staple and validate |
| `--no-build`             | Skip configure, build and ctest; sign existing artefacts      |
| `--adhoc`                | Sign with `-` instead of `APERTUNE_SIGN_IDENTITY`             |
| `--receipt FILE`         | Also write the receipt block to `FILE`                        |
| `--package DIR`          | Write `Apertune-<version>-macOS-{AU,VST3,CLAP}.zip` and `SHA256SUMS-macos` to `DIR` |
| `APERTUNE_SIGN_IDENTITY` | codesign identity, required unless `--adhoc`                  |
| `APERTUNE_NOTARY_PROFILE` | `notarytool` keychain profile, required with `--notarize`    |
| `APERTUNE_NOTARY_KEYCHAIN` | Optional keychain path for `notarytool`                     |
| `APERTUNE_BUILD_DIR`     | Build directory, default `build-macos`                        |
| `APERTUNE_JOBS`          | Parallel build jobs, default the CPU count                    |

Artefacts land in `<build>/Apertune_artefacts/Release/{AU,VST3,CLAP}`. Installation needs
no `sudo`: only the per-user plug-in folders are touched.

## Receipt

The script ends with a block like this:

```text
Apertune macOS build receipt
  version:   0.2.0 (source tree: 0.2.0 @ 1a2b3c4)
  commit:    1a2b3c4
  dirty:     no
  built:     yes
  installed: yes
  authority: Developer ID Application: Example Org (ABCDE12345)
  notarized: yes
  auval:     PASS
  packaged:  no
  main binary SHA-256:
  AU: <sha256>  (x86_64 arm64)
  VST3: <sha256>  (x86_64 arm64)
  CLAP: <sha256>  (x86_64 arm64)
```

`version` is read from the built bundles, `commit` and `dirty` from the provenance file the
build writes next to the artefacts only after configure, build and tests succeed (`<build dir>/apertune-build-provenance`). With
`--no-build` the receipt reports the provenance of the artefacts actually signed, or
`unknown` if that file is missing; the current source tree is shown separately.
`dirty: yes` means the working tree had uncommitted changes, so the build cannot be
reproduced from the commit alone. The script exits non-zero if any build, test, signing or
verification step fails, or if auval does not report success.

## Troubleshooting

**auval and the launchd domain.** AU validation must run in the logged-in GUI session's
launchd domain, so the script calls `launchctl asuser "$(id -u)" auval -v aufx Aptn Bfst`.
Over a non-GUI session (for example a remote shell) auval can print `AU VALIDATION
SUCCEEDED` and then get killed during cold-open profiling. Only the final summary line
counts (intermediate checks also print `* * PASS`): `AU VALIDATION FAILED` or a missing
`AU VALIDATION SUCCEEDED` line is a failure; `AU VALIDATION SUCCEEDED` followed by a
non-zero exit is accepted and the exit code is shown in the receipt. If auval cannot find
the component at all, log in to the desktop session and re-run with `--no-build --install`.

**Stale AU registry.** The script kills `AudioComponentRegistrar` after installing so macOS
rescans components. If `auval -a` still lists an old version, log out and back in.

**Hosts still load the old build.** Hosts cache plug-in scans. After the binary changes,
rescan plug-ins in the host (or remove and re-add Apertune from its plug-in manager) and
restart the host. Logic Pro and GarageBand re-validate AUs on next launch; reset the plug-in
in Logic's Plug-in Manager if it stays disabled.

**`errSecInternalComponent` or a password prompt while signing.** The keychain is locked or
the private key does not allow codesign access. Unlock the login keychain
(`security unlock-keychain`) and allow codesign when prompted.

**`The timestamp service is not available`.** Secure timestamps need network access to
Apple's timestamp server. Retry when online.
