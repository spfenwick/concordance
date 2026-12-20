# Writing book data back to Calibre-Web Automated

> **Status: concept only.** Nothing here is built, and nothing here is
> decided. The CWA and Calibre-Web details (endpoints, table names, journal
> modes) are from memory and have **not** been checked against a running
> CWA. Check each one before relying on it; see [Open questions](#open-questions).

Written 2026-12-03.

## The goal

Changes made about a book in KOReader should reach the Calibre-Web
Automated (CWA) library that Athenæum's catalog comes from. That covers:

- changes made on a device;
- changes synced to it from other devices through Concordance.

Examples are a book marked finished, a rating, and a corrected title or
series. Today, data flows only from CWA to the devices:

- Athenæum caches the catalog and shows the catalog's metadata over
  downloaded files (`library/metadata.lua`).
- Concordance web reads covers, descriptions, tags and series from CWA's
  OPDS feed (`app/cwa.py`).

Nothing flows back to CWA.

## Where the writer runs: Concordance web

A book changed on one device and a book changed on another device are the
same thing once Concordance has them. Each change is a book data record
(BOOKDATA.md). It goes up to the server (Dropbox or WebDAV) and is merged, last writer wins, with
every other device's records. So a single writer that sees the merged
state handles both cases.

Concordance web already has what that writer needs:

| Needed | Already there |
|---|---|
| One resolved value per book and property | The ingester runs the plugin's own merge into `/cache/state.sqlite3` |
| File → Calibre UUID | Identity records (IDENTITY.md), including Athenæum's title matches and PDF links, and `uuid:<id>` keys for cloud books |
| CWA address, login, matching by UUID | `app/cwa.py` |
| Always running, next to CWA | A Docker container on the same server |

Alternatives rejected:

- **Each device writes to CWA (in Athenæum or Concordance).** E-readers are
  often asleep or offline, and each device would need CWA's login. Several
  devices would push the same change, or conflicting changes before they
  have merged. Writing on the device would mean doing Concordance's merge a
  second time.
- **Athenæum writes to CWA.** Athenæum's catalog database is a cache that
  can be thrown away (Athenæum's `docs/DATABASE_SCHEMA.md`), and it should
  stay one. Athenæum needs no changes for this design. It already picks up
  CWA's changes at its next sync: it shows the catalog's metadata over
  downloaded files, and it marks a cover stale when the book's file size
  changes.

This changes what Concordance web is. It still never writes to the server's
folder, but it would now write to CWA. That has to be a setting that is
off unless turned on, and the README has to say so.

## Shape

```
devices ─► server ─► ingester ─► /cache/state.sqlite3 (merged book data)
                                        │
                                   cwa_push   (new, off by default)
                                        │  desired: merged state, per UUID
                                        │  actual:  CWA's databases (read-only mounts)
                                        │  ledger:  what was last pushed, and when
                                        ▼
                         CWA over the internal Docker network (HTTP)
```

### Same server, same Docker network

Both containers run on one server. That makes two things simpler.

**Network.** On a shared Docker network, Concordance web reaches CWA by its
service name, for example `http://calibre-web-automated:8083`. This skips:

- the public address and TLS;
- any login that a reverse proxy puts in front of CWA.

The write path is then not reachable from outside the server.

**Reads come straight from CWA's databases**, mounted read-only:

```yaml
services:
  concordance-web:
    volumes:
      - /srv/webdav/KOReader/Reading:/data/reading:ro
      - /path/to/calibre-library:/cwa/library:ro   # metadata.db
      - /path/to/cwa-config:/cwa/config:ro         # app.db
    networks: [books]
  calibre-web-automated:
    networks: [books]
networks:
  books: {}
```

What each database gives:

- **`metadata.db`** (Calibre's library) gives:
  - the UUID → Calibre book ID mapping;
  - the current title, authors, tags, series **with its number**, rating
    and description;
  - `last_modified`.

  The series number is missing from CWA's OPDS feed. Reading this database
  could also replace the daily OPDS crawl in `cwa.py`.
- **`app.db`** (Calibre-Web's own database) gives each user's read status
  (`book_read_link`) and Kobo reading state.

The "actual" side of reconciling is then a SQL query, with no scraping and
no crawling. Each row's `last_modified` shows edits made in CWA's web
interface.

Read-only mounts and SQLite:

- Check `PRAGMA journal_mode` on both files. A database in WAL mode needs
  write access to its `-shm` file. Calibre's `metadata.db` normally uses a
  rollback journal, which works on a read-only mount.
- Don't open either file with `immutable=1`, or CWA's changes won't be
  seen.

### Writes go through CWA, never into its files

- **Don't write to `metadata.db` directly.**
  - Calibre's triggers call SQL functions (`title_sort()` and others) that
    only Calibre and Calibre-Web register.
  - A direct write also skips `last_modified`, CWA's step that writes the
    metadata into the EPUB, and its caches.
- **Don't run `calibredb` through `docker exec`.** It needs the Docker
  socket inside Concordance web, which amounts to root on the host.
  Bundling Calibre in Concordance web's image would make the image large,
  and its Calibre version would drift from CWA's.
- **Metadata** goes through Calibre-Web's book edit endpoint. That endpoint
  needs a session login and a CSRF token, so keep it behind an adapter in
  `cwa.py`.
- **Status and progress**, in order of preference:
  1. The Kobo sync API's reading state
     (`PUT /kobo/<token>/v1/library/<uuid>/state`). It is built for
     machines, keyed by UUID, and authenticated by a token.
  2. Writing `book_read_link` in `app.db` directly. This is small and has no
     triggers, but it is unsupported, and an update to CWA could break it.
     Use it only if the Kobo API doesn't fit, with a busy timeout and a
     check of the schema first. It would need `app.db` mounted read-write.

## Reconciling

Each run compares three values for each book and property:

- *desired*: the merged value;
- *actual*: CWA's current value;
- *last pushed*: from the ledger.

It does not replay events.

| Case | Action |
|---|---|
| desired = actual | Nothing. Record it in the ledger as pushed. |
| actual = last pushed (or never pushed), and the record is newer than the last push | Push desired. |
| actual ≠ last pushed | It was edited in CWA: leave it. Log it, and maybe show it on the Status page. |

Because each run compares the current values, running it again changes
nothing.

**The ledger lives outside `/cache`.** `/cache` can be deleted at any time,
but the ledger is the only record of what CWA was last told. Keep it on
its own volume, for example `/state/cwa_push.sqlite3`:

| Column | Meaning |
|---|---|
| `(uuid, prop)` | Key |
| `value` | Last value pushed, or confirmed equal |
| `upd` | Time of the record that value came from |
| `pushed_at` | When it was pushed |

If the ledger is lost anyway, the first run is a **baseline**. It records
CWA's current values and pushes only records dated after the baseline.

**No loop.** Once a value is pushed, the device's custom metadata and the
catalog's metadata are equal, so nothing changes again. Concordance web
doesn't clear the device's override after pushing: it never writes to
the server, and the leftover override is harmless.

## What maps to what

| Concordance property | CWA target | Notes |
|---|---|---|
| `status` | The user's read status | `complete` → read, `reading` → in progress, `abandoned` (on hold) → no equivalent: skip it, or treat it as in progress. A cleared status (unread) → unread. |
| `progress` | Kobo reading state (`ProgressPercent`) | Optional. |
| `rating` | Calibre rating | Shared by every user of the library. Only for a library with one user. |
| `meta.title`, `meta.authors`, `meta.series`, `meta.series_index`, `meta.keywords`, `meta.description`, `meta.language` | Calibre metadata | Shared by every user of the library. See below. |
| `coll.<id>` | Calibre-Web shelves | Possibly later. |
| `note`, `toc.*`, `flows.*`, `hist`, `pos.*` | — | CWA has nowhere to keep these. Not pushed. |

Each row is its own setting, off by default.

### Pushing metadata rewrites the book file

When a book's metadata is edited, CWA rewrites the stored EPUB (IDENTITY.md,
"The problem"). Every later download then has a new MD5 and a new size.
The existing parts already handle this:

- Concordance's identity joins the old file and the new file by the
  book's UUID.
- Athenæum marks the kept cover stale when the size changes, and fetches
  it again.
- Downloaded copies already show the catalog's metadata over their own.

The cost is that each push of metadata rewrites one book file. This is a
reason to push metadata in batches (say, once a day), not on every ingest.

### Several users

One Concordance folder belongs to one reader, so it maps to one CWA
user.

- Status and progress are kept for each user, so pushing them as that
  user is safe.
- Rating and metadata are shared by the whole library. Push them only from
  the library owner's Concordance web.

## Calibre-Web instead of CWA

The design works unchanged with plain Calibre-Web. CWA is a fork of
Calibre-Web, and everything this design relies on comes from Calibre-Web
itself:

- `metadata.db` and `app.db`, including `book_read_link` and the Kobo
  reading-state tables;
- the book edit endpoint;
- the Kobo sync API;
- the OPDS feed.

The read-only mounts, the writes over the internal network, reconciling
and the settings stay the same. Only the image and the mount paths
differ.

The differences below are unverified, like the rest of this document:

1. **A metadata push probably doesn't rewrite the book file.** CWA's
   rewrite of the stored EPUB (IDENTITY.md, "The problem") is CWA's own
   addition. Plain Calibre-Web updates `metadata.db` and, when the title or
   author changes, renames the book's folder and file without changing
   their bytes. So:
   - the cost in [Pushing metadata rewrites the book file](#pushing-metadata-rewrites-the-book-file)
     mostly goes away, and with it the reason to push metadata in batches;
   - downloads after a push keep the same MD5, so there are fewer versions
     to join by UUID.

   One exception: with "embed metadata on download" turned on (it needs
   the Calibre binary), each download is a fresh copy with the metadata
   written in, so its MD5 still changes after an edit. Identity handles
   that as it does under CWA.
2. **Athenæum's check for stale covers.** Athenæum's `catalog/store.lua`
   treats a change in a book's size as a new cover. That assumes the CWA
   behaviour, where a new cover rewrites the book file. On plain
   Calibre-Web a new cover likely leaves the file's size alone, so
   Athenæum wouldn't notice it.

   This is not part of writing back, but it is a gap in Athenæum on plain
   Calibre-Web. Checking covers by ETag would close it; Concordance web
   already does this weekly.
3. **Smaller points:**
   - [Open question](#open-questions) 6 doesn't arise. A KOSync-compatible
     server, if there is one, is CWA's.
   - Calibre-Web's OPDS entry text includes the series number, and CWA's
     doesn't. Once series are read from `metadata.db`, this no longer
     matters.

## Settings (sketch)

- CWA's internal address, a user and password (for the edit endpoint), and
  a Kobo sync token (for status and progress).
- Paths of the read-only mounts. When they are absent, reading falls back
  to OPDS as now, and the push is turned off.
- One switch for each row of the mapping table.
- "Dry run": log what would be pushed and push nothing. This is the
  default the first time the push is turned on.
- The Status page shows the last push, what was pushed, what was skipped
  because it was edited in CWA, and any errors.

## Open questions

These are unverified against a running CWA:

1. Does the Kobo state endpoint accept any book in the library by UUID?
   Or only books on a shelf that syncs to Kobo, or only with Kobo sync
   turned on for that user?
2. Does the Kobo state endpoint set the same read status that the web
   interface shows (`book_read_link`)? What happens when Calibre-Web is
   set to keep read status in a Calibre custom column instead?
3. What fields, names and CSRF handling does the edit endpoint take? Does
   it accept a partial update, or must every field be sent?
4. Does a write through the edit endpoint start CWA's step that writes the
   metadata into the EPUB? Does it always rewrite the file, even when only
   the rating changes?
5. What journal mode do `metadata.db` and `app.db` use under CWA, and do
   read-only mounts work for both?
6. Recent CWA releases may include a KOSync-compatible server. Could it
   carry progress instead? If so, how would it get along with Concordance's
   own progress sync, so that the two don't fight?
7. Should a CWA-side change ever flow back into Concordance, for example a
   book marked read in the web interface? That would make the sync two-way,
   and the ledger would have to stop each side from overriding the other.
