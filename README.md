<img src="assets/logos/concordance.svg" width="64" alt="">

# Concordance

A KOReader plugin that keeps settings, reading statistics, highlights,
bookmarks, book status, collections and history the same on every device,
through your own WebDAV (or Dropbox) server, plus **Concordance web**, a web
app that shows what Concordance keeps on the server: books, highlights,
reading statistics.

| | Docs |
| --- | --- |
| **Concordance** (`concordance.koplugin`) | [README](concordance.koplugin/README.md) |
| **Concordance web** (`concordance-web/`) | [README](concordance-web/README.md) |

See the [user guide](USER_GUIDE.md), which also covers using Concordance
with [Athenæum](https://github.com/spfenwick/athenaeum).

## Installing the plugin

Download `concordance.koplugin.zip` from
[Releases](https://github.com/spfenwick/concordance/releases), unzip it
into KOReader's `plugins/` folder and restart KOReader. After that it
updates itself: Tools → Concordance → Check for updates, or Automatic
updates (once a day, asking first by default).

## Concordance web

The image is `ghcr.io/spfenwick/concordance-web` (amd64 and arm64),
released with the plugin. Run it on the machine that holds Concordance's
WebDAV files; it only reads them.

```sh
docker run -d --name concordance-web -p 8080:8080 -e TZ=Pacific/Auckland \
  -v /srv/webdav/KOReader/Reading:/data/reading:ro -v concordance-web-cache:/cache \
  ghcr.io/spfenwick/concordance-web:latest
```

Then open `http://<server>:8080`. Mount your server's
`<folder on server>/Reading` (by default `KOReader/Reading`) at
`/data/reading`. Set `WEB_USERNAME` and `WEB_PASSWORD` to require a
password.

| Tag | |
| --- | --- |
| `latest` | The newest release |
| `X.Y.Z` | Released with Concordance X.Y.Z, built with its code |
| `sha-<commit>` | Each release's commit |

[concordance-web/README.md](concordance-web/README.md) has the full
settings, a `compose.yaml` and what each page shows.

## Development

```sh
scripts/test.sh                   # quick tests: syntax, the updater, settings sync
scripts/test-concordance.sh       # statistics and highlights tests (LuaJIT, rclone)
concordance-web/tests/smoke.sh    # the web image (see concordance-web/README.md)
```

Releases: see [RELEASING.md](RELEASING.md).

Concordance moved here from
[spfenwick/koreader-stuff](https://github.com/spfenwick/koreader-stuff),
with its history; releases up to then, and Concordance web images tagged
`web-X.Y.Z` and `concordance-X.Y.Z`, are from there.

## License

AGPL-3.0, the same as KOReader.
