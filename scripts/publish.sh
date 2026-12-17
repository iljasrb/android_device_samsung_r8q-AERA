#!/usr/bin/env bash
# Publish the newest recovery build as a GitHub release and point the in-recovery
# updater at it.
#
#   scripts/publish.sh --dry-run            # default: print, change nothing
#   scripts/publish.sh --yes                # create the release, update the catalog
#   scripts/publish.sh --yes --notes FILE   # use FILE as the changelog
#   scripts/publish.sh --yes --no-mirror    # leave the download site's copy alone
#
# The release carries the installer zip, the raw image and its Odin tar. The
# updater reads updates/catalog.json (updates/catalog-nightly.json for a Nightly
# build) from this repository, so the release url it names is committed and
# pushed to origin once the upload finished.
#
# Artifacts come from $AERA_OUT, then the device tree's out/, then
# $AERA_DIR/out/target/product/r8q. Without --notes the changelog is the subject
# of every commit since the last published release.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
if [ -n "${AERA_OUT:-}" ]; then
    out=$AERA_OUT
elif compgen -G "${AERA_DIR:-$root/../aera_16.0}/out/target/product/r8q/AERA-*-r8q.img" >/dev/null; then
    out="${AERA_DIR:-$root/../aera_16.0}/out/target/product/r8q"
else
    out=$root/out
fi

dry=1 notes= mirror=1
while [ $# -gt 0 ]; do
    case $1 in
        --dry-run) dry=1 ;;
        --yes|-y) dry=0 ;;
        --no-mirror) mirror=0 ;;
        --notes) notes=${2:?publish: --notes needs a file}; shift ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "usage: $0 [--yes] [--dry-run] [--notes FILE] [--no-mirror]" >&2; exit 2 ;;
    esac
    shift
done

run() { if [ "$dry" = 1 ]; then printf '  would: %s\n' "$*"; else "$@"; fi; }

img=$(ls -t "$out"/AERA-*-r8q.img 2>/dev/null | head -1)
zip=$(ls -t "$out"/AERA-*-r8q.zip 2>/dev/null | head -1)
[ -n "$img" ] || { echo "no AERA-*-r8q.img in $out" >&2; exit 1; }
[ -n "$zip" ] || { echo "no AERA-*-r8q.zip in $out (the updater installs the zip)" >&2; exit 1; }
img_name=$(basename "$img")
zip_name=$(basename "$zip")
tar=$img.tar
[ -f "$tar" ] || { echo "no $img_name.tar in $out" >&2; exit 1; }
tar_name=$(basename "$tar")

# The updater installs the referenced package as a zip and compares build_time
# with the value the installed image reports.
props=$(unzip -p "$zip" META-INF/debug/default.prop)
vars=$(unzip -p "$zip" META-INF/debug/fox_build_vars.txt)
build_time=$(sed -n 's/^ro\.build\.date\.utc_aera=//p' <<<"$props" | head -1)
build_type=$(sed -n 's/^AERA_BUILD_TYPE="\(.*\)"/\1/p' <<<"$vars")
release_version=$(sed -n 's/^AERA_INTERNAL_RELEASE="\(.*\)"/\1/p' <<<"$vars")
build_status=$(sed -n 's/^AERA_BUILD_STATUS="\(.*\)"/\1/p' <<<"$vars")
[ -n "$build_time" ] || { echo "no ro.build.date.utc_aera in $zip_name" >&2; exit 1; }

catalog=updates/catalog.json
[ "$build_type" = Nightly ] && catalog=updates/catalog-nightly.json
channel=${build_type:-Stable}

# The release, its tag and the url the catalog hands the updater. The tag holds
# the build time so every build keeps its own release, and an installed recovery
# can always be pointed back at the exact package it came from.
tag="r8q-$build_time"
status_label=$(tr '[:upper:]' '[:lower:]' <<<"$build_status")
built=$(date -u -d "@$build_time" '+%Y-%m-%d')
title="AERA $release_version $build_type${status_label:+ ($status_label)} — r8q — $built"

remote=$(git -C "$root" remote get-url origin)
slug=$(sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##' <<<"$remote")
[[ $slug =~ ^[^/]+/[^/]+$ ]] || { echo "publish: origin is not a GitHub repository ($remote)" >&2; exit 2; }
asset_url="https://github.com/$slug/releases/download/$tag/$zip_name"
branch=$(git -C "$root" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
branch=${branch#origin/}
[ -n "$branch" ] || branch=main
raw="https://raw.githubusercontent.com/$slug/$branch/$catalog"

# Changelog: the notes file when given, otherwise the commit subjects since the
# last published release tag, so a release page is never empty.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if [ -n "$notes" ]; then
    [ -f "$notes" ] || { echo "publish: no notes file at $notes" >&2; exit 2; }
    sed -e 's/^[[:space:]]*[-*][[:space:]]*//' -e '/^[[:space:]]*$/d' "$notes" >"$tmp/notes"
else
    last=$(git -C "$root" tag --list 'r8q-*' --sort=-creatordate | head -1)
    if [ -n "$last" ]; then
        git -C "$root" log --no-merges --format='%s' "$last..HEAD" >"$tmp/notes"
    else
        echo "First GitHub release." >"$tmp/notes"
    fi
fi
[ -s "$tmp/notes" ] || echo "No recovery changes since the last release." >"$tmp/notes"

# The release page stays short: what was built, for which phone, and what
# changed. Anything else belongs in the commit it came from.
{
    printf 'Samsung Galaxy S20 FE 5G (r8q, SM-G781B and SM-G780G)\n\n'
    printf 'Recovery: AERA %s %s%s, built %s\n' \
        "$release_version" "$build_type" "${status_label:+ ($status_label)}" "$built"
    printf 'Package: %s\n\n' "$zip_name"
    printf 'Changelog\n'
    sed 's/^/- /' "$tmp/notes"
} >"$tmp/body"

sha_zip=$(sha256sum "$out/$zip_name" | cut -d' ' -f1)
( cd "$out" && sha256sum "$img_name" "$tar_name" "$zip_name" ) >"$tmp/SHA256SUMS.txt"
python3 - "$tmp/$catalog" "$asset_url" "$release_version" "$build_type" \
         "$build_time" "$zip_name" "$zip" "$sha_zip" "$tmp/notes" <<'PY'
import json, os, sys
dst, url, version, build_type, build_time, name, path, sha, notes = sys.argv[1:10]
changelog = []
with open(notes, encoding="utf-8", errors="replace") as handle:
    for line in handle:
        line = line.strip()
        if not line:
            continue
        changelog.append(line[:512])
        if len(changelog) == 32:
            break
doc = {"schema": 1,
       "devices": {"r8q": {
           "version": version,
           "build_type": build_type,
           "build_time": int(build_time),
           "filename": name,
           "size": os.path.getsize(path),
           "sha256": sha,
           "ota_url": url,
           "changelog": changelog}}}
os.makedirs(os.path.dirname(dst), exist_ok=True)
with open(dst, "w") as handle:
    json.dump(doc, handle, indent=2)
    handle.write("\n")
PY

if [ "$dry" = 0 ]; then
    mkdir -p "$root/updates"
    cp "$tmp/$catalog" "$root/$catalog"
fi

echo "publishing $zip_name as $tag ($channel $release_version, $built)"
echo "  release: $title"
echo "  catalog: $catalog -> $asset_url"
if [ "$dry" = 1 ]; then
    echo "  body:"
    sed 's/^/    /' "$tmp/body"
    echo "  notes:"
    sed 's/^/    /' "$tmp/notes"
    echo "  catalog:"
    sed 's/^/    /' "$tmp/$catalog"
    run gh release create "$tag" --repo "$slug" --title "$title" --notes-file "$tmp/body" \
        "$out/$zip_name" "$out/$img_name" "$out/$tar_name" "$tmp/SHA256SUMS.txt"
    run git -C "$root" add "$catalog"
    run git -C "$root" commit -m "r8q: publish $tag"
    run git -C "$root" push origin HEAD
    exit 0
fi

command -v gh >/dev/null 2>&1 || { echo "publish: gh is not installed" >&2; exit 2; }
gh auth status >/dev/null 2>&1 || { echo "publish: gh is not logged in" >&2; exit 2; }
gh release view "$tag" --repo "$slug" >/dev/null 2>&1 &&
    { echo "publish: release $tag already exists" >&2; exit 2; }

gh release create "$tag" --repo "$slug" --title "$title" --notes-file "$tmp/body" \
    "$out/$zip_name" "$out/$img_name" "$out/$tar_name" "$tmp/SHA256SUMS.txt"

# A tag on the published commit is what the next run diffs against.
git -C "$root" -c tag.gpgsign=false tag --force "$tag" HEAD >/dev/null
git -C "$root" add "$catalog"
git -C "$root" commit -q -m "r8q: publish $tag"
git -C "$root" push origin HEAD

got=$(curl -fsIL "$asset_url" -o /dev/null -w '%{http_code}' || true)
[ "$got" = 200 ] || { echo "release asset not served: $asset_url ($got)" >&2; exit 1; }
echo "verified: $asset_url"

# Builds installed before the move read the catalog from the download site, so
# keep that copy naming the same GitHub assets. Only the two catalog files are
# written; the builds themselves live on GitHub.
if [ "$mirror" = 1 ] && [ -f "$root/.env.publish" ]; then
    while IFS='=' read -r k v; do
        case $k in PUBLISH_*) [ -n "${!k:-}" ] || export "$k=$v" ;; esac
    done < <(grep -v '^#' "$root/.env.publish")
    if [ -n "${PUBLISH_HOST:-}" ] && [ -n "${PUBLISH_ROOT:-}" ]; then
        if rsync -ah "$root/updates/catalog.json" "$root/updates/catalog-nightly.json" \
                "$PUBLISH_HOST:$PUBLISH_ROOT/"; then
            echo "mirrored the catalog to $PUBLISH_HOST:$PUBLISH_ROOT"
        else
            echo "the catalog was not mirrored to the download site" >&2
        fi
    fi
fi

# The catalog is served by raw.githubusercontent.com, which caches for minutes.
for attempt in 1 2 3 4 5 6; do
    remote_sha=$(curl -fsSL "$raw?$attempt$RANDOM" | sed -n 's/.*"sha256": "\([0-9a-f]*\)".*/\1/p' | head -1)
    [ "$remote_sha" = "$sha_zip" ] && { echo "verified: $raw serves $zip_name"; exit 0; }
    sleep 10
done
echo "the catalog url still serves an older release; it will catch up shortly" >&2
exit 1
