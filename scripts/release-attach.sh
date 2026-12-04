#!/usr/bin/env bash
# Attach files to an existing Apertune release on Forgejo.
#
# Uploads each FILE as a release asset of the release for TAG. An existing
# asset with the same file name is replaced: the new file is uploaded under a
# temporary name first, and only after that succeeds is the old asset deleted
# and the new one renamed, so a failed upload never leaves the release without it.
# The release itself must already exist (the Release workflow creates it from
# the tag); this script never creates releases or tags. See docs/releasing.md.
#
# Usage:
#   FORGEJO_TOKEN=... scripts/release-attach.sh <tag> <file>...
#
# Env:
#   FORGEJO_TOKEN  API token with write access to the repository (required;
#                  read from the environment only, never stored)
#   FORGEJO_URL    Forgejo base URL (default: https://git.oklabs.uk)
#   FORGEJO_REPO   owner/name (default: BeFeast/apertune)
#
# Needs curl and jq. Bash 3.2 compatible (the macOS system bash).

set -euo pipefail

usage() {
  sed -n '2,/^# Needs curl/p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
[ $# -ge 2 ] || { usage >&2; exit 2; }

TAG="$1"
shift

FORGEJO_URL="${FORGEJO_URL:-https://git.oklabs.uk}"
FORGEJO_URL="${FORGEJO_URL%/}"
FORGEJO_REPO="${FORGEJO_REPO:-BeFeast/apertune}"
[ -n "${FORGEJO_TOKEN:-}" ] || die "FORGEJO_TOKEN is not set (an API token with write access to $FORGEJO_REPO)"

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

case "$TAG" in
  ""|*[!A-Za-z0-9._-]*) die "unsupported tag name: '$TAG'" ;;
esac
case "$FORGEJO_REPO" in
  */*/*|/*|*/|*[!A-Za-z0-9._/-]*) die "FORGEJO_REPO must be owner/name, got '$FORGEJO_REPO'" ;;
  */*) ;;
  *) die "FORGEJO_REPO must be owner/name, got '$FORGEJO_REPO'" ;;
esac

for file in "$@"; do
  [ -f "$file" ] || die "not a file: $file"
  [ -r "$file" ] || die "not readable: $file"
  case "$file" in
    *[\;,\"]*) die "unsupported characters in path (curl -F): $file" ;;
  esac
  case "$(basename "$file")" in
    *[!A-Za-z0-9._+-]*) die "unsupported asset name (use letters, digits, . _ + -): $(basename "$file")" ;;
  esac
done

API="$FORGEJO_URL/api/v1/repos/$FORGEJO_REPO"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/apertune-attach.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# api METHOD URL [curl args...]: response body in $WORK/body, prints the HTTP
# status (000 when the request did not complete). The token goes through a
# curl config on stdin, not the command line.
api() {
  local method="$1" url="$2"
  shift 2
  : >"$WORK/body"
  printf 'header = "Authorization: token %s"\n' "$FORGEJO_TOKEN" |
    curl -sS -K - -X "$method" -o "$WORK/body" -w '%{http_code}' "$@" "$url" || true
}

status="$(api GET "$API/releases/tags/$TAG")"
case "$status" in
  200) ;;
  404) die "no release for tag $TAG in $FORGEJO_REPO; push the tag and wait for the Release workflow to create it" ;;
  *) die "looking up release $TAG failed: HTTP $status: $(cat "$WORK/body")" ;;
esac
RELEASE_ID="$(jq -r '.id' "$WORK/body")"
case "$RELEASE_ID" in
  ""|null|*[!0-9]*) die "unexpected release response: $(cat "$WORK/body")" ;;
esac
printf 'release %s (id %s): %s\n' "$TAG" "$RELEASE_ID" "$(jq -r '.html_url' "$WORK/body")"

status="$(api GET "$API/releases/$RELEASE_ID/assets")"
[ "$status" = "200" ] || die "listing assets failed: HTTP $status: $(cat "$WORK/body")"
cp "$WORK/body" "$WORK/assets.json"

urlencode() { jq -rn --arg v "$1" '$v|@uri'; }

for file in "$@"; do
  name="$(basename "$file")"
  old_ids="$(jq -r --arg n "$name" '.[] | select(.name == $n) | .id' "$WORK/assets.json")"
  upload_name="$name"
  [ -z "$old_ids" ] || upload_name=".upload-$$-$name"

  status="$(api POST "$API/releases/$RELEASE_ID/assets?name=$(urlencode "$upload_name")" -F "attachment=@$file")"
  [ "$status" = "201" ] || die "uploading $name failed: HTTP $status: $(cat "$WORK/body")"
  new_id="$(jq -r '.id' "$WORK/body")"
  case "$new_id" in
    ""|null|*[!0-9]*) die "unexpected upload response for $name: $(cat "$WORK/body")" ;;
  esac
  [ "$(jq -r '.name' "$WORK/body")" = "$upload_name" ] || die "uploaded $name but the server named it $(jq -r '.name' "$WORK/body")"
  size="$(jq -r '.size' "$WORK/body")"
  url="$(jq -r '.browser_download_url' "$WORK/body")"

  if [ -n "$old_ids" ]; then
    for id in $old_ids; do
      printf 'replacing existing asset %s (id %s)\n' "$name" "$id"
      status="$(api DELETE "$API/releases/$RELEASE_ID/assets/$id")"
      [ "$status" = "204" ] || die "deleting old asset $name (id $id) failed: HTTP $status: $(cat "$WORK/body"); the new file is attached as $upload_name"
    done
    status="$(api PATCH "$API/releases/$RELEASE_ID/assets/$new_id" -H 'Content-Type: application/json' --data "$(jq -cn --arg n "$name" '{name:$n}')")"
    [ "$status" = "201" ] || [ "$status" = "200" ] || die "renaming $upload_name to $name failed: HTTP $status: $(cat "$WORK/body")"
    [ "$(jq -r '.name' "$WORK/body")" = "$name" ] || die "rename of $upload_name returned name $(jq -r '.name' "$WORK/body")"
    url="$(jq -r '.browser_download_url' "$WORK/body")"
  fi
  printf 'uploaded %s (%s bytes): %s\n' "$name" "$size" "$url"
done
