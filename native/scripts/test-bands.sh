#!/bin/bash
# scripts/bands.sh against a folder standing in for GitHub Releases (fake-github.py), with a
# throwaway signing key. Needs python3, jq, curl and openssl 3; publishes nothing.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/spiel-test-bands.XXXXXX")"
SERVER=""
trap '[ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null; rm -rf "$T"' EXIT
export FAKE_GITHUB="$T/github" SPIEL_SERVED_TRIES=1 GITHUB_ACTIONS=""
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export SPIEL_RELEASES_URL="http://127.0.0.1:$PORT/releases"

# bands.sh reads the version from the tree it is in, so it runs from a small copy.
mkdir -p "$T/bin" "$T/tree/scripts" "$T/tree/Sources/SpielCore" "$FAKE_GITHUB" "$T/files"
cp "$HERE/bands.sh" "$HERE/bundle.sh" "$T/tree/scripts/"
printf '#!/bin/bash\nexec python3 "%s/fake-github.py" gh "$@"\n' "$HERE" > "$T/bin/gh"
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH"
openssl genpkey -algorithm ed25519 -out "$T/key.pem"
SPIEL_TEST_PUBLIC_KEY="$(openssl pkey -in "$T/key.pem" -pubout -outform DER | tail -c 32 | openssl base64 -A)"
export SPIEL_TEST_PUBLIC_KEY
python3 "$HERE/fake-github.py" serve "$PORT" & SERVER=$!
for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" && break; sleep 0.1; done

checks=0; failures=0
ok() { checks=$((checks + 1)); if [ "$1" = "$2" ]; then echo "  ✓ $3"; else failures=$((failures + 1)); echo "  ✗ $3: got '$1', expected '$2'"; fi; }
bands() { "$T/tree/scripts/bands.sh" "$@" > "$T/out" 2>&1 && echo ok || echo refused; }
says() { grep -qF "$1" "$T/out" && echo yes || { cat "$T/out" >&2; echo no; }; }
version() { printf 'public static let short = "%s"\npublic static let build = "%s"\n' "$1" "$2" > "$T/tree/Sources/SpielCore/Version.swift"; }
served() { curl -s "$SPIEL_RELEASES_URL/$1/appcast.xml" | sed -n 's/.*<sparkle:version>\(.*\)<.*/\1/p'; }
stable() { served latest/download; }
dev() { served download/dev-feed; }
# What the build job leaves on a release.
build() {
  local v="$1" b="$2" d="$T/files/$1" sig
  mkdir -p "$d"
  echo "dmg of $v" > "$d/Spiel-$v.dmg"; cp "$d/Spiel-$v.dmg" "$d/Spiel.dmg"
  openssl pkeyutl -sign -inkey "$T/key.pem" -rawin -in "$d/Spiel.dmg" -out "$T/sig"
  sig="$(openssl base64 -A < "$T/sig")"
  cat > "$d/appcast.xml" <<XML
<rss><channel><item>
<sparkle:version>$b</sparkle:version>
<sparkle:shortVersionString>$v</sparkle:shortVersionString>
<enclosure url="$SPIEL_RELEASES_URL/download/v$v/Spiel-$v.dmg" length="1" sparkle:edSignature="$sig"/>
</item></channel></rss>
XML
  gh release upload "v$v" "$d/Spiel-$v.dmg" "$d/Spiel.dmg" "$d/appcast.xml"
}

echo "update bands, against a stand-in for GitHub Releases"
gh release create v2.11.1; build 2.11.1 22
gh release create v2.12.1; build 2.12.1 24
ok "$(stable)" 24 "before bands: the newest release is what every copy reads"

version 2.13.0 25
gh release create v2.13.0 --prerelease
ok "$(stable)" 24 "a Dev release just published, with no files yet, leaves the Stable feed alone"
ok "$(bands guard v2.13.0)" ok "the first Dev release passes the guard with no Dev feed there yet"
build 2.13.0 25
ok "$(bands dev-feed v2.13.0)" ok "the Dev feed is created"
ok "$(stable)/$(dev)" 24/25 "a Dev release reaches Dev and not Stable"
ok "$(gh release view dev-feed --json isPrerelease --jq .isPrerelease)" true "the Dev feed is a pre-release, so it can never be latest"
ok "$(bands guard v2.13.0)$(says 'already has its build')" refusedyes "a finished release is never built again"

version 2.13.1 26
gh release create v2.13.1
ok "$(stable)" "" "a release published without --prerelease takes the Stable feed away…"
ok "$(bands guard v2.13.1)" ok "…the guard accepts it as a Dev release"
ok "$(stable)" 24 "…and Stable is what it was"
ok "$(gh release view v2.13.1 --json isPrerelease --jq .isPrerelease)" true "…and it is a pre-release"
ok "$(bands check-dev v2.13.1)" ok "a pre-release may get its files"
build 2.13.1 26; bands dev-feed v2.13.1 > /dev/null
ok "$(bands check-dev v2.13.1)$(says 'already has its build')" refusedyes "a build job run again can't replace the files of a finished release"
ok "$(stable)/$(dev)" 24/26 "Dev moves on, Stable stays"
ok "$(bands dev-feed v2.13.0)/$(dev)" ok/26 "repeating an older release's last step leaves Dev on the newer one"

version 2.13.1 26; gh release create v2.13.2 --prerelease
ok "$(bands guard v2.13.2)$(says 'not newer than Dev')" refusedyes "a build number Dev already has is refused"

ok "$(bands dev-feed v2.13.1)$(says 'ok: ')" okyes "the Dev feed step again: checks the public address before saying OK"
: > "$FAKE_GITHUB/unserved"
ok "$(bands dev-feed v2.13.1)$(says 'does not serve the expected file')" refusedyes "…and fails while that address does not serve it"
rm "$FAKE_GITHUB/unserved"

before="$(shasum -a 256 "$FAKE_GITHUB"/assets/v2.13.0/*)"
: > "$FAKE_GITHUB/calls.log"
ok "$(bands promote 2.13.0)" ok "a Dev version older than the newest is promoted"
ok "$(stable)/$(dev)" 25/26 "Stable gets it, Dev keeps the newer one"
ok "$(shasum -a 256 "$FAKE_GITHUB"/assets/v2.13.0/*)" "$before" "its files are the same, byte for byte"
ok "$(curl -s "$SPIEL_RELEASES_URL/latest/download/Spiel.dmg")" "dmg of 2.13.0" "the website and Gumroad link downloads it"
ok "$(grep -cE '^release (upload|create)' "$FAKE_GITHUB/calls.log" || true)" 0 "promoting uploads nothing"
ok "$(bands promote v2.13.0)/$(stable)" ok/25 "promoting it again is harmless"
ok "$(bands guard v2.13.0)$(says 'already has its build')" refusedyes "a promoted version is never built again"
ok "$(bands promote 2.12.1)$(says 'Stable never goes back')/$(stable)" refusedyes/25 "Stable never goes back to an older version"
ok "$(bands promote 2.13.1)/$(stable)/$(dev)" ok/26/26 "promoting the newest puts both bands on it"

version 2.14.0 27; gh release create v2.14.0 --prerelease
ok "$(bands promote 2.14.0)$(says 'its release did not finish')/$(stable)" refusedyes/26 "a release without its files is not promoted"
build 2.14.0 27
echo tampered | tee "$FAKE_GITHUB/assets/v2.14.0/Spiel.dmg" > "$FAKE_GITHUB/assets/v2.14.0/Spiel-2.14.0.dmg"
ok "$(bands promote 2.14.0)$(says 'does not match the signature')/$(stable)" refusedyes/26 "a DMG that is not the signed one is not promoted"
cp "$T/files/2.14.0/"*.dmg "$FAKE_GITHUB/assets/v2.14.0/"
cp "$T/files/2.13.1/appcast.xml" "$FAKE_GITHUB/assets/v2.14.0/"
ok "$(bands promote 2.14.0)$(says 'is not for 2.14.0')" refusedyes "another version's appcast is not promoted"
cp "$T/files/2.14.0/appcast.xml" "$FAKE_GITHUB/assets/v2.14.0/"

# Two releases with one build number, both past the guard before either was built.
version 2.15.0 30; gh release create v2.15.0 --prerelease
ok "$(bands guard v2.15.0)" ok "a release passes the guard…"
version 2.15.1 30; gh release create v2.15.1 --prerelease
ok "$(bands guard v2.15.1)" ok "…and so does another with the same build number, as nothing is built yet"
version 2.15.0 30; ok "$(bands check-dev v2.15.0)" ok "the first gets its files"
build 2.15.0 30
version 2.15.1 30
ok "$(dev)/$(bands check-dev v2.15.1)$(says "not newer than v2.15.0's build 30")" 26/refusedyes "the second is refused before its upload, though Dev doesn't show the first yet"
version 2.14.9 31; gh release create v2.14.9 --prerelease
ok "$(bands guard v2.14.9)$(says 'not a higher version')" refusedyes "a lower version with a higher build is refused"
ok "$(bands check-newer v2.15.0)$(says 'not a higher version')" refusedyes "release.sh --publish: a version that was already built is refused before it is created"
bands dev-feed v2.15.0 > /dev/null; bands promote 2.15.0 > /dev/null
build 2.15.1 30
ok "$(bands promote 2.15.1)$(says 'has the same build 30')/$(gh release view --json tagName --jq .tagName)" refusedyes/v2.15.0 "another version with Stable's build is not promoted"
ok "$(bands dev-feed v2.15.1)$(says 'another release with the same build')" refusedyes "…nor put on Dev"
ok "$(bands promote 2.15.0)/$(stable)" ok/30 "promoting the one on Stable again stays harmless"

echo "two releases published without --prerelease at once, neither built"
version 2.16.0 32; gh release create v2.16.0
gh release create v2.16.1
ok "$(bands guard v2.16.0)/$(stable)" ok/30 "the first guard goes back to the finished Stable release, not to the other unfinished one"
version 2.16.1 33
ok "$(bands guard v2.16.1)/$(stable)" ok/30 "so does the second"
ok "$(gh release view --json tagName --jq .tagName)" v2.15.0 "GitHub's latest is the finished one"

echo "300 newer releases of something else (more than any one list)"
python3 - "$FAKE_GITHUB/state.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
s["releases"] += [{"tagName": f"ios-v9.0.{i}", "isDraft": False, "isPrerelease": True, "name": "x"} for i in range(300)]
json.dump(s, open(sys.argv[1], "w"))
PY
ok "$(gh release list --limit 200 --json tagName --jq '.[].tagName' | grep -c '^v' || true)" 0 "the stand-in's list stops at its limit, like GitHub's"
version 2.16.0 30
ok "$(bands check-dev v2.16.0)$(says 'not newer than Dev')" refusedyes "Dev's build is still found"
version 2.16.0 32
ok "$(bands check-dev v2.16.0)" ok "a newer version still passes"
build 2.16.0 32
ok "$(bands dev-feed v2.16.0)/$(dev)" ok/32 "the Dev feed is found, not created again"
version 2.16.2 34; gh release create v2.16.2
ok "$(bands guard v2.16.2)/$(stable)" ok/30 "a forgotten --prerelease still goes back to Stable"

for bad in latest 2.14 '2.14.0; true' dev-feed; do ok "$(bands promote "$bad")" refused "'$bad' is not a version"; done
ok "$(bands guard ios-v0.6.1-2)" refused "an iPhone tag is refused"
ok "$(bands promote 9.9.9)" refused "a version that was never released is refused"
gh release edit v2.14.0 --latest --prerelease=false
ok "$(bands check-dev v2.14.0)$(says 'would put it on Stable')" refusedyes "nothing is uploaded to a full release"
gh release edit v2.14.0 --prerelease; gh release edit v2.15.0 --latest

version 2.17.0 40; gh release create v2.17.0 --prerelease
ok "$(bands guard v2.17.0)" ok "(this release is fine while GitHub answers)"
ok "$(FAKE_GH_FAIL=repos/morehavoc/spiel/releases/tags/dev-feed bands guard v2.17.0)$(says 'could not look up dev-feed')" refusedyes "failing to look up the Dev feed is not read as 'there is none'"
for call in api view download; do
  ok "$(FAKE_GH_FAIL=$call bands guard v2.17.0)" refused "GitHub failing on '$call' stops the guard"
  ok "$(FAKE_GH_FAIL=$call bands promote 2.16.0)" refused "GitHub failing on '$call' is reported by promote"
done

echo "a promote that fails before or after Stable moved"
moved='Stable already points at 2.18.0'
latest() { gh release view --json tagName --jq .tagName; }
version 2.18.0 41; gh release create v2.18.0 --prerelease; build 2.18.0 41
was="$(latest)"
echo tampered > "$FAKE_GITHUB/assets/v2.18.0/Spiel.dmg"
ok "$(bands promote 2.18.0)$(grep -c 'Stable already\|names' "$T/out" || true)/$(latest)" "refused0/$was" "refused before Stable moved: doesn't say it did"
cp "$T/files/2.18.0/Spiel.dmg" "$FAKE_GITHUB/assets/v2.18.0/"
ok "$(FAKE_GH_FAIL=edit bands promote 2.18.0)$(says "still names $was as latest")$(grep -c "$moved" "$T/out" || true)/$(latest)" "refusedyes0/$was" "GitHub refuses the change: says Stable is where it was"
ok "$(FAKE_GH_FAIL=tagName bands promote 2.18.0)$(says 'Could not look up whether Stable moved to 2.18.0')$(grep -c "$moved" "$T/out" || true)" refusedyes0 "Stable can't be looked up afterwards: says it doesn't know"
# Back to before, for each way it can fail once Stable has moved.
back() { gh release edit v2.18.0 --prerelease; gh release edit "$was" --latest; }
back
ok "$(FAKE_GH_FAIL_AFTER=edit bands promote 2.18.0)$(says "$moved")/$(latest)" refusedyes/v2.18.0 "the change was made but GitHub answered with an error: says Stable moved"
back; : > "$FAKE_GITHUB/unserved"
ok "$(bands promote 2.18.0)$(says 'does not serve the expected file')$(says "$moved")$(says 'run Promote to Stable again with 2.18.0')/$(latest)" refusedyesyesyes/v2.18.0 "the public address doesn't serve it yet: fails, says Stable moved and what to do"
ok "$(GITHUB_ACTIONS=true bands promote 2.18.0)$(says "::error::$moved")" refusedyes "…also on the run's page on GitHub, and when run again too early"
rm "$FAKE_GITHUB/unserved"; back
ok "$(FAKE_GH_FAIL=upload bands promote 2.18.0)$(says "$moved")/$(stable)/$(dev)" refusedyes/41/32 "Stable is fine but the Dev feed can't be written: says Stable moved"
files="$(shasum -a 256 "$FAKE_GITHUB"/assets/v2.18.0/*)"
ok "$(bands promote 2.18.0)$(grep -c "$moved" "$T/out" || true)/$(stable)/$(dev)" ok0/41/41 "run again: finishes what was left"
: > "$FAKE_GITHUB/calls.log"
ok "$(bands promote 2.18.0)/$(stable)/$(dev)/$(grep -cE '^release (upload|create)' "$FAKE_GITHUB/calls.log" || true)" ok/41/41/0 "…and once more: nothing left to do, nothing uploaded"
ok "$(shasum -a 256 "$FAKE_GITHUB"/assets/v2.18.0/*)" "$files" "its files are the same throughout"

echo; echo "$((checks - failures))/$checks checks passed"
[ "$failures" = 0 ]
