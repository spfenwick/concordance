# Book data sync design

Syncing what you set by hand about a book, apart from highlights and
reading progress: its status, rating and review, custom metadata,
handmade table of contents and hidden flows, and the collections it's in
(favorites included). A third stream next to the
statistics and annotations, synced with annotations (same menu item, same
automatic setting). Written against the same KOReader revision as
ANNOTATIONS.md.

Implemented in `concordance/book/format.lua` (properties, segment format),
`concordance/book/store.lua` (merged state, change detection, export and
import) and `concordance/book/sync.lua` (in KOReader: reading and writing
sidecars, the open book).

Not covered: moving the open book to another device's place (KOReader's
progress sync does that; the progress percentage and, with "Sync reading
position" on, the position in closed books are synced, see
[Reading progress](#reading-progress) and
[Reading position](#reading-position)), custom
covers (image files), display settings (font, margins, zoom: they belong
to each device's screen).

## What's synced

Each item is a property of a book (by KOReader's partial MD5, like the
other streams):

| Property | Where KOReader keeps it | Value |
|---|---|---|
| `status` | sidecar `summary.status` | `reading`, `abandoned` (on hold), `complete` |
| `rating` | sidecar `summary.rating` | 1–5 |
| `note` | sidecar `summary.note` | the review |
| `meta.<key>` | `custom_metadata.lua`, `custom_props` | title, authors, series, series_index, keywords, language, description |
| `toc.<kind>` | sidecar `handmade_toc`, `handmade_toc_enabled` | `{ enabled, items }` |
| `flows.<kind>` | sidecar `handmade_flow_points`, `handmade_flows_enabled` | `{ enabled, items }` |
| `coll.<id>` | `settings/collection.lua` | `true`: the book is in collection `<id>` |
| `hist` | `history.lua` | when the book was last opened (epoch seconds) |
| `progress` | sidecar `percent_finished` | how far through the book, 0–1 (rounded to 0.01 %), for display |
| `pos.<kind>` | sidecar `last_xpointer` (rolling) or `last_page` (paging) | the reading position; written only with "Sync reading position" on |

A catalog book with no file on this device (a cloud book) is recorded under
`uuid:<its catalog UUID>` instead: see IDENTITY.md, "Cloud books".

Collections themselves are on a record that isn't a book, MD5
`collections`: `coll.<id>` → `{ "name": … }`. See
[Collections and favorites](#collections-and-favorites).

`<kind>` is `rolling` (EPUB and other reflowable books: positions are
XPointers) or `paging` (PDF, DjVu: page numbers), as for annotations; a
book opened with both engines keeps two lists. In reflowable books the
items' `page` depends on the layout, so it's not sent; KOReader recomputes
it on open.

The status's date (`summary.modified`) isn't a property: it's set to when
the status changed, from the record's time.

## Remote format

`book-NNNNNNNNNN.jsonl.zst` in each device folder, next to `seg-` and
`ann-`, with its own numbering:

```
{"t":"h","format":"statsync-book","v":1,"minor":0,"device":"…","created":…}
{"t":"b","md5":"…","title":"…","authors":"…"}
{"t":"p","md5":"…","prop":"status","upd":…,"dev":"…","v":"complete"}
{"t":"x","md5":"…","prop":"rating","upd":…,"dev":"…"}
{"t":"end","books":n,"records":m}
```

- `p` sets a property, `x` clears it. `upd` is when the change was made,
  `dev` the device that made it.
- Same rules as the other streams: unknown major `v` rejected, unknown
  record types skipped, trailer required, one bad line rejects the file.
  Known properties are validated (a status that isn't one of the three, a
  rating out of range, a TOC item without its position); unknown ones are
  kept and passed on but never applied, so a later version can add some.
- A separate stream rather than new records in annotation segments: older
  versions would mark those segments as seen without reading them, and
  never pick the book data up after upgrading.
- Cost: one more request per device on an ordinary sync (asking for each
  device's next `book-` file).

## Merging

Last writer wins per property, by `(upd, dev, hash)`, clears included, as
for annotations: idempotent, order independent, and a late old record
can't bring back a cleared value.

KOReader keeps no times for these properties, so:

- **A change is dated when it's noticed**: when the book closes, before a
  sync for the open book, or when a changed sidecar is read again.
- **Values a device already had before it first looked at a book are
  older than that**: the summary's properties are dated from
  `summary.modified`, custom metadata from the file's time, the TOC and
  flows 0. They win only over what the merged state lacks or holds older,
  so a device joining late doesn't override what the others sent.
- **"reading" where there was no status is the weakest**: KOReader sets it
  whenever a book without a status is opened. It never beats a status
  from elsewhere. A change from another status to "reading" is a real
  change.
- **A missing status is never a clear.** Every opened book has one.

### Versions of a book

Files that are the same book (they share a UUID, see
[IDENTITY.md](IDENTITY.md)) share status, rating, review and custom
metadata: a book's merged value is the winner across the records of all
its files, by the same rule. The TOC and flows hold positions, so they're
only shared by the files whose positions match (the same body signature,
level 2 in IDENTITY.md): another edition under the same UUID keeps its
own. Changes are still recorded and sent under the book's own MD5; nothing
already on the server changes.

The joined files are kept in `id_groups`, and those with matching
positions in `id_pos`, rebuilt from the identity facts at the end of each
sync. When a group changes, its books' closed-book
writes are looked at again and they count as changed for the open book,
so a link that arrives after the values did needs nothing more.

### Unread

Added in 0.3.4. A cleared status (`x` record for `status`) marks the book
unread: Athenæum's Unread button on a cloud book makes one
(`Identity.setBookState`). KOReader has no unread status; a book without
one is "new". So:

- Closed books get their status removed (the rating and review stay).
- The open book keeps its status: it's being read. The clear is written
  once it's closed, unless it's been changed since.
- Opening a book marked unread is reading it: KOReader's "reading" is then
  recorded as a change made now, later than the clear, instead of being
  the weakest value.
- A sidecar losing its status is still never taken for a clear. Only
  Athenæum's button makes one.
- Older versions (0.3.3 and before) never remove a status: their copies
  keep theirs until opened and changed.

### Reset settings

KOReader's "Reset settings" (and a deleted `.sdr` folder) leaves a sidecar
without a status, rating, review or TOC. That isn't the user clearing them
everywhere: a sidecar without a status, or with KOReader's reset marker
(`docsettings_reset_done`), is looked at as if for the first time. Nothing
is cleared, and the merged values are put back. In the reader, the check is
made when KOReader reads the book's settings (`ReadSettings`), before it
fills in "reading" and removes the reset marker.

## Local changes

- **The open book:** on `ReaderReady` (after KOReader's own setup), on
  close, and before each sync. Values come from the open book: `summary`
  from its settings, the TOC and flows from `ReaderHandMade`, custom
  metadata from its file.
- **Closed books:** before each sync of annotations, the sidecars of books
  in the reading history (and books seen before) are checked by size and
  time (sidecar and custom metadata file); those that changed are read
  again. That catches changes made in the file browser (status, rating,
  review, metadata), by other tools, or by writes from Concordance itself
  (which then compare equal). The first time, every sidecar is read.
  With Athenæum, its library folder's files are checked too: a book never
  opened here isn't in the history, but setting its status or rating from
  the file browser gives it a sidecar. That sidecar has no MD5 (KOReader
  writes one on first open), so the file's partial MD5 is used, the one
  KOReader will give it.
- `book_local` holds what each property was when last looked at (`""` for
  none); a different value is a change, a value gone is a clear (except
  the status, and except after a reset, above).

### Edits in ZenOS's metadata editor

ZenOS writes an edit to an EPUB into the file itself, then removes every
metadata override (title, authors, series...) from the book's custom
metadata file. Read as above, that would be a clear of each of them, sent to
every device, while the edit itself (in the file's text) never syncs.
So while book data can sync (a WebDAV server is set up), Concordance wraps
ZenOS's `editsEmbedded` (`concordance/book/metadatahook.lua`) to answer false:
ZenOS then keeps the edit in custom metadata, as KOReader's book
information dialog does, and it syncs like any other override. Without a
server ZenOS decides as before.

### ZenOS's incognito mode

While ZenOS's incognito mode is on, a book read leaves no trace on the
device: ZenOS doesn't save its settings (`DocSettings.flush`), add it to the
history or record statistics. Concordance follows (`Plugin.incognito()`,
from ZenOS's shared config, `config/manager`): the open book is neither
read nor written (status, rating, review, metadata, TOC and flows here;
highlights and notes in ANNOTATIONS.md's terms), and closed books aren't
written either, since ZenOS would drop the write. Those writes stay to do
and go in at the first sync after incognito mode is turned off. A book
read in incognito mode is never recorded, so the highlights it loses on
closing (ZenOS doesn't save them) aren't taken as deletions later. Opening
a book in incognito mode doesn't start the sync that opening one usually
does.

## Applying merged changes

- **The open book**, on open and after a sync (unless a menu or dialog is
  over the reader: then retried every 2 seconds for 3 minutes, as for
  annotations):
  - status, rating, review: into its `summary` table (KOReader saves it on
    close); the file browser's cached status and rating are updated.
  - custom metadata: its custom metadata file is written as KOReader's book
    information dialog does (a copy of the original props kept, the file
    removed when nothing is customized any more), and the open book's
    title and authors updated. `InvalidateMetadataCache` and
    `BookMetadataChanged` are sent.
  - TOC and flows: `ReaderHandMade`'s lists set, then what KOReader does
    once a book is ready (page numbers, flows, TOC, `UpdateToc`, and for
    flows `InitScrollPageStates`).
- **Closed books** with a known path (from the reading history or an
  earlier open), after each sync: status, rating, review and custom
  metadata are written into the sidecar with `DocSettings`, as the file
  browser's status buttons do, and the file browser's cache for the book
  reset. Before writing, the sidecar is read again and its own changes
  recorded, so a change made meanwhile isn't overwritten. Books without a
  sidecar (never opened on the device) are not written; they get the
  values on first open. The TOC and flows wait for the book to be opened.
  (Annotations are written into closed books the same way: see
  ANNOTATIONS.md.)

## Collections and favorites

Implemented in `concordance/book/coll.lua`, with its queries in
`book/store.lua`. KOReader keeps every collection in one file,
`settings/collection.lua`, by name and by file path. Neither works across
devices (paths differ, names change), so:

- **Membership is a book property**, `coll.<id>` under the book's MD5,
  set (`true`) or cleared, last writer wins as for the rest. Versions of a
  book share it (`BookFormat.isGroupProp`): a book favourited as one
  edition is a favourite as the other.
- **Collections are properties of the `collections` record**: `coll.<id>`
  → `{ name }`, cleared when the collection is removed. MD5 `collections`
  isn't hex, so it can't be a book; older versions keep it as an unknown
  book with unknown properties and pass it on.
- **IDs**: KOReader keys collections by name, so the ID goes into the
  collection's settings in `collection.lua` (`concordance_id`), which
  KOReader keeps and carries over when the collection is renamed.
  Favorites is always `favorites`. A collection without an ID gets the
  first 16 hex digits of its name's MD5, so collections of the same name
  made on two devices before they synced are one; if that ID belongs to a
  collection of another name, it gets a random one.
- **Only membership and names** are synced. The order of books and of
  collections, sorting, filters and connected folders stay each device's
  own (connected folders are paths). A book a connected folder adds is an
  ordinary membership.

Dates, as for the other properties:

- The first time a device looks at its collections, what's in them is as
  old as can be (time 0), so it only adds where the merged state has
  nothing (a union) and never undoes a removal made elsewhere.
- After that, a collection not looked at before, and a book not seen
  before in a collection that was, are changes made now. So a collection
  made again with the name of one removed earlier stays.

When things are looked at and applied:

- **Before each sync** with book data: the books in collections get their
  MD5s (from the book data's known files, a cache by file size and time
  `coll_files`, the sidecar's `partial_md5_checksum`, or computed from the
  file as KOReader does), a chunk per UI tick; then the collections are
  compared with what was seen last time (`book_local`).
- **After the sync**, unless a menu or dialog is open (KOReader's
  collection views keep their own copy and write it when closed; retried
  every 2 seconds for 3 minutes): removals, then renames, then new
  collections, so names freed are free for the others; then books are put
  in and taken out. KOReader allows one collection per name: a collection
  arriving with a name taken here by another is given a free one
  ("Name (2)"), which is then a rename like any other, so every device
  ends up with the same names.
- **When a book is opened**, it's put in the collections it belongs to.
- Books are found where book data knows them (books opened on this device)
  and among books already in collections. A book on this device that's
  never been opened and isn't in a collection is put in its collections
  when it's first opened.
- **A book file gone from this device** isn't a removal from its
  collections (KOReader drops missing files from them): what this device
  saw of that book's collections is forgotten, and when the file comes
  back it's put back in.

Settings sync shouldn't also sync `settings/collection.lua`: the two would
fight over it.

## Reading progress

Added in 0.4.2 (book data format minor 3). The file browser's progress bar
and percentage, ZenOS's "x% Read", Home and Stats show KOReader's
`percent_finished` from the book's sidecar. Syncing it lets a device show how
far you've read elsewhere without opening the book. Moving to the place stays
KOReader's progress sync's (and Concordance's hook into it, IDENTITY.md):
`progress` is never used for a position, and `last_xpointer`/`last_page` are
never written.

What reads `percent_finished` (KOReader `master` and ZenOS `main`/`dev`, not `custom`,
checked 2026-12-01): the file browser, CoverBrowser, screensaver and title
patterns, ZenOS's renderer, Home, Stats and book details (display); ZenOS's
status (`common/book_status.lua`: a book without a status but with a
percentage is "reading", without either "new", which feeds its filters and
To Be Read); and the Wallabag plugin (an article without a status at 100%
is archived on the server at its next sync, also when the 100% came from
another device, as intended). Nothing reads it to set the place.

- **Value**: rounded to 0.01 % (`BookFormat.progressValue`) by division, so it
  survives KOReader saving numbers with 14 digits and reads back the same.
- **Shared by versions with the same text** (`isPositionProp`, level 2):
  a percentage of a different edition isn't this one's.
- **Closed books**: read with the other properties, dated from the sidecar's
  time on a first look. Written after a sync (`percent_finished`) only into
  a book with a status on this device: ZenOS would show a book without one
  as being read. A book here without a status isn't flagged for writing for
  it, so it isn't read again every sync.
- **The open book**: never written (KOReader saves its own on closing). Its
  progress is recorded only once its place has changed since it was opened
  (`BookSync:_openProgress`, against the footer's `percent_finished` at
  `ReaderReady`), by reading or by progress sync moving it. Until then the
  sidecar may hold another device's progress while the book shows this
  device's older place; recording that would send the older place as
  newest. So an unmoved book's progress is noted as this device's copy
  without being a change (`BookStore:applied`), and the merged progress
  goes back into the sidecar after it's closed. Once moved, the place it
  ends at is recorded (moving back to where it opened included), dated now.
- **ZenOS's "mark unread"** removes the status, `percent_finished` and the
  place: a closed sidecar like that (no status, progress, `last_xpointer` or
  `last_page`, no reset marker) sends a clear of `progress` (`clear_ok` in
  `BookStore:observe`), which removes `percent_finished` on other devices
  (their status and place stay). The status still isn't cleared (see
  [Unread](#unread)). KOReader's "Reset settings" keeps the place and leaves
  its marker: nothing is cleared.
- **Cloud books**: `Identity.bookState` gives `progress`, the latest from any
  version of the book, only with a status; Athenæum hands it to ZenOS's
  book source status hook.
- Concordance web (0.4.4) shows the newest synced progress from any of a
  book's files, none after a clear, and the furthest page in the statistics
  only for books no device has sent progress for.

## Reading position

Added in 0.4.5 (book data format minor 4), behind a setting, **Sync reading
position** (`sync_position` in the shared settings: on unless false; it
was off by default when it was added). With it
on, a book that isn't open gets the place reached on another device, so it
opens there, also offline or without a progress sync server.

KOReader's progress sync is unchanged: it pushes while reading, and once a
book is open it moves to its server's place (or asks) whenever that
differs, treating any server place as newer than the book just opened
(`last_page_turn_timestamp` is 0 then). So the book ends where it does
today; what changes is where it starts:

- Server and Concordance have the same place: no prompt, no jump (today it
  moves there from this device's older place).
- The server's place is older than Concordance's (read offline, Concordance
  synced first): it opens at the newer place, then moves back to the
  server's, or asks "Sync to latest location" for an older one. Declining keeps
  the newer place.
- Offline when opening, or progress sync's "sync forward" off: the newer place.

Rules:

- **`pos.rolling`** is an XPointer, **`pos.paging`** a page number (≥ 1). A
  sidecar's `last_xpointer` comes first (reflowable books keep it).
- **Recorded with the progress, whatever the setting**: same moments, same
  times (closed books: read with the rest, dated from the sidecar's time on
  a first look; the open book: once moved, as for the progress). So turning
  the setting on uses what the other devices already sent. A device's
  missing position is never a clear.
- **Shared by versions with the same text** (`isPositionProp`, level 2).
- **Written only into closed books**, only with the setting on, only into a
  book with a status (as the progress), and never cleared: ZenOS's "mark
  unread" clears the progress, and the book keeps its place.
- **Only when it's as new as the progress** (`BookSync:_positionCurrent`):
  recorded by the same device, or later. A device before 0.4.5 sends
  progress without a position, so the position from an earlier reading
  would be behind it; the book then keeps its own place.
- Not a closed-book property (`CLOSED_PROPS`): a position changes with the
  progress, whose change flags the book for writing. So turning the setting
  on writes a book's place at its next progress change, not at once.
- The open book is never written (KOReader saves its own place on closing),
  and opening a book doesn't send its place unless it moves.
- Older versions keep `pos.*` records and pass them on but never apply them.

Not checked: whether an XPointer written by a device with a different CRE
DOM version (`cre_dom_version`) resolves; progress sync has the same
exposure.

## Reading history

Implemented in `concordance/book/hist.lua`, with its query in `book/store.lua`
(`history()`). KOReader keeps the history in `history.lua`: a list of
`{ time, file }`, newest first, by full path, at most `history_size`
entries (500). It also uses it for the file it reopens on startup
(`lastfile`, the first entry whose file exists) and touches each opened
file's access time ("sort by last read").

- **The property is `hist`**, the time the book was last opened, under the
  book's MD5. Both the value and the record's `upd` are that time, so the
  latest opening wins wherever it was recorded; the usual tie-break
  applies. Versions of a book share it (`GROUP_PROPS`).
- **Only openings are synced.** An entry can leave the history because the
  user removed it, because of the size limit, or because the file is gone
  (with "auto-remove deleted files" on); these can't be told apart, and
  none of them is a reason to remove it elsewhere. So `hist` is never
  cleared.
- **Local changes**, before each sync with book data: each entry whose file
  exists gets its MD5 (as for collections, `coll_files` as the cache,
  found a chunk per UI tick before the sync), and its time is recorded,
  dated by itself.
- **Applying**, after the sync (unless a menu or dialog is open: KOReader's
  History view works on its own copy; retried every 2 seconds for 3
  minutes): every book whose merged `hist` differs from what this device
  last saw (`book_local`) is put into the history at its time, unless the
  history already has it as new or newer. Its file's access time is set
  too. Then `book_local` holds the merged value, so a book removed here
  isn't put back until a newer opening arrives. Files go in through
  `ReadHistory:addItem(file, time)`, the last of them saving the history
  (trimmed to its size; this also sets `lastfile`). A book `addItem`
  doesn't take (ZenOS's incognito mode) waits for the next sync. Cloud
  entries, which `addItem` won't take since there's no file, are put in by
  hand, and when only they changed the history is saved with KOReader's
  own `_reduce` and `_flush`.
- **Where the book is**: a file the sync knows for the book or one of its
  versions (`book_files`, `coll_files`); else, through Athenaeum
  (`package.loaded["athenaeum/library"].pathForUuids`, when it's
  loaded), the book's UUIDs from book identity: the downloaded file, or
  the book's cloud entry (a path that isn't a file). A cloud entry isn't
  dimmed but has `select_enabled` false, so KOReader never picks it to
  reopen. A book found neither way isn't marked seen, and is looked for
  again after the next sync.
- **The open book**: KOReader's `updateLastBookTime` sets the first
  entry's time when the book closes, taking it for the open book. So
  while a book is open, nothing is put at or above its entry; those wait
  (not marked seen) for the sync that closing it starts.

Settings sync shouldn't also sync `history.lua`.

## Local state (in `concordance/state.sqlite3`)

```
book_merged(md5, prop, updated, device, deleted, hash, value)  -- merged truth
book_local(md5, prop, hash)                -- this device's copy, as last seen
book_outbox(md5, prop, updated)            -- changes waiting to be sent
book_books(md5, title, authors, write)     -- write: closed-book values to write here
book_files(path, md5, sig)                 -- where the book is; sidecar size and time
coll_files(path, md5, sig)                 -- books in collections or the history; file size and time
id_groups(md5, grp)                        -- versions of a book (kept by id/store.lua)
id_pos(md5, grp)                           -- those with matching positions (kept by id/store.lua)
```

Segments imported are recorded in `seen_segments`/`bad_segments`, so
"Rebuild from server" and a change of server or folder cover this stream
too (a change of server or folder also queues the whole merged state
again).

## Tests

`tests/test_concordance_coll.lua`: collections (KOReader's ReadCollection
stood in for): first sync as a union, IDs from names, rename, removal,
a collection made again, files gone and back, busy and retried, name
clashes, versions of a book. `tests/test_concordance_book.lua`: the format, merge order independence and
idempotence, first-look and "reading" rules, clears, reset sidecars,
closed-book writes (summary and custom metadata files, real files with
`DocSettings` stood in for), refresh by signature, and applying to an open
book (status over KOReader's "reading", TOC with page numbers recomputed,
title), and an edit in ZenOS's metadata editor (the hook, and that the edit
is sent, not clears). `tests/test_concordance_integration.lua` syncs book data between
devices through the engine, subprocess and rclone, including a corrupt
segment and a rebuild. `tests/test_concordance_plugin.lua` checks the status
from the reading history is sent. Nothing ran on a device.
