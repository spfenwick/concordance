# Concordance design notes: statistics and annotations

Decisions, alternatives rejected, where the build differs from the task
description, and what couldn't be verified. Written against KOReader
`b166eb5` (2 Nov 2026) and koreader-base `12807ca` (1 Nov 2026).

## Files

| File | Runs in | Does |
|---|---|---|
| `main.lua` | main | Menu, event triggers, user messages |
| `concordance/plugin.lua` | main | Wires the engine to KOReader: settings, server, subprocess, network state, the statistics plugin |
| `concordance/sync/engine.lua` | main | The sync cycle; one at a time plus one re-run |
| `concordance/stats/store.lua` | main (export diff: subprocess) | Export diff, merge/import, totals, local state DB |
| `concordance/sync/netjob.lua` | subprocess | Upload, discovery (with folder dates), downloads, packing |
| `concordance/sync/pack.lua` | subprocess | Packs: merging a run of segments into one |
| `concordance/sync/webdav.lua` | subprocess | WebDAV transport (`list`, `stat`, `get`, `put`, `put_new`, `mkdir`, `delete`) |
| `concordance/sync/dropbox.lua` | subprocess | Dropbox transport: the same methods, plus `list_tree` (see [Dropbox](#dropbox)) |
| `concordance/sync/dropboxapi.lua` | subprocess | Dropbox's API: login, calls, uploads, downloads, retries; shared with settings sync |
| `concordance/sync/http.lua` | subprocess | One HTTP request over LuaSocket; shared with settings sync |
| `concordance/core/codec.lua` | both | JSON, segment format, validation |
| `concordance/ann/format.lua` | both | Annotation records, keys, annotation segment format |
| `concordance/ann/store.lua` | main | Annotations' merged state, change detection, held deletions, export/import |
| `concordance/ann/sync.lua` | main | Annotations in the reader: on open/close, live apply, history scan, the question |
| `concordance/book/format.lua` | both | Book data properties, book data segment format |
| `concordance/book/store.lua` | main | Book data's merged state, change detection, export/import |
| `concordance/book/sync.lua` | main | Book data in KOReader: open book, sidecar refresh, writing closed books |
| `concordance/livesync.lua` | main | What the annotation, book data, collection and history syncs share in KOReader |
| `concordance/id/format.lua` | both | Book identity records, identity segment format |
| `concordance/id/scan.lua` | subprocess | Reading an EPUB's UUIDs and body signature |
| `concordance/id/store.lua` | main | Book identity facts, files read, export/import, groups |
| `concordance/id/progresshook.lua` | main | KOReader's progress sync: positions from a book's other versions |

Highlights and bookmarks are designed in ANNOTATIONS.md, book data (status,
rating, review, custom metadata, handmade TOC) in BOOKDATA.md, book
identity in IDENTITY.md.

## Where the KOReader source differs from the task description

1. **`frontend/ffi/util.lua` doesn't exist.** `runInSubProcess`,
   `isSubProcessDone` and `terminateSubProcess` are in koreader-base's
   `ffi/util.lua` (`require("ffi/util")`). Used as found there; the
   pattern (schedule a poll, reap with `isSubProcessDone`, `preventStandby`
   while it runs) follows coverbrowser's `bookinfomanager.lua`.
2. **The WebDAV provider can't be reused.** `WebDavApi.listFolder` drops
   files KOReader can't open (anything not a document, so every `.jsonl`)
   unless the user turned on "show unsupported files", and returns no ETags.
   `uploadFile` always names the remote file after the local file and can't
   do a conditional create. So Concordance has its own small client
   (`sync/webdav.lua`), using the same `socket.http` and the same server entries
   (`{name, type, address, username, password, url}`) as Cloud storage.
3. **`Cloud:sync` runs on the UI thread** (download, merge, upload, all
   synchronous). Not used.
4. **LuaSocket unescapes passwords**: with `user`/`password` fields,
   `http.lua` sends `url.unescape(password)`, so a password containing `%`
   is mangled (this affects the WebDAV provider too). Concordance builds the
   `Authorization` header itself; the tests use a password with `%`, `:`
   and `ö`.
5. **zlib can't do gzip.** koreader-base's `ffi/zlib.lua` wraps only
   `compress2`/`uncompress` (zlib format, and decompression needs the
   output size up front); no `deflateInit2`/`inflateInit2`. Until 0.2.2
   segments were plain `.jsonl`. Since 0.2.3 they're **zstd**
   (`seg-N.jsonl.zst`), with the libzstd koreader-base ships (used by
   `persist.lua` and coverbrowser), through Concordance's own small wrapper
   (`core/zstd.lua`): `ffi/zstd.lua` raises on bad input and allocates whatever
   size a frame claims, and a downloaded file can be anything. Unpacking
   is refused above 32 MB. Compression happens in the main process after
   export, decompression just before each import (a few ms per segment).
   The segment format inside is unchanged (`v` 1). (Statistics sync put the
   compressed files in a `v2/` subfolder, so its 0.2.2 devices never saw
   them; Concordance, which those devices can't share a folder with anyway,
   puts them straight in `<folder>/Reading/`.)
6. **`insertDB` doesn't save the page on screen.** Its duration isn't known
   until the page is turned, so the flush before export (calling the
   statistics plugin's `insertDB()`, as its own `onSuspend` does) writes
   everything except the current page; that's picked up by a later sync.
7. **`insertDB` opens the database without a busy timeout.** It would throw
   if another process held a write lock. Concordance only writes from the main
   process, synchronously, in transactions that begin and end within one
   call, so the two can't overlap. The subprocess only reads: it finds the
   statistics to send (the export diff, half a second or more on an
   e-reader) before the network step, and in WAL mode a reader never stands
   in a writer's way. Where KOReader leaves WAL off (old Kindles), a reader
   holds a lock writers wait for, so there the export stays in the main
   process (`Store:statsWal`).
8. **`page_stat` rescales by `book.pages`**, the book's page count on this
   device. So the totals (`total_read_pages` especially) depend on local
   layout, and can differ between devices with identical `page_stat_data`.
   The tests check each device's stored totals against KOReader's own
   query on that device, which is what "totals match what KOReader
   computes" can mean.
9. **The built-in `onSync` merge keeps the local `total_pages`** when it
   takes the longer duration (`DO UPDATE SET duration = MAX(...)`).
   Concordance takes the `total_pages` of the row with the longer duration, as
   specified. Mixing both syncs could flip `total_pages` back and forth;
   another reason not to run both.

## Decisions

### Merge

- Event key `(md5, page, start_time)`; longer duration wins, with its
  `total_pages`. **Ties** (same duration, different `total_pages`, which the
  task left open): the larger `total_pages` wins, so the result doesn't
  depend on order.
- Implemented row by row against `page_stat_data` (look up by
  `(id_book, page, start_time)` for each local book row with that md5; insert
  into the target row, or update in place). Tested: idempotence, every import
  order of three overlapping devices, ties, unicode, all against databases
  created and written by KOReader's own `createDB`/`insertDB`.

### Book identity (the unique key is `(title, authors, md5)`)

- The incoming md5 maps to the local row with the **latest `last_open`**
  (several rows can share an md5 after metadata edits). An event key that
  already exists under another row of the same md5 is updated there, never
  duplicated.
- **Deviation:** the task said metadata from the copy with the higher
  `last_open` wins. For books KOReader uses on this device, Concordance keeps
  the local **title and authors** (KOReader's `getIdBookDB` finds the row by
  them: renaming it would make KOReader start a new, empty row next time
  the book is opened) and the local **`pages`** (see 8 above). Series,
  language and `last_open` follow the newer copy.
- Books **only known from other devices** (rows Concordance created, recorded in
  `foreign_books`) follow the newest copy completely, with a tie-break on the
  metadata itself, so they converge whatever the order. Once KOReader opens
  the book here (its `last_open` changes), it's local. Limitation: that is
  detected by `last_open` changing, so a local open in the same second as the
  remote `last_open` would go unnoticed (harmless: the title would follow the
  remote one until the next change).
- Books without an md5 (possible for statistics migrated from very old
  versions) are not exported.

### Export diff

- `exported(md5, page, start_time, duration)` in `concordance/state.sqlite3`; an
  event is unexported if missing there or longer locally. One query with a
  `LEFT JOIN` on the attached state database. Neither `start_time` nor
  `rowid` decides what's exported.
- **Fingerprint shortcut (addition):** the diff scans everything (0.34 s on
  a desktop for 300k events, several times that on an e-reader), on every
  sync. Before it, Concordance reads `count(*), max(rowid), total(duration)` of
  `page_stat_data` (0.03 s). If it equals the value recorded when
  everything was last known to be exported, the diff is skipped. The value
  is taken before the diff, so rows written during an upload change it; an
  import carries it forward inside its write transaction (nothing else can
  write then). `rowid` is only part of a change detector here: VACUUM
  renumbering just causes a full diff. A full diff also runs on every full
  listing ("Sync now"), and daily when one is due, even if it's skipped. A false "unchanged" needs the same row
  count, highest rowid and total duration with different data, which
  KOReader's writes (inserts, deletions, durations that only grow) don't
  produce.
- Exports are capped at **20,000 events per segment** (~2 MB). A large
  first sync is several segments over several cycles; each cycle that made
  progress starts the next by itself.

### Segment format

- JSON Lines. Line 1 is a header with `format`, major `v`, `minor` and the
  writing `device`; a reader rejects an unknown `v` or a missing or
  malformed `device`. Unknown record types within a known `v`
  are skipped, which leaves room for `del` (below). **Addition:** a trailer
  `{"t":"end","books":n,"events":m}`; without it, or with wrong counts, the
  file is rejected as truncated. Book records come before their events.
- Strict validation (integers, non-negative, string fields, one header,
  nothing after the trailer). One bad line rejects the whole file; nothing
  of it is written (one transaction).
- **Own JSON codec** instead of KOReader's `json` (luajson, which needs
  LPeg): the on-disk format is pinned down (integer output, fixed key order,
  escaping of control characters including NUL from old MuPDF titles,
  surrogate pairs), event lines have a fast path, and the tests run without
  KOReader.

### Remote side

- **Upload:** PUT to `devices/<id>/.upload-<random>.part`, then `MOVE` with
  `Overwrite: F` (the server answers 412 if the name exists), then a
  `PROPFIND` (Depth 0) of the final name to check the size. Only then are the
  events marked exported. Leftover `.part` files of this device are deleted
  on the next full listing.
- **Sequence numbers are contiguous**: a device writes the first number not
  yet used. If that name is taken (restored from a backup, or an ID shared
  by two devices), it lists its folder and takes the first free number.
- **Discovery (deviation):** the task said to list `devices/` and every
  device folder with PROPFIND each time. Measured, that grows with history:
  ~12 KB per sync after a few months, megabytes after years. Now an
  ordinary sync lists `devices/` and, per device, GETs the next segment
  numbers after the ones already imported until one is missing (404); with
  nothing new that's one small request per device. A full listing of every
  folder runs on the first sync, on "Sync now" (and so on "Rebuild from
  cloud"), and once every 24 hours, and finds anything out of sequence
  (gaps, stray files). An automatic sync skips the daily one when the
  device has sent nothing since the last (nothing of its own to pack), no
  pack's segments are due for deletion, and it's been less than a week
  (`full_list_max_interval`) since one ran; the day then starts again. Downloads are checked against the listed size when
  known; the trailer catches truncation either way.
- A device imports **its own folder's** segments it doesn't know, which is
  how a device restored from an old backup gets its later data back.
  Segments it uploaded itself are recorded as seen when uploaded.
- **Bad segments** are recorded (`bad_segments`, with size, ETag and format
  version) and not downloaded again unless they change or the plugin's
  format version changes. Only what's in the file makes it bad. When this
  device can't write or read it (a full disk), the sync stops with an error,
  nothing is recorded, and the next one tries again.

### Process model

- **Main process:** flush, export (writes `cache/concordance/pending.jsonl`, and
  `pending.jsonl.zst` to upload),
  then fork. The child gets everything it needs (paths, the seen list) in
  its copied memory and writes its progress to `cache/concordance/result.json`
  (written to a temp name and renamed, after every step), so if it's killed
  at the **time limit (180 s)**, finished downloads and a verified upload
  still count. The main process polls every second with
  `UIManager:scheduleIn`.
- **Import:** one step per UI tick: statistics segments in a row go into
  one transaction until about 150 ms of merging is used up, each segment in
  its own savepoint so a bad file leaves the others in; other segments one
  per step. Statistics database first, then the state database (seen,
  exported). The import carries the fingerprint (above) forward, which
  reads the whole table before and after: per segment, that was most of the
  time on an e-reader (about 350 ms a segment, 20 s for 56 small ones), so
  it's once per batch.
- **Big segments in parts:** the budget is only looked at between
  segments, and a first sync's segment holds 20,000 events: 3 to 5 s each
  on a Kobo, with the screen frozen. So a statistics segment is merged in
  parts: when the budget runs out partway, what's merged so far is
  committed, and the next step carries on from that place in the file
  (`Segment.read`'s cursor), its book rows kept (found again from its book
  records if versions were joined or a row went in between). Consolidating
  waits for the last part; the segment is seen only then. The totals of the
  books a part changed are worked out with that part: merging is
  idempotent, so a sync stopped between parts just does it again next time,
  but then finds those readings there and leaves their books alone. (They
  waited for the last part up to 0.92.1, which could leave a book at 0, so
  every book's totals are checked once after the update.) Two per-batch costs grew with the number of batches: the
  fingerprint (a sync with more than 20 statistics segments, or one in
  parts, drops the clean mark instead, so the next export makes one full
  look in the background), and reading the version groups (kept between
  batches, read again when the book rows or identity tables change). On a
  Kobo (245 segments, 121,496 events): steps of about 170 ms instead of
  320–450, the longest 0.65–1.3 s instead of 3–5 s, about as long in all.
- **Steps** are scheduled 50 ms apart, not with
  `nextTick`: UIManager runs every task due, including ones scheduled with
  no delay from inside them, before it reads input, so a chain of
  `nextTick` steps holds the screen till the end. The finish is in steps
  too: the open book's statistics, identity groups, joining versions,
  highlights, book data, collections and the history each have their own
  (and their own timing). **Deviation:**
  the task said one transaction for the whole import, but also short
  transactions; a first sync can be 300k events, so in steps. And the
  two databases can't share one atomic transaction: `statistics.sqlite3` is
  in WAL mode, where SQLite only guarantees multi-database commits per file.
  Committing statistics first means a crash in between at worst repeats an
  import (harmless), never marks unimported data as seen.
- **Single flight:** module-level engine (plugins are instantiated per
  FileManager/ReaderUI, `package.loaded` survives). Requests during a sync
  set one re-run flag.
- **Download budget:** 32 MB per cycle; the next cycle continues.
- **Offline:** `NetworkMgr:isConnected()` (cheap; `isOnline()` does a DNS
  lookup on the UI thread). Automatic syncs skip when offline unless
  "Turn on Wi-Fi for automatic syncs" is on, which uses `NetworkMgr:runWhenConnected`.
  **Assumption:** "Sync now" always uses `runWhenConnected`, i.e. follows
  KOReader's own "action when Wi-Fi is off" setting, like other network
  actions the user starts.
- **Automatic syncs are on by default**, for statistics and for
  annotations, each with its own setting. A sync is for statistics,
  annotations or both: the engine runs only the streams asked for (requests
  queued during a sync are merged), and each stream keeps its own time of
  its last full listing and last success.
- **The server comes from Cloud storage**, and is the one settings sync
  uses: `concordance/settings.lua` keeps the choice (a WebDAV server's
  address, username and name; a Dropbox server's name) and a folder
  (default `/KOReader`, relative to the server's address; statistics and
  annotations go in its `Reading/`), and the credentials are read from
  `cloudstorage.lua` when syncing. Dropbox and WebDAV both carry
  everything (see [Dropbox](#dropbox)). Nothing is shared with Reading statistics' own Cloud sync setting. With no server
  chosen nothing syncs: not the first server in Cloud storage, which may
  not be the one meant (the setup wizard asks). A chosen one that's gone
  is an error, not a fallback to another (that could be a different
  place).
- **A changed server or folder resets the sync record.** The state database
  remembers the location (address without credentials, and folder). When it
  differs, `exported`, `seen_segments` and `bad_segments` are cleared, so
  the device publishes everything it has to the new place and imports
  everything there. Statistics themselves are untouched.
- **A moved folder isn't a new one.** A database without a location on
  record (see `Store:forgetLocation`) takes the next folder as the same
  place, its files copied there by hand.
  Writing to a folder that doesn't have this device's files would start
  numbering segments from 1 again, clashing with the copies; so a device
  that has segments on record (in `seen_segments`) and doesn't find its
  folder there stops before writing anything (`missing_own`), and forgets
  the location again. Asked for by the user, it offers to send everything
  instead (the location is set to a placeholder, so the next one is new).
- The subprocess keeps the garbage collector running (stopping it would let
  a big download pile up garbage on a 512 MB e-reader). Concordance closes all
  its database connections before forking, so the child can't finalize any
  of them; KOReader's own subprocesses don't do anything special here either.

## Measurements

`scripts/test-concordance.sh bench`, desktop (x86-64), local rclone WebDAV
server, three devices with ~100k events each (5 years, 40 books):

| Sync | Data up | Data down | Requests | Main-process CPU |
|---|---|---|---|---|
| First sync, publishing 100k events (6 cycles) | 0.8 MB | 7 KB | 34 | export 0.8 s |
| New device importing 300k events (1 cycle) | 1 KB | 2.4 MB | 25 | import 5.0 s |
| Incremental, one 30-page session, sender | 0.6 KB | 2.2 KB | 8 | export 0.41 s |
| Incremental, receiver | 0.1 KB | 2.2 KB | 6 | 0.07 s |
| Incremental, nothing new | 0.1 KB | 1.9 KB | 5 | 0.03 s |

~97 bytes per event uncompressed, ~8 compressed (the benchmark's data is
regular; real reading compresses about 8–11×). Before compression (0.2.2)
the first two rows were 9.5 MB and 28.4 MB. An e-reader's CPU and flash are several
times slower: expect each 20,000-event segment import to block the screen
for a couple of seconds during a first sync.

Measured on a Kobo (2026-12-03, HTTPS server, 8 other devices: 332
statistics segments, 1.9 MB, 170,000 events it already had), with
`cc_bench`-style runs of the plugin's own code on copies of its databases:

| | Before | After |
|---|---|---|
| Downloading the 332 segments | 94.5 s (median 271 ms each) | 30.5 s (84 ms): `sync/keepalive.lua`, one connection |
| Importing them | 167.5 s in 332 steps | 31.4 s in 39 steps: versions joined once per batch |

Joining versions read every identity group after every segment (a
quarter of a second each, even when the segment changed nothing), and that
also pushed each segment past the step's time budget, so small segments
weren't batched. Saving the network step's result after every download
added half a minute more for 843 downloads (now at most once a second);
and packs start at 20 small segments, not 100, so a folder stays short.

The whole first sync on that Kobo, installed and run for real: about 13
minutes over three runs before (the first stopped at the time limit),
3.5 minutes in one run after (843 segments downloaded, 20,000 events
sent, statistics import 38 s instead of 147 s).

## Not verified / not tested

- **No real device.** Nothing ran on a Kindle, Kobo or Android. In
  particular: `runInSubProcess` on Android,
  `NetworkMgr:isConnected()` on each platform, `/dev/urandom` access (falls
  back to `math.random`), menu placement (`sorting_hint = "tools"`), and the
  `Resume`/`NetworkConnected`/`CloseDocument` events in practice (their
  names are checked against the source).
- **Only one WebDAV server** (rclone). `MOVE` with `Overwrite: F` is RFC 4918
  behaviour, but servers vary (Nextcloud, Apache mod_dav, nginx dav,
  Synology). A server that ignores `Overwrite: F` could replace a segment
  in the (rare) case of a name clash. HTTPS (via LuaSec) wasn't tested.
- **Dropbox** was tested against an in-memory Dropbox
  (`tests/test_concordance_dropbox.lua`) and once against the real API
  (login with key, secret and refresh token, every transport call, and two
  devices syncing through NetJob), from a desktop over curl, not through
  KOReader's LuaSocket and `sync/keepalive.lua`. Renewing an expired token
  mid-sync, and Dropbox's 429s, were only tested against the in-memory one.
- **KOReader's UI modules are stubbed** in `tests/test_concordance_plugin.lua`;
  the statistics plugin, ljsqlite3, subprocesses and server are real. The
  HTTP client in the tests is a small FFI one with LuaSocket's
  `http.request` interface (LuaSocket couldn't be built here), so
  LuaSocket's own behaviour (redirects, chunked encoding, timeouts) isn't
  covered.
- The `foreign_books` same-second limitation above.

## Deletions (designed, not implemented)

Record: `{"t":"del","md5":"…","before":<start_time>}`: every event of that
book with `start_time < before` is deleted, on every device, and stays
deleted whatever order files arrive in.

- Readers keep a `deletions(md5, before)` table (max `before` per md5). On
  importing a `del`, delete matching local rows and record it; on importing
  events, drop those covered by a recorded deletion. "Events minus all
  deletions" is still idempotent and order-independent.
- Writers: KOReader's "Reset statistics" deletes rows; Concordance could detect
  that as keys in `exported` missing from `page_stat_data`, and emit `del`
  for the book with `before` = the newest deleted `start_time` + 1. Partial
  resets (a date range of a book) need a range form:
  `{"t":"del","md5":…,"from":…,"before":…}`.
- Format: a minor version. Older readers skip `del` lines, so they keep the
  events but don't send them again (they're already in their `exported`).
- Risks: device clocks. `start_time` is each device's wall clock; a device
  with a clock behind could record new events below another's `before`, and
  they'd be deleted. Also, deletion makes any mistake permanent everywhere,
  which this version can't do; I'd want an undo (e.g. deletions only apply
  to events from segments older than the `del`) before shipping it.

## Packs

Real use uploads a small segment after most reading sessions (a sync runs on
opening and closing a book, waking, connecting and starting), so a busy device writes
thousands a year. The daily full listing and a new device's first sync (one
request per segment) grow with them. So each device packs its own small
segments (`sync/pack.lua`, step 5 of `sync/netjob.lua`):

- **When:** on a full listing (daily), for each stream, once there are at
  least 20 small segments (64 KB or less compressed) after the last one
  packed. A pack takes up to 500 of them, and no more records than one
  upload holds (20,000 readings, 5,000 annotation, book data or identity records), so
  importing it blocks the screen no longer than any segment. A pack that
  reaches that record limit is made however few segments it holds, so busy
  segments are packed in parts. A run carries on past a gap (a segment
  lost, or deleted by hand) at a number the device has already used, as it
  never writes there again: the pack's range just holds a number that isn't
  there. A gap above the numbers it has used is still to be filled, so it
  ends the run. Big segments (a first sync's) are left as they are, and end
  a run, as a pack does. A run either ends will never grow, so it's packed
  however short, from 2 segments. A pack takes the next number, so making
  one ends the newest run too: the same listing goes on to pack every run
  left, the newest included (till half the sync's time limit). Left for the
  next day, the newest run's pack would end that day's run, and so on: a
  tiny pack every day. When no pack is made, the newest run waits for 20.
  64 KB is about
  12,000 readings (5 to 10 bytes each compressed; a 60-page session is
  about 600 bytes), so nearly every everyday segment counts as small.
- **What:** an ordinary segment, the device's next number, holding exactly
  what importing its segments would leave: statistics keep each
  book's newest record (by last opened), with the newest that has a series
  or a language if that one lacks it, and the longest of each reading;
  annotations and book data keep, per key, the records with the highest (updated, device) (the importer
  breaks ties by content hash). (Statistics packs kept every book record
  before 0.91.1: one per session, and the record limit doesn't count them.
  An import merges a segment's book records in one go, so a pack holding
  thousands would have frozen the screen.) A bad segment adds nothing. Every device,
  any version, imports it like any segment: once each, and what it already
  had changes nothing. That's the cost of plain numbering (rather than a
  name saying which segments it holds): every device downloads and imports
  each pack once, a couple of seconds on an e-reader. In exchange, readers
  need nothing new, and old versions read packs.
- **Tiers:** a pack isn't taken into the next one (it would be, being
  small: packed statistics compress so well that a year of one device's
  readings is under 64 KB, so each pack held all the ones before, and every
  other device downloaded and merged the whole history again every few
  days). Packs of segments are tier 1. Once 20 or more packs of a tier are
  in no other pack, and no segment sits between the newest of them and the
  next number, they make one pack of the next tier (several, if one would
  go over the record limit), holding its span: from the oldest one's first
  number to the newest one's own, those packs and anything else there not
  in one of them. A pack is said to hold every number in its range, so when
  one step makes several, none ends where a later file holds numbers before
  that: packs made in one go (1-20 as 61, 21-40 as 62) go into the same
  one, or stay as they are if they don't fit. Only when that at least halves the number of files,
  going by the records in each (`n` in `status.packs`): packs near the
  record limit don't fit together, and each would only be copied into the
  next tier, then the one after, up to the last. They stay as they are.
  A pack never takes in one of its own tier or higher, so a
  reading is packed again once per tier: 2 or 3 times in years. On a year
  replayed from real segments (the busiest device's statistics), every
  other device merges about 55,000 records again instead of about 2
  million. The owner keeps a pack in `status.packs` till it's in a pack
  of a higher tier, so it knows its packs and their tiers.
- **Deleting:** at a full listing a week after making it
  (`status.packs`: name -> stream, first, last, tier, records, time, done), the owner
  deletes the segments a pack holds, as long as the pack (or a later pack
  holding it) is on the server.
- **Markers:** beside each pack whose segments are still there, the owner
  puts an empty file whose name says what it holds:
  `seg-000026.jsonl.zst.holds-1-25` (the pack's name, then its range). It
  puts one with each new pack, and at a full listing for any open pack
  that has none (made by an older version, or the upload failed), and
  deletes it once none of those segments are left. Older versions don't
  know the name and ignore it.
- **Skipping:** on a full listing (a first sync, and daily), a reader skips
  a segment a listed marker covers when that pack, or a later pack it went
  into, is to be downloaded too (not known bad), or was imported before.
  Versions up to 0.92.1 could make a pack of packs whose range took in
  numbers that are in the next one, so a range alone isn't believed: the
  first pack with a number in its range holds it, then a pack holding that
  pack, and so on. As those versions also counted such segments seen, each
  device once forgets (at its first full listing after the update) which
  packs it has imported from others, and which segments they're said to
  hold, and imports them again, which changes nothing it already has.
  Statistics deleted on the device stay deleted: readings in `exported`
  that aren't in the statistics any more are left out of these imports
  (`status.packs_again`).
  The skipped segments count as seen once the pack is imported; if it
  isn't (it failed, or the run stopped first), nothing is marked, and the
  next sync gets what it needs. A pack all of whose range was imported
  already counts as seen without downloading it; a range with a number
  never seen (a gap, or a segment already deleted) means the pack is
  downloaded. Ordinary syncs list no folders, so see no markers: they take
  each next number as before.
- **Numbering:** a number once used is never used again, as others may
  have imported its segment: a device writes the first free number above
  the highest it has used itself (its seen segments, or for a copy restored
  from an old backup, the highest pack its `meta.json` gives: `"packed"`,
  per stream). It reads that before any upload, one small request, as it
  can't tell that its own record is behind. If there's none (a 404), it's a
  new device; if it can't be read, nothing is uploaded in that sync; if
  it's damaged, the highest number in the folder is used instead, and the
  file written again with it. Free
  numbers below that are gaps, not to be filled. A
  device about to upload with no record of its own segments lists its
  folder first. Readers asking for the next number by name carry on once
  past a gap, after the highest number they have. A gap above that looks
  like the end, unless the device's `meta.json` (read for its name, and
  again when a full listing shows it changed) gives a higher pack number
  for the stream: then the reader lists that folder, once, and downloads
  what's there, as on a full listing. A known-bad pack is skipped over
  instead, so it doesn't cause a listing every sync.

## Folder dates

An ordinary sync asks each device folder for its next segment by name: one
request per device and stream, even with nothing new. The listing of
`devices/` it makes anyway gives each folder's last-modified date, which on
most servers changes when a file is moved in or deleted. So a folder whose
date is the same as when this device last went through it completely (for
that stream, with everything imported) is skipped (`status.folders`):
with nothing new, an ordinary sync is that one listing.

- **Trust is earned:** dates are used only once this device's own folder
  has been seen to change date after an upload (`status.own_check`, then
  `status.folder_dates = "reliable"`). If it keeps its date, or a full
  listing finds a segment this device hasn't seen in a folder whose date
  didn't change, the dates are "unreliable" for good and every folder is
  asked as before. rclone serve webdav keeps reporting a folder's first
  date, and is caught by the first check.
- **The same second:** a date is relied on only when it's at least 2 s
  older than the server's clock (the listing's `Date` header), so a segment
  moved in during the same second as the listing isn't missed.
- **Nothing skipped** for a device with no seen segments in a folder (a
  rebuild from cloud), for a stream not gone through before, after a
  download failed or the download budget ran out, or on full listings,
  which still list every folder (and check the dates).

## Dropbox

Statistics, annotations, book data and identity sync through Dropbox with
the same files, names and rules as WebDAV: only the transport differs
(`sync/dropbox.lua`, over `sync/dropboxapi.lua`, which settings sync's
Dropbox client in `settings/remote.lua` uses too). The server is Cloud
storage's Dropbox entry: `<app key>:<app secret>` in its address and a
refresh token in its password (or a long-lived token, with no address).

- **Error codes mean what NetJob expects.** Dropbox answers every endpoint
  error with 409 and says which in `error_summary`. NetJob takes a 404 or
  409 listing `devices/` for a missing folder, and creates it (or, with
  `expect_own`, stops with `missing_own`). So only `not_found` becomes 404;
  any other 409 (a file where a folder should be, restricted content) is
  passed on without a code, and fails the sync instead.
- **`put_new`** is one upload with mode `add`, `autorename` off and
  `strict_conflict` on: without `strict_conflict`, Dropbox reports success
  when a file with the same contents is there. Dropbox writes a file whole
  or not at all, so there's no temporary name and no `MOVE`. A lost
  response sent again finds the first upload and says the name is taken;
  the segment then goes up again under the next number, and imports to
  nothing new.
- **Folders** are made by the uploads into them: `mkdir` does nothing.
- **No folder dates.** Dropbox's folder metadata has no modified date, so
  [Folder dates](#folder-dates) never apply, and an ordinary sync would ask
  for the next segment by name per device and stream (4 requests a device,
  with nothing new). Instead `list_tree` lists `devices/` recursively (one
  request, more if Dropbox pages it) and NetJob goes through every folder
  from its listing, as on a full listing. With nothing new a sync is a
  login and that listing. Packing, deleting packed segments and reading
  this device's own `meta.json` still wait for the full listing; another
  device's `meta.json` is read when its `rev` changes. The listing grows
  with the number of files (a few hundred bytes each), which packs keep
  small; if it ever isn't, Dropbox's cursor (`list_folder/continue`
  returns only what changed) would make an ordinary sync's listing tiny.
- **`etag` is the file's `rev`**, which changes with every upload.
- **Names come from each entry's own `name`.** Dropbox ignores case, and
  keeps the case of only a path's last part in `path_display`; `list_tree`
  places entries by `path_lower` and names folders by their own entries.
- **Retries:** a 429, or `too_many_write_operations` (nothing was written),
  is sent again after `Retry-After` (at most 30 s), up to 4 tries; an
  expired token is renewed once. Nothing else is retried: a 5xx fails the
  call, and the next sync tries again, as with WebDAV.
- **The location is `dropbox://<name>/<folder>/`**, never the server's
  address: that's the app's key and secret. The location is kept in the
  state database and shown on the Status page, and a change to it means
  another place (everything is sent again). So renaming the Dropbox server
  in Cloud storage counts as another place, and the server is matched by
  name on every device. The menu and the setup wizard show a Dropbox server
  by its name, or "Dropbox".
- **Each sync logs in** (one request to `api.dropbox.com`): the token lives
  only in the sync's subprocess. Uploads go in one request, which Dropbox
  limits to 150 MB; a segment holds at most 20,000 events (about 2 MB,
  `max_events` in `sync/engine.lua`).

## Recommendations and things I think are a bad idea

- **Running both syncs on the same devices** is a bad idea: the built-in one
  deletes, Concordance doesn't, and they pick different `total_pages` (see 9).
- **"Higher `last_open` wins" for title/authors** would break KOReader's
  lookup of the book on the device that loses (see Book identity).
- **Comparing totals across devices** isn't meaningful for pages read
  (see 8); comparing `page_stat_data` is.
- **Device IDs live in `settings/concordance/device.lua`**, apart from the
  shared settings (`settings/concordance/settings.lua`) so the latter can be
  synced between devices. Copying a whole KOReader folder to a new device still
  copies the ID. Two devices sharing an ID is safe here (no overwrites,
  unknown own segments get imported), but "Reset device ID" is still worth
  doing.
