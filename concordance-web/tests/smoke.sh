#!/bin/sh
# Smoke test for a built image: writes the sample Reading folder with the
# image's own LuaJIT and plugin code, starts the app on it, and checks the
# import and every page.
#
#   concordance-web/tests/smoke.sh [image]     (default: concordance-web)
set -eu

image=${1:-concordance-web}
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/osw-smoke.XXXXXX")
name="osw-smoke-$$"
port=${SMOKE_PORT:-18080}

cleanup() {
    docker rm -f "$name" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A page's text. A page that can't be fetched ends the script, so a check
# that something isn't on a page can't pass because there was no page.
page() {
    curl -sf "$base$1" || { echo "smoke: $1 couldn't be fetched" >&2; docker logs "$name" >&2; return 1; }
}

# The first link to a book or cover on a page: link <page> <book|cover>
link() {
    body=$(page "$1") || return 1
    found=$(printf '%s\n' "$body" | grep -o "/$2/[0-9a-f]\{32\}" | head -1)
    [ -n "$found" ] || { echo "smoke: no $2 on $1" >&2; return 1; }
    echo "$found"
}

# The fixture, written inside the image (it has LuaJIT, zstd and the plugin's modules).
docker run --rm --user "$(id -u):$(id -g)" -v "$here:/tests:ro" -v "$work:/work" \
    -e LUA_PATH="/opt/concordance-web/ingest/?.lua;;" \
    "$image" luajit /tests/make_fixture.lua /work/Reading
chmod -R a+rX "$work"

docker run -d --name "$name" -p "127.0.0.1:$port:8080" -v "$work/Reading:/data/reading:ro" \
    -v "$here:/tests:ro" "$image" >/dev/null

base="http://127.0.0.1:$port"
i=0
until curl -sf "$base/status" | grep -q '23 highlights'; do
    i=$((i + 1))
    if [ "$i" -gt 60 ]; then
        echo "smoke: data never appeared" >&2
        curl -s "$base/status" | sed -n '/<main/,/<\/main>/p' | sed 's/<[^>]*>//g' | grep -v '^\s*$' >&2 || true
        ls -lR "$work/Reading" >&2
        docker logs "$name" >&2
        exit 1
    fi
    sleep 1
done

book=$(link /books book)
fail=0
for path in / /books "$book" "$book/highlights.md" /highlights "/highlights?q=whale" /stats "/stats?year=all" \
            /collections /authors /series /tags "/books?author=Jane%20Austen" /versions /status /health; do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$base$path")
    echo "$code $path"
    [ "$code" = 200 ] || fail=1
done
# Cloud books (a catalog book's key): never listed as a file.
cloud="/book/uuid:1a2b3c4d-0000-4000-8000-000000000009"
if curl -sf "$base$cloud" | grep -q 'No device has a file of this book'; then
    echo "200 $cloud (a book only its catalog key knows)"
else
    echo "smoke: $cloud doesn't show as a book without files" >&2
    fail=1
fi
moby=$(link "/books?q=Moby" book)
for path in /versions "$moby"; do
    body=$(page "$path")
    if printf '%s\n' "$body" | grep -q 'uuid:'; then
        echo "smoke: a catalog book's key shown as a file on $path" >&2
        fail=1
    fi
done
if curl -sf "$base$moby" | grep -q 'Files <span class="count">2</span>'; then
    echo "200 $moby (two files, its catalog key not counted)"
else
    echo "smoke: $moby doesn't list its two files" >&2
    fail=1
fi
# The version at the bottom of every page: the Concordance release's.
version=$(sed -n 's/^ *version = "\([0-9][0-9.]*\)".*/\1/p' "$(dirname "$0")/../../concordance.koplugin/_meta.lua")
if curl -sf "$base/" | grep -q "Concordance web $version<"; then
    echo "200 version $version shown"
else
    echo "smoke: version $version not shown at the bottom of the page" >&2
    fail=1
fi
# Plugin versions on the status page, the Pixel's Concordance marked as behind.
status=$(curl -sf "$base/status")
if echo "$status" | grep -q 'Athenæum 0.9.6' && echo "$status" | grep -q 'class="behind"[^>]*>Concordance 0.2.2<' \
    && echo "$status" | grep -q 'ZenOS 4.3.1' && echo "$status" | grep -q '>KOReader 2025.10-58<' \
    && echo "$status" | grep -q 'class="behind"[^>]*>KOReader 2025.10<'; then
    echo "200 plugin versions shown"
else
    echo "smoke: plugin versions not shown on the status page, or the older one not marked" >&2
    fail=1
fi
# Versions: the two files of Pride and Prejudice, joined by their UUID, with different texts.
versions=$(curl -sf "$base/versions")
if echo "$versions" | grep -q '1a2b3c4d-0000-4000-8000-000000000001' && echo "$versions" | grep -q '2 texts'; then
    echo "200 versions listed"
    if echo "$versions" | grep -q 'class="level-title"'; then
        echo "200 file joined by title listed"
    else
        echo "versions: Frankenstein's older copy not joined by title" >&2; fail=1
    fi
    if echo "$versions" | grep -q 'class="level-id"'; then
        echo "200 files sharing only the book ID grouped"
    else
        echo "versions: Pride and Prejudice's editions not grouped by book ID" >&2; fail=1
    fi
    if echo "$versions" | grep -q 'Matched to its catalog book by Athenæum'; then
        echo "200 file linked by Athenaeum listed"
    else
        echo "versions: Moby-Dick's PDF not joined through its link" >&2; fail=1
    fi
else
    echo "versions: Pride and Prejudice's files not listed" >&2; fail=1
fi
# Covers: a stand-in CWA server inside the container, set up through the settings form.
docker exec -d "$name" python3 /tests/fake_cwa.py 8790
i=0
until docker exec "$name" python3 -c 'import socket; socket.create_connection(("127.0.0.1", 8790), 1)' 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt 30 ]; then echo "smoke: the stand-in CWA server never started" >&2; exit 1; fi
    sleep 1
done
# Forms need the token of a page, and its cookie.
jar="$work/cookies"
token=$(curl -sf -c "$jar" "$base/settings" | sed -n 's/.*name="form_token" value="\([0-9a-f]*\)".*/\1/p' | head -1)
saved=$(curl -s -b "$jar" --data-urlencode "form_token=$token" -o /dev/null -w '%{redirect_url}' -X POST -H 'Sec-Fetch-Site: same-origin' \
    -d 'cwa_url=http://127.0.0.1:8790/opds&cwa_username=reader&cwa_password=secret&action=save' "$base/settings")
case "$saved" in *notice=Connected*) echo "200 settings saved" ;; *) echo "settings: $saved" >&2; fail=1 ;; esac
cross=$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Sec-Fetch-Site: cross-site' -d 'action=remove' "$base/settings")
[ "$cross" = 403 ] && echo "403 cross-site post refused" || { echo "cross-site post: $cross" >&2; fail=1; }
bare=$(curl -s -o /dev/null -w '%{http_code}' -d 'action=remove' "$base/settings")
[ "$bare" = 403 ] && echo "403 post without a token refused" || { echo "post without a token: $bare" >&2; fail=1; }
i=0
until curl -sf "$base/books" | grep -q 'class="cover"'; do
    i=$((i + 1))
    if [ "$i" -gt 30 ]; then echo "smoke: no covers matched" >&2; fail=1; break; fi
    sleep 1
done
cover=$(link /books cover)
ctype=$(curl -s -o /dev/null -w '%{content_type}' "$base$cover")
[ "$ctype" = image/png ] && echo "200 $cover" || { echo "cover $cover: $ctype" >&2; fail=1; }
# Tags and series: from the catalog (entries, Calibre-Web's entry text, series
# feeds) and from KOReader's own metadata (Middlemarch).
has() { # page, text, what it shows
    if curl -sf "$base$1" | grep -qF -- "$2"; then echo "200 $3"; else echo "$1: no \"$2\" ($3)" >&2; fail=1; fi
}
lacks() {
    body=$(page "$1")
    if printf '%s\n' "$body" | grep -qF -- "$2"; then echo "$1: \"$2\" shouldn't be there ($3)" >&2; fail=1; else echo "200 $3"; fi
}
has /tags 'href="/books?tag=Gothic"' "catalog tag listed"
has /tags 'href="/books?tag=Victorian"' "KOReader keyword listed"
lacks /tags 'Upstairs' "custom column not taken as a tag"
has /series 'Gothic Classics' "series from the series feeds"
has /series 'Sea Stories' "series from the entry text"
has /series 'Penguin Classics' "series set in KOReader"
has /authors 'href="/books?author=Jane%20Austen"' "authors listed"
has "/books?tag=gothic" 'Frankenstein' "books by tag"
lacks "/books?tag=gothic" 'Moby' "only books with the tag"
has "/books?series=Penguin%20Classics" 'Penguin Classics #2' "series number from KOReader"
has "/books?series=Penguin%20Classics" 'title="Read: 37%"' "synced reading progress"
moby=$(link "/books?q=moby" book)
has "$moby" 'Call me Ishmael.' "description from the entry text"
lacks "$moby" 'TAGS:' "entry text's tag line not in the description"
has "$moby" 'Sea Stories #1' "series number from the entry text"

if [ "$fail" != 0 ]; then
    docker logs "$name" >&2
    exit 1
fi
echo "smoke: ok"
