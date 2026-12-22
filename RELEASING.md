# Releasing Concordance

A release is the plugin and Concordance web together, from one commit, with
one version: `version` in `concordance.koplugin/_meta.lua`, tagged `vX.Y.Z`.
Installed copies of the plugin update themselves from the releases with its
updater (`concordance/updatecore.lua`): once a day when online (off /
notify / install, in its menu), or on "Check for updates".

## Publishing a release

1. Set `version` in `concordance.koplugin/_meta.lua` (semantic versioning:
   the updater only installs a higher version).
2. Commit and push to main. A push to main whose version has no `vX.Y.Z`
   release yet releases it, tagging the commit pushed.

To release without a push to main (or again after a failed run): push the
tag `vX.Y.Z` yourself, or run Actions → "Release" → Run workflow on main.

The workflow (`.github/workflows/release.yml`):

1. checks the tag matches `_meta.lua` (or that the version isn't released
   yet);
2. runs the tests (`.github/workflows/ci.yml`: `scripts/test.sh`,
   `scripts/test-concordance.sh`, and the web image built and smoke-tested);
3. builds the web image for amd64 and arm64 and pushes it as
   `ghcr.io/<owner>/concordance-web:X.Y.Z`, `:latest` and `:sha-<commit>`;
4. zips `concordance.koplugin` (without its `.md` docs) and publishes it with a `plugin.json`
   (version, URL, SHA-256) on the release `vX.Y.Z`;
5. last, copies `plugin.json` to the rolling release `concordance`
   (`releases/download/concordance/plugin.json`). The updater only reads
   that file, so a release is visible to devices only once its zip is up.

Every push to main runs the tests, released or not; other branches and pull
requests run them with `ci.yml`.

Concordance web shows the release's version at the bottom of every page
(read from `_meta.lua`). It no longer has a version of its own.

## The updater

`concordance/updatecore.lua` started as the updater shared by the plugins
in spfenwick/koreader-stuff; Concordance now keeps its own copy, and
Athenæum its own. Its module name stays Concordance's own, since plugins
share Lua's module cache.

It only installs a zip from
`https://github.com/spfenwick/concordance/releases/download/`, whatever
`plugin.json` says. If the repository is renamed, installed copies still
expect the old name: keep it in `plugin.json`'s URL (`release.yml` takes it
from `$GITHUB_REPOSITORY`; GitHub redirects the old one) until
every device has a version that knows the new one.

## On devices

- Copies installed from spfenwick/koreader-stuff look for updates there, so
  the first release from this repository is installed by hand.
- Concordance's settings sync never syncs its own folder or Knuth–Plass's
  (even if `sync.txt` lists them): the sync and the updater would both
  write them (`Engine.SELF_UPDATING` in `concordance/settings/engine.lua`).
  Athenæum's isn't on that list, so don't list it in `sync.txt`.
