# Releasing Apertune

A release is a SemVer tag `vX.Y.Z` on `main`. The tag builds the Linux artifacts in CI and
creates the Forgejo release; the macOS artifacts are built, signed and attached from a Mac.

| Step | Where | Produces |
| ---- | ----- | -------- |
| 1. Bump the version | PR to `main` | `project(Apertune VERSION X.Y.Z)` |
| 2. Push the tag | any checkout | `vX.Y.Z` |
| 3. Release workflow | Forgejo Actions, Linux runner | release with Linux tarballs and `SHA256SUMS-linux` |
| 4. Build, sign, package | a Mac | macOS zips and `SHA256SUMS-macos` |
| 5. Attach | the Mac | macOS assets on the same release |
| 6. Install and check | Linux and macOS hosts | plugin loads in the host |

## 1. Bump the version

`project(Apertune VERSION …)` in `CMakeLists.txt` is the only version in the repository. Bump
it in a normal PR and merge it. Before 1.0, MINOR is for features and PATCH for fixes.

## 2. Tag

Tag the merged commit on `main` and push the tag:

```bash
git fetch origin
git tag -a v0.2.0 origin/main -m "Apertune 0.2.0"
git push origin v0.2.0
```

## 3. Release workflow (CI)

`.forgejo/workflows/release.yml` runs on every pushed `v*` tag:

1. Refuses to continue unless the tag is `vMAJOR.MINOR.PATCH`, equals the CMake version and
   points at a commit on `main`. This happens before anything is built.
2. Builds `Apertune_CLAP` and `Apertune_VST3` (Release) and runs `ctest`.
3. Downloads the pinned `clap-validator` Linux binary (version and SHA-256 are set in the
   workflow) and validates the CLAP. Any failed test stops the release.
4. Packages `Apertune-X.Y.Z-linux-x86_64-CLAP.tar.gz`, `Apertune-X.Y.Z-linux-x86_64-VST3.tar.gz`
   and `SHA256SUMS-linux`, uploads them as run artifacts and creates the Forgejo release
   `Apertune vX.Y.Z` with them attached.

If the version check fails, delete the tag (`git push origin :refs/tags/vX.Y.Z`), fix the
version on `main` and tag again.

### Dry run

Run the workflow by hand (Actions → Release → Run workflow, or the API below) on any branch.
It builds, tests, validates and packages the same way, names the packages
`X.Y.Z-dev-g<commit>` and uploads them as run artifacts only. It never creates a release.

```bash
curl -X POST -H "Authorization: token $FORGEJO_TOKEN" -H "Content-Type: application/json" \
  -d '{"ref":"main"}' \
  https://git.oklabs.uk/api/v1/repos/BeFeast/apertune/actions/workflows/release.yml/dispatches
```

## 4. Build, sign and package on a Mac

Check out the tag in a clean checkout. The packaging step refuses a dirty tree, an ad hoc
signature or bundles whose versions disagree. See [macos-build.md](macos-build.md) for the
prerequisites and signing identity.

```bash
git fetch origin --tags
git checkout v0.2.0
export APERTUNE_SIGN_IDENTITY="Developer ID Application: Example Org (ABCDE12345)"
mkdir -p dist/macos
scripts/macos-build-sign.sh --install --package dist/macos --receipt dist/macos/receipt.txt
```

This builds universal CLAP, VST3 and AU bundles, runs the tests, signs and verifies them,
installs them, runs `auval` and writes (`dist/` is ignored by git, so the tree stays clean):

- `dist/macos/Apertune-0.2.0-macOS-AU.zip`
- `dist/macos/Apertune-0.2.0-macOS-VST3.zip`
- `dist/macos/Apertune-0.2.0-macOS-CLAP.zip`
- `dist/macos/SHA256SUMS-macos`

The zips are made with `ditto` and are unpacked and checked with `codesign --verify --strict`
before the checksums are written. Check that the receipt says `auval: PASS` and names the
Developer ID authority. If auval fails, the script exits non-zero and does not package.

The bundles are signed but not notarized.

## 5. Attach the macOS assets

`scripts/release-attach.sh` uploads files to the existing release for a tag. It replaces an
asset that already has the same name (upload under a temporary name first, then delete the old one and rename, so a failed upload keeps the old asset) and fails if the release does not exist yet (wait for
step 3). The token needs write access to the repository and is read from the environment
only.

```bash
export FORGEJO_TOKEN=...   # do not store it in the repository
scripts/release-attach.sh v0.2.0 dist/macos/Apertune-0.2.0-macOS-*.zip dist/macos/SHA256SUMS-macos
```

`FORGEJO_URL` (default `https://git.oklabs.uk`) and `FORGEJO_REPO` (default
`BeFeast/apertune`) select another server or fork.

## 6. Install

Download all assets for your platform from the release page, including the checksum file,
and verify them first:

```bash
sha256sum -c SHA256SUMS-linux        # Linux
shasum -a 256 -c SHA256SUMS-macos    # macOS
```

### Linux (x86_64)

```bash
mkdir -p ~/.clap ~/.vst3
tar -xzf Apertune-0.2.0-linux-x86_64-CLAP.tar.gz -C ~/.clap
rm -rf ~/.vst3/Apertune.vst3
tar -xzf Apertune-0.2.0-linux-x86_64-VST3.tar.gz -C ~/.vst3
```

This gives `~/.clap/Apertune.clap` and `~/.vst3/Apertune.vst3`, the per-user locations CLAP
and VST3 hosts scan. Restart the host or rescan plug-ins (Bitwig scans these folders on start)
and check that the plug-in reports version 0.2.0.

### macOS

Unpack each zip into the per-user plug-in folders, replacing older bundles:

```bash
P="$HOME/Library/Audio/Plug-Ins"
mkdir -p "$P/Components" "$P/VST3" "$P/CLAP"
rm -rf "$P/Components/Apertune.component" "$P/VST3/Apertune.vst3" "$P/CLAP/Apertune.clap"
ditto -x -k Apertune-0.2.0-macOS-AU.zip "$P/Components"
ditto -x -k Apertune-0.2.0-macOS-VST3.zip "$P/VST3"
ditto -x -k Apertune-0.2.0-macOS-CLAP.zip "$P/CLAP"
```

The bundles are not notarized. Zips downloaded with a browser carry the quarantine attribute
and Gatekeeper may refuse to load the plug-in; remove the attribute from the installed bundles
(downloads made with `curl` are not quarantined):

```bash
xattr -dr com.apple.quarantine "$P/Components/Apertune.component" "$P/VST3/Apertune.vst3" "$P/CLAP/Apertune.clap"
```

Check the signature and the AU, then rescan plug-ins in the host:

```bash
codesign --verify --strict --verbose=2 "$P/Components/Apertune.component"
killall -9 AudioComponentRegistrar 2>/dev/null || true
auval -v aufx Aptn Bfst
```
