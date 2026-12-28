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

for bad in latest 2.14 '2.14.0; true' dev-feed; do ok "$(bands promote "$bad")" refused "'$bad' is not a version"; done
ok "$(bands guard ios-v0.6.1-2)" refused "an iPhone tag is refused"
ok "$(bands promote 9.9.9)" refused "a version that was never released is refused"
gh release edit v2.14.0 --latest --prerelease=false
ok "$(bands check-dev v2.14.0)$(says 'would put it on Stable')" refusedyes "nothing is uploaded to a full release"
gh release edit v2.14.0 --prerelease; gh release edit v2.13.1 --latest

version 2.14.1 28; gh release create v2.14.1 --prerelease
for call in list view download; do
  ok "$(FAKE_GH_FAIL=$call bands guard v2.14.1)" refused "GitHub failing on '$call' stops the guard"
  ok "$(FAKE_GH_FAIL=$call bands promote 2.14.0)" refused "GitHub failing on '$call' is reported by promote"
done

echo; echo "$((checks - failures))/$checks checks passed"
[ "$failures" = 0 ]
