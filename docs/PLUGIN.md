<img src="../assets/logos/concordance.svg" width="64" alt="">

# Concordance (concordance.koplugin)

Keeps KOReader the same on several devices, through a Dropbox or WebDAV
server set up in KOReader's Cloud storage (one server for everything):

- **Settings**, and the plugins, patches, dictionaries, fonts and style
  tweaks you choose. See [SETTINGS.md](SETTINGS.md).
- **Reading statistics**. See [STATISTICS.md](STATISTICS.md).
- **Highlights, notes and page bookmarks**. See
  [STATISTICS.md](STATISTICS.md#highlights-and-bookmarks).
- **Book status, rating, review, custom metadata, handmade table of
  contents, collections and favorites, and the reading history**, with
  highlights. See
  [STATISTICS.md](STATISTICS.md#book-status-and-details).
- **Book identity** (which files are the same book), with highlights:
  a book's status, rating, review and custom metadata are shared
  by every version of its file, and its highlights, bookmarks and handmade
  table of contents by every version with the same text. See
  [STATISTICS.md](STATISTICS.md#book-identity).
- **Reading progress across versions of a book**: with KOReader's own
  Progress sync enabled, a book opened in one version of its file gets the
  newest position saved from any version with the same text. See
  [IDENTITY.md](IDENTITY.md#progress-level-2).

It was called OmniSync.

## Install

1. Copy `concordance.koplugin` into KOReader's `plugins/` folder and restart
   KOReader. Statistics need the Reading statistics plugin enabled.
2. Add your server in Cloud storage (file browser → Cloud storage), if it
   isn't there already: Dropbox or WebDAV.
3. Open the file browser: the setup wizard (`concordance/quickstart.lua`,
   with `quickstartcore.lua`, the same file as Athenæum's) asks for the
   Dropbox or WebDAV server, checking that it answers, the folder on it
   and what to sync. It runs at the first start while no server is chosen, unless
   Athenæum is installed: then Athenæum's wizard runs these steps after
   its own. Nothing is saved until Finish, which starts the first sync.
   Tools → Concordance → Server → **Set up…** runs it again. Or by hand:
   Tools → Concordance → Server: choose it. Nothing syncs until a server
   is chosen, even with one in Cloud storage. A WebDAV server is
   remembered by its address and username (never the password; a login
   written into the address is left out of it), so use
   the same address and username on every device; a device that reaches
   the server at another address (a LAN address on one, a domain on
   another) doesn't find it. Renaming the server in Cloud storage is fine.
   If the address changes and a server with the old name is there,
   Concordance asks whether to use it, naming both addresses. A Dropbox
   server is remembered by its name in Cloud storage (its address there is
   the app's key and secret, which Concordance never saves or shows), so
   give it the same name on every device. (Older versions remembered WebDAV
   servers by name too: such a choice is filled in with the address and
   username at the next start, the same on every device, so settings sync
   sees no conflict.)
4. Tools → Concordance → Folder on server: `/KOReader` unless you change it.
   It's relative to the server's address (for Dropbox, to what its app can
   see: the whole Dropbox, or the app's own `Apps/<app name>/` folder); the
   folder set for the server in Cloud storage isn't used. Use the same server and folder on every device.
5. For settings, list what to sync in `settings/concordance/sync.txt`
   (see [SETTINGS.md](SETTINGS.md)).

## Menu

Tools → Concordance, in both the file browser and the reader:

- **Server: *name*** → **Set up…** (the setup wizard), the Dropbox and
  WebDAV servers in Cloud storage to choose from, then **Folder on server**.
- **What to sync: *all*** → **Reading statistics**, **Highlights, notes
  and bookmarks**, **Book status, collections and history** (status,
  rating, review, metadata, the handmade table of contents, hidden flows,
  collections and favorites, the reading history, the progress
  percentage), each on unless you turn it off. The place in a book is left
  to KOReader's progress sync (BOOKDATA.md, Reading position). Each applies to every sync, automatic or asked for. The row
  says what's on. When KOReader's Reading statistics plugin is off, its item
  says so: statistics aren't synced until it's on. With highlights synced
  and KOReader's "Export annotations on book closing" on, Concordance warns
  once per session when a book opens, and Status says so too: the import
  that goes with that export deletes highlights that aren't in the
  exported file.
- **Status: synced *when*** (or what's wrong): opens the Status page, an
  overview (last syncs and errors, problems since KOReader started, see
  below), then the server and folders, devices seen and this device's ID,
  and a section each for statistics, highlights, book details and book
  versions (what was sent and received, what's waiting). Its **Sync now**
  syncs what's on in What to sync.
- **Removed highlights waiting for you** (only while there are some):
  highlights and bookmarks removed in bulk on this device, waiting for you
  to say whether to remove them everywhere.
- **Settings sync** → **Start a list of what to sync…** (only while this
  device has no `sync.txt`, or one that names nothing: gestures, style
  tweaks, and ZenOS's and Athenæum's settings when they're there), **Sync
  now**, **Preview changes** (what would change), **Log**, and **Discard pulled settings waiting for a restart** (only while
  there are some; see [SETTINGS.md](SETTINGS.md#moving-to-another-server)).
- **More** → **Turn on Wi-Fi for automatic syncs** (off by default),
  **Troubleshooting** → **Rebuild from server** (imports every device's
  files again; nothing is deleted), **Reset device ID** (for a device
  restored from a backup of another one).
- **Updates (*version*)** → **Check for updates** and **Automatic updates**
  (see Updates).

The syncs are also gestures (General → "Concordance: sync statistics and
highlights", "Concordance: sync settings", "Concordance: sync statistics",
"Concordance: sync highlights and bookmarks").

## When it syncs

Settings only sync when you ask (a settings sync can ask to restart
KOReader).

Statistics, highlights and book data sync automatically (each unless turned off in What to sync): when
a book is opened (only while Wi-Fi is on) or closed, on wake-up, when the network connects, and 20 seconds
after KOReader starts.
Book data also syncs a few seconds after a book's status, rating,
review or metadata is changed on the device (from the file browser, the
book information dialog, the reader's book status page, a metadata editor,
or Athenæum's buttons on a cloud book), while Wi-Fi is on.
Without a network connection an automatic sync is
skipped; nothing is queued, the next sync catches up. "Turn on Wi-Fi for
automatic syncs" makes automatic syncs turn Wi-Fi on the way KOReader's network
settings say. A sync by hand asks to turn on Wi-Fi if needed, and shows the
outcome.

Only one statistics or highlights sync runs at a time. A trigger during a
sync gets exactly one more sync after it. The network part runs in a
background process, so reading isn't interrupted; it's stopped after 3
minutes, keeping what it finished (the next sync carries on).

Changes to highlights are recorded when a book is closed. Changes from
other devices are written into books right after a sync, including books
that aren't open (if they've been opened on that device before), and put
into a book when it's opened, whether or not automatic sync is on.

## On the server

```
<folder on server>/        /KOReader unless changed
  Files/                   settings sync (manifest.tsv, files/ as in KOReader's folder)
  Reading/devices/         statistics, highlights and book data, a folder per device
```

## Where things are kept

In KOReader's `settings/concordance/` folder:

- `settings.lua`: the settings that are the same on every device:
  the server (a WebDAV server's address, username and name, a Dropbox
  server's name; no password: that stays in Cloud storage's
  `cloudstorage.lua`), folder, what to sync (`auto_stats`,
  `auto_annotations`: highlights, `sync_books`: book data, which follows
  `auto_annotations` until set), "Turn on Wi-Fi for
  automatic syncs",
  and `time_limit` (seconds before the network step of a statistics sync is
  stopped, default 180; not in the menu). **Fine to sync**: add
  `/settings/concordance/settings.lua` to `sync.txt`. A synced change takes effect
  at the next start.
- `device.lua`: this device's ID and sync status. Devices sharing it
  would share an ID.
- `state.sqlite3`: what was sent and received, and the merged
  highlights of every book. Safe to delete, at the cost of sending
  everything once more.
- `sync.txt`: settings sync's list of what to sync (see
  [SETTINGS.md](SETTINGS.md)).
- `settings-sync/`: settings sync's state, pulled settings waiting for a
  restart, conflicts and logs.

Settings sync never syncs `device.lua`, `state.sqlite3` or
`settings-sync/`, even if `sync.txt` names them (a sync's log says it
skipped them), so `/settings/concordance/**` there syncs only `settings.lua`
(and the list, which is always synced).

Also: `cache/concordance/` (temporary files, and settings sync's checksums),
and the updater's setting (`concordance_updates` in
`settings.reader.lua`, kept per device).

Logs: messages start with `Concordance:` in KOReader's `crash.log`. Passwords are never logged.

Problems are also shown on screen: when something Concordance relies on in
KOReader or ZenOS is missing or has changed (checked at start and when the
first book is opened, and whenever it's used), or a job on this device fails
with an error. One message covers the problems found together, each problem
is shown once per KOReader session, and Status lists them all. Network
trouble (offline, a server error, a bad file from another device) isn't
shown this way: it's in Status's last error, and in the result of a sync
started from the menu. The code is in `concordance/problems.lua`.

## Updates

Concordance updates itself from this repository's releases
(`concordance/updatecore.lua`). Athenæum checks for its own updates.

- **Check for updates** checks now, and offers to install a new version.
- **Automatic updates**: off, notify (the default: asks first) or install.
  Once a day, when KOReader is already online, Concordance checks.

An update is checked (checksum, complete plugin) before it replaces the
installed one, and takes effect after a restart. Don't also copy this
plugin between devices with settings sync: it never syncs this plugin's
folder, as the two would fight over it.

## Tests

```
scripts/test.sh                    # settings sync, the updater and the Dropbox transport
scripts/test-concordance.sh          # statistics and highlights: unit, integration and plugin tests
scripts/test-concordance.sh unit     # unit tests only
scripts/test-concordance.sh bench    # 5-year benchmark
```

The statistics tests need LuaJIT, libsqlite3, LuaFileSystem and (except the
unit tests) rclone, used as a local WebDAV server. They use KOReader's own
statistics plugin and lua-ljsqlite3 from KOReader's sources: set
`KOREADER_SRC` to a folder with `koreader/` and `koreader-base/` checkouts,
or the script fetches them into `.cache/`, at the commits pinned in
`concordance-web/Dockerfile`. The keep-alive test also needs LuaSocket: a
KOReader emulator build beside this repository, or Debian's `lua-socket`.

A test that lacks what it needs is skipped and says so;
`CONCORDANCE_NO_SKIP=1` makes that a failure, as in CI. The tests' files are
removed afterwards, unless one failed.

Settings sync's lock, for WebDAV servers that ignore `If-Match`, is tested
against rclone too (`tests/test_concordance_settings_dav.lua`, in
`scripts/test-concordance.sh`).

The Dropbox transport is tested against an in-memory Dropbox that answers
as the real one does (`tests/test_concordance_dropbox.lua`, plain LuaJIT,
in `scripts/test.sh`).

See [DESIGN.md](DESIGN.md) for how statistics sync works and why, and
[ANNOTATIONS.md](ANNOTATIONS.md) for highlights and bookmarks.
