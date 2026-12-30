#!/bin/bash
# The two update bands on GitHub Releases (RELEASING.md, "Two update bands").
#
#   scripts/bands.sh guard <tag>         before a build: the release is on Dev only, has no build yet,
#                                        and is newer than what both bands offer. A release that was
#                                        published without "pre-release" is put back to Dev.
#   scripts/bands.sh check-dev <tag>     just before an upload: still Dev only, still no build, still newer
#   scripts/bands.sh check-newer <tag>   the same "newer" check for a release that doesn't exist yet
#   scripts/bands.sh dev-feed <tag>      point the Dev feed at this release
#   scripts/bands.sh promote <version>   move this version, as built, to Stable
#
# Stable is GitHub's "latest" release: releases/latest/download/{appcast.xml,Spiel.dmg}, what every
# copy, the website and Gumroad read. GitHub never makes a pre-release "latest".
# Dev is one file with a fixed address: appcast.xml on the pre-release `dev-feed`.
#
# Needs gh (GH_TOKEN with contents: write for guard, dev-feed and promote), curl, openssl 3.
# SPIEL_RELEASES_URL stands in for the public address in tests (scripts/test-bands.sh).
set -euo pipefail

REPO="morehavoc/spiel"
RELEASES="${SPIEL_RELEASES_URL:-https://github.com/$REPO/releases}"
FEED_TAG="dev-feed"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/spiel-bands.XXXXXX")"
PROMOTING=""  # the version, while promote runs
ASKED=""      # set once GitHub was asked to move Stable
trap 'status=$?; [ "$status" = 0 ] || [ -z "$PROMOTING" ] || where_stable_is; rm -rf "$WORK"; exit "$status"' EXIT

note() { echo "bands: $*" >&2; [ -z "${GITHUB_ACTIONS:-}" ] || echo "::error::$*"; }
die() { note "$*"; exit 1; }
warn() { echo "bands: $*" >&2; [ -z "${GITHUB_ACTIONS:-}" ] || echo "::warning::$*"; }

field() { gh release view "$1" --repo "$REPO" --json "$2" --jq ".$2"; }
assets() { gh release view "$1" --repo "$REPO" --json assets --jq '.assets[] | "\(.name) \(.digest)"' | sort; }
# (A gh that fails must stop everything, not read as "not there".)
has_asset() { local a; a="$(assets "$1")" || die "could not read the files of $1"; awk -v n="$2" '$1 == n { f = 1 } END { exit !f }' <<< "$a"; }
digest() { local a; a="$(assets "$1")" || die "could not read the files of $1"; awk -v n="$2" '$1 == n { print $2 }' <<< "$a"; }
sha() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
fetch() { gh release download "$1" --repo "$REPO" --pattern "$2" --output "$3" --clobber; }
build_in() { sed -n 's/.*<sparkle:version>\([0-9][0-9]*\)<\/sparkle:version>.*/\1/p' "$1" | head -1; }
short_in() { sed -n 's/.*<sparkle:shortVersionString>\(.*\)<\/sparkle:shortVersionString>.*/\1/p' "$1" | head -1; }
# Every version but drafts, lowest first: "tag prerelease finished uploaded-at". Finished = it has
# its appcast.xml and Spiel.dmg. All pages, not only the newest releases.
versions() {
  gh api --paginate "repos/$REPO/releases?per_page=100" --jq '.[] | select(.draft | not)
    | ([.assets[] | select(.state == "uploaded")] | map({key: .name, value: .created_at}) | from_entries) as $files
    | "\(.tag_name) \(.prerelease) \($files | has("appcast.xml") and has("Spiel.dmg")) \($files["appcast.xml"] // "-")"' > "$WORK/list" \
    || die "could not list the releases"
  grep -E '^v[0-9]+\.[0-9]+\.[0-9]+ ' "$WORK/list" | sort -V || true
}
# Stable = the highest finished full release. Not whatever GitHub calls "latest": that can be an
# unfinished release for a moment, when one is published without --prerelease.
stable_tag() {
  local v; v="$(versions)" || exit 1
  awk '$2 == "false" && $3 == "true" { t = $1 } END { print t }' <<< "$v"
}
# The finished version uploaded last. Each one had to be newer than all before it, so it is the
# newest, also while no feed names it yet.
last_built() {
  local v; v="$(versions)" || exit 1
  awk '$3 == "true" && $4 > at { at = $4; t = $1 } END { print t }' <<< "$v"
}
latest_tag() { gh release view --repo "$REPO" --json tagName --jq .tagName; }
feed_exists() {
  gh api "repos/$REPO/releases/tags/$FEED_TAG" --jq .tag_name > "$WORK/feed" 2> "$WORK/feed.err" && return 0
  grep -q "HTTP 404" "$WORK/feed.err" || die "could not look up $FEED_TAG: $(cat "$WORK/feed.err")"
  return 1
}
# The build a release holds; 0 = no such release yet.
release_build() {
  [ -n "$1" ] || { echo 0; return; }
  fetch "$1" appcast.xml "$WORK/$1.xml" || die "could not read the build of $1"
  build_in "$WORK/$1.xml"
}
dev_build() {
  if feed_exists && has_asset "$FEED_TAG" appcast.xml; then release_build "$FEED_TAG"; else echo 0; fi
}
# The public address must serve exactly this file. GitHub can take a moment.
served() {
  local url="$1" want="$2" tries="${SPIEL_SERVED_TRIES:-24}"
  for ((i = 1; i <= tries; i++)); do
    if curl -fsSL --max-time 120 -o "$WORK/served" "$url" && [ "$(sha "$WORK/served")" = "$want" ]; then echo "ok: $url"; return 0; fi
    [ "$i" = "$tries" ] || sleep 5
  done
  die "$url does not serve the expected file"
}

# The version in this tree is newer, in number and build, than Stable, Dev and any finished
# release that Dev doesn't show yet.
check_newer() {
  local tag="$1" build stable last dev have
  build="$(sed -n 's/.*static let build = "\(.*\)".*/\1/p' "$ROOT/Sources/SpielCore/Version.swift")"
  stable="$(stable_tag)"; last="$(last_built)"; dev="$(dev_build)"
  [ "$build" -gt "$dev" ] || die "build $build is not newer than Dev's build $dev. Bump Version.swift."
  for t in $stable $last; do
    have="$(release_build "$t")"
    [ "$build" -gt "$have" ] || die "build $build is not newer than $t's build $have. Bump Version.swift."
    [ "$t" != "$tag" ] && [ "$(printf '%s\n' "$t" "$tag" | sort -V | tail -1)" = "$tag" ] || die "$tag is not a higher version than $t. Bump Version.swift."
  done
  echo "$tag (build $build) is newer than Stable (${stable:-none}), Dev (build $dev) and the last one built (${last:-none})."
}

check_dev() {
  [ "$(field "$1" isDraft)" = false ] || die "$1 is a draft"
  [ "$(field "$1" isPrerelease)" = true ] || die "$1 is not a pre-release: uploading would put it on Stable. Set it back to pre-release and run this again."
  ! has_asset "$1" appcast.xml || die "$1 already has its build; another one would not match the signature copies are offered. Bump Version.swift."
  check_newer "$1"
}

guard() {
  local tag="$1" previous
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "tag '$tag' is not v<x.y.z>"
  if has_asset "$tag" appcast.xml; then
    die "$tag already has its build, which copies may have installed. Bump Sources/SpielCore/Version.swift and release a new version."
  fi
  if [ "$(field "$tag" isPrerelease)" != true ]; then
    # Published as a full release, so GitHub made it "latest" and the Stable addresses 404
    # until this puts back the promoted version. No copy could update meanwhile.
    previous="$(stable_tag)"
    [ -n "$previous" ] || die "$tag is not a pre-release and there is no earlier Stable release to go back to"
    gh release edit "$previous" --repo "$REPO" --latest
    gh release edit "$tag" --repo "$REPO" --prerelease
    [ "$(latest_tag)" = "$previous" ] || die "GitHub's latest release is $(latest_tag), expected $previous. Set $previous as latest on the Releases page."
    warn "$tag was published without --prerelease. It is on Dev now, and Stable is $previous again."
  fi
  check_dev "$tag"
  echo "$tag goes to Dev."
}

dev_feed() {
  local tag="$1" build dev
  fetch "$tag" appcast.xml "$WORK/appcast.xml"
  build="$(build_in "$WORK/appcast.xml")"
  [ -n "$build" ] || die "$tag's appcast.xml names no build"
  dev="$(dev_build)"
  if [ "$build" -lt "$dev" ]; then echo "Dev already offers build $dev, newer than $tag (build $build): left alone"; return 0; fi
  if [ "$build" = "$dev" ]; then
    # Written before, maybe by a run whose public check failed: check it again.
    cmp -s "$WORK/appcast.xml" "$WORK/$FEED_TAG.xml" || die "Dev offers another release with the same build $build as $tag"
    served "$RELEASES/download/$FEED_TAG/appcast.xml" "$(sha "$WORK/appcast.xml")"
    echo "Dev already offers $tag (build $build)."
    return 0
  fi
  if ! feed_exists; then
    gh release create "$FEED_TAG" --repo "$REPO" --prerelease --latest=false --title "Dev update feed (not a version)" \
      --notes "Copies of Spiel set to Dev (Settings → Updates) read appcast.xml here. The release workflow rewrites it. Don't delete it, and don't make it a full release."
  fi
  [ "$(field "$FEED_TAG" isPrerelease)" = true ] || die "the $FEED_TAG release is not a pre-release; set it back"
  gh release upload "$FEED_TAG" "$WORK/appcast.xml" --repo "$REPO" --clobber
  served "$RELEASES/download/$FEED_TAG/appcast.xml" "$(sha "$WORK/appcast.xml")"
  echo "Dev offers $tag (build $build)."
}

# The DMG is the one the appcast was signed for, with the key in every installed copy.
verify_signature() {
  local appcast="$1" dmg="$2" pub
  pub="$(grep -A1 '<key>SUPublicEDKey</key>' "$ROOT/scripts/bundle.sh" | sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p')"
  pub="${SPIEL_TEST_PUBLIC_KEY:-$pub}"
  { printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$pub" | openssl base64 -d -A; } > "$WORK/pub.der"
  sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$appcast" | head -1 | tr -d '\n' | openssl base64 -d -A > "$WORK/sig"
  openssl pkeyutl -verify -pubin -keyform DER -inkey "$WORK/pub.der" -rawin -in "$dmg" -sigfile "$WORK/sig" > /dev/null
}

# After a promote that failed: a check can fail when Stable has already moved, and a red run
# alone reads as "nothing happened".
where_stable_is() {
  local now again="run Promote to Stable again with $PROMOTING. That is safe: it repeats the checks and changes nothing that is already right."
  if ! now="$(latest_tag)" || [ -z "$now" ]; then
    [ -z "$ASKED" ] || note "Could not look up whether Stable moved to $PROMOTING. See which release is marked Latest on the Releases page, then $again"
  elif [ "$now" = "v$PROMOTING" ]; then
    note "Stable already points at $PROMOTING, although this run failed. Read the error above, then $again"
  elif [ -n "$ASKED" ]; then
    note "GitHub still names $now as latest, not v$PROMOTING. Read the error above, then $again"
  fi
}

promote() {
  local version="${1#v}" tag dmg build stable have before
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "'$1' is not a version like 2.13.0"
  PROMOTING="$version"
  tag="v$version"; dmg="Spiel-$version.dmg"
  [ "$(field "$tag" isDraft)" = false ] || die "$tag is a draft"
  for a in appcast.xml "$dmg" Spiel.dmg; do has_asset "$tag" "$a" || die "$tag has no $a: its release did not finish"; done
  [ "$(digest "$tag" "$dmg")" = "$(digest "$tag" Spiel.dmg)" ] || die "$dmg and Spiel.dmg of $tag differ"
  before="$(assets "$tag")"
  fetch "$tag" appcast.xml "$WORK/appcast.xml"
  fetch "$tag" "$dmg" "$WORK/Spiel.dmg"
  build="$(build_in "$WORK/appcast.xml")"
  [ -n "$build" ] && [ "$(short_in "$WORK/appcast.xml")" = "$version" ] || die "$tag's appcast.xml is not for $version"
  grep -qF "url=\"$RELEASES/download/$tag/$dmg\"" "$WORK/appcast.xml" || die "$tag's appcast.xml does not point at its own DMG"
  verify_signature "$WORK/appcast.xml" "$WORK/Spiel.dmg" || die "$dmg does not match the signature in $tag's appcast.xml"
  stable="$(stable_tag)"
  if [ "$stable" != "$tag" ]; then
    have="$(release_build "$stable")"
    [ "$build" -ge "$have" ] || die "Stable already offers $stable (build $have), newer than $version (build $build). Stable never goes back; release a fixed version instead."
    [ "$build" != "$have" ] || die "$stable on Stable has the same build $build as $version, so its copies would never see $version. Release it again with a higher build."
  fi

  # One request: full release and "latest" together.
  ASKED=1
  gh release edit "$tag" --repo "$REPO" --prerelease=false --latest
  [ "$(latest_tag)" = "$tag" ] || die "GitHub's latest release is $(latest_tag), not $tag"
  [ "$(assets "$tag")" = "$before" ] || die "the files of $tag changed during the promotion"
  served "$RELEASES/latest/download/appcast.xml" "$(sha "$WORK/appcast.xml")"
  served "$RELEASES/latest/download/Spiel.dmg" "$(sha "$WORK/Spiel.dmg")"
  echo "Stable offers $version (build $build), the same files Dev had."
  # Normally Dev has this or something newer already.
  dev_feed "$tag"
}

[ $# = 2 ] || { sed -n '2,12p' "$0"; exit 1; }
case "$1" in
  guard) guard "$2" ;;
  check-dev) check_dev "$2" ;;
  check-newer) check_newer "$2" ;;
  dev-feed) dev_feed "$2" ;;
  promote) promote "$2" ;;
  *) die "unknown command $1" ;;
esac
