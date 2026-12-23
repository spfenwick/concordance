# Athenæum & Concordance — User Guide

## Overview

Athenæum puts your whole online book collection in KOReader's file browser; Concordance keeps your reading the same on every device. Each works alone, and together they share what you've read across devices and book versions.

|  | Athenæum | Concordance |
| --- | --- | --- |
| What it does | Lists every book in your Calibre-Web Automated OPDS catalog, downloaded or not. Tested only with Calibre-Web Automated and may rely on its features; other OPDS servers may not work | Syncs settings, reading statistics, highlights, bookmarks, book status and history |
| Needs | ZenOS (with book sources) and an OPDS catalog in KOReader's OPDS plugin | A Dropbox or WebDAV server in Cloud storage |
| Menu | Athenæum | Tools → Concordance |
| Settings files | `settings/athenaeum/settings.lua` (this device), `settings/athenaeum/shared.lua` (can be synced) | `settings/concordance/` |

Concordance also has an optional web app, Concordance web, for browsing your books, highlights and reading statistics in a browser.

<a id="athenaeum"></a>

## Athenæum

Athenæum has its own repository and user guide: [spfenwick/athenaeum](https://github.com/spfenwick/athenaeum/blob/main/USER_GUIDE.md). This guide covers Concordance, and what the two do together ([Using them together](#using-them-together)).

## Concordance

Concordance keeps KOReader the same on all your devices through your own server: your settings, reading time, highlights and the state of every book. Syncing only ever adds reading time, and a change made on one device (a deletion too) is made on the others, with the later change winning. Removing many highlights at once asks first.

This relies on two things: each device's clock being roughly right (KOReader sets it from the network), and a server and connection you trust, since what's on the server is what devices take.

### Setting up

1. Copy `concordance.koplugin` into `plugins/` and restart. Statistics need the Reading statistics plugin enabled.
2. Add your server in file browser → Cloud storage: Dropbox or WebDAV. Either works for everything Concordance syncs.
3. Open the file browser: the setup wizard asks for the server (checking that it answers), the folder on it and what to sync (with Athenæum installed, after Athenæum's own steps). Nothing is saved until **Finish**, which runs the first sync. Run it again from Tools → Concordance → Server → **Set up…**. Or set it up by hand:
4. Tools → Concordance → **Server**: choose it. Nothing syncs until a server is chosen. For WebDAV, use the same address and username on every device (the name can differ); if the server's address changes, Concordance asks whether the server with the old name is the one to use. For Dropbox, give the server the same name in Cloud storage on every device: that's how Concordance knows it.
5. Tools → Concordance → Server → **Folder on server**: `/KOReader` unless you change it. Use the same folder on every device.
6. For settings sync, list what to sync in `settings/concordance/sync.txt` (below).

### What syncs

| What | When |
| --- | --- |
| Settings, plugins, patches, fonts, dictionaries, style tweaks | Only when you ask |
| Reading statistics (time per page) | Automatically |
| Highlights, notes and page bookmarks | Automatically |
| Book status, rating, review, custom metadata | Automatically |
| Reading progress (the percentage shown in the file browser) | Automatically |
| Handmade table of contents, hidden flows | Automatically |
| Collections, favorites and reading history | Automatically |

Each can be turned off in Tools → Concordance → **What to sync** (settings sync has its own menu). Automatic syncs run when a book is opened (only if Wi-Fi is already on) or closed, on wake-up, when the network connects, and 20 seconds after KOReader starts. Book status and the rest also sync a few seconds after you change a book's status, rating, review or metadata (only if Wi-Fi is already on). They run in the background, so reading isn't interrupted. Without a network they're skipped and the next sync catches up, unless you turn on More → **Turn on Wi-Fi for automatic syncs**. You rarely need to sync by hand; when you do, **Sync now** is on the Status page.

### Dropbox or WebDAV

Both keep the same files and sync the same things. The differences:

- **Moving between them.** Choosing another server (or folder) makes each device send everything it has to the new place at its next sync, and take what's there. A device that's no longer in use can't send its part, so to keep everything, copy the old `<folder>/Reading` to the new server first (with rclone, for example), then choose it.
- **Dropbox's folder** is relative to what KOReader's Dropbox app can see: the whole Dropbox, or for an app with its own App folder, `Apps/<app name>/`. So the default `/KOReader` is `Apps/<app name>/KOReader` in the latter case.
- **Concordance web** reads the files from a folder on the machine it runs on, so with Dropbox it needs a copy of them there (see [Concordance web](#concordance-web)).

### Settings sync

List one pattern per line in `settings/concordance/sync.txt`, starting from KOReader's folder:

```
/settings/gestures.lua
/settings/ZenOS/**
/styletweaks/**
/data/dict/**
< /fonts/**
```

- `*` matches within a name, `**` across folders, `#` starts a comment. Anything not listed is left alone.
- A line starting with `<` is pull only: put the files on the server yourself (fonts, say) and devices download them.
- The list itself syncs too, so change it on one device and the others follow.
- **Preview changes** shows what a sync would do without doing it.
- When a file changed on both sides, the sync asks which to keep: the server's versions, this device's, or the newest. The others are saved in `settings/concordance/settings-sync/conflicts/`. "Decide later" leaves them as they are until the next sync.
- A listed file you delete on one device is deleted on the server and the other devices.
- KOReader's main settings file, `settings.reader.lua`, is never synced: KOReader writes it back from memory, so a pulled copy would be lost.
- Pulled settings are put in place at the next start, and the sync offers to restart.

Sync first from the device whose settings you want to keep.

### Reading statistics

Each device uploads only its own new reading, and merges everyone else's. Your Reading statistics then show time read on every device. Statistics you reset on one device are not reset on the others.

Don't also use Reading statistics' own "Cloud sync" on the same devices: the two disagree about deletions.

### Highlights, notes and bookmarks

- Edits sync too: note text, colour, style and adjusted ends. If the same highlight changes on two devices, the later change wins.
- They arrive in the book you're reading right after a sync, and in other books the next time they're opened.
- Removing one removes it everywhere.
- **Removing many at once asks first.** If more than 5 of a book's highlights disappear together (say its settings were reset), you choose: **Restore them here**, **Remove everywhere** or **Ask later**. Five or fewer are removed everywhere without asking.
- Two highlights made in the same book in the same second on different devices count as one: one replaces the other.

Turn off KOReader's "Export annotations on book closing", and leave "Write highlights into PDF" off for synced PDFs.

### Book status, collections and history

- Mark a book finished, rate or review it, or edit its metadata on one device, and the others match. Clearing a rating or review, or taking a book out of a collection, clears it on the others too.
- Collections and favorites follow the book, not its folder, so devices can organise files differently. Each device keeps its own sort order.
- Books read on another device appear in this device's History at the time they were read: after that device has synced (on opening the book if its Wi-Fi is on, otherwise at its next sync) and this one syncs next. The latest book read anywhere is the one KOReader reopens.
- A device's first sync doesn't overwrite what other devices already have.
- How far you've read shows in the file browser on every device, without opening the book (only on books that have a status there). It's for display: Concordance doesn't sync your place in the book, so where a book opens is up to KOReader's Progress sync. Opening a book doesn't send your older place unless you move. Marking a book unread in ZenOS clears its progress on the other devices. A Wallabag article at 100% on another device is archived as if you'd finished it here.

### Menu

Tools → Concordance, in the file browser and the reader:

| Item | What it does |
| --- | --- |
| Server: *name* | Where your data is kept: **Set up…** (the setup wizard), the server, and **Folder on server** |
| What to sync | **Reading statistics**, **Highlights, notes and bookmarks**, **Book status, collections and history**, all on by default. Each applies to every sync. While highlights or book data are off, your changes are still noted and sent once they're on again; nothing from other devices is put into your books |
| Status: synced … | When it last synced, or what's wrong. Opens the Status page (server, last syncs and errors, devices seen, books in several versions) with **Sync now** |
| Settings sync → Sync now / Preview changes / Log | Settings sync |
| More → Turn on Wi-Fi for automatic syncs | Off by default |
| More → Troubleshooting → Rebuild from server | Imports every device's files again; deletes nothing |
| More → Troubleshooting → Reset device ID | For a device restored from another's backup |
| Updates (*version*) → Check for updates / Automatic updates | Concordance's own updates; Athenæum checks for its own |

Each sync is also a gesture under General ("Concordance: sync statistics and highlights", "Concordance: sync settings", and so on).

### Concordance web

An optional web app that shows what Concordance keeps on your server. It runs as a Docker container on a machine that has the server's files in a folder (the WebDAV server itself, or a copy of the Dropbox folder kept with rclone) and only reads them.

- **Home**: reading time today, this week, month and year, streaks, a 12-month calendar, books in progress, recent highlights.
- **Books**: filter by status, collection, author, series or tag, search and sort, with tabs listing Authors, Series and Tags; each book shows its review, rating, reading time, highlights by chapter (downloadable as Markdown) and sessions.
- **Highlights**: every highlight and note, newest first, with search and a colour filter.
- **Statistics**: per year or all time, by month, time of day and day of the week.
- **Versions**: books known in more than one file, and how they were matched.
- Covers, descriptions, tags and series can come from your Calibre-Web Automated server.

Start it with `docker compose up -d`, setting `READING_DIR` to your server's `<folder>/Reading`, then open `http://<server>:8080`. Set `WEB_USERNAME` and `WEB_PASSWORD` to require a password. With Dropbox, keep a copy of `<folder>/Reading` on that machine with rclone, and point `READING_DIR` at it. See [concordance-web/README.md](../concordance-web/README.md).

## Using them together

With both installed, Athenæum knows what you've read on every device, and a book counts as one book however many times its file has changed.

### What you see

- **Downloaded books show it too, before you open them.** In ZenOS, a book downloaded into the library but not opened here yet shows its status and rating from your other devices. Once you open it, it has its own, kept in step by Concordance.
- **Details show your history.** A cloud book's details sheet adds a line such as "Finished · ★★★★☆ · Last read 12 Oct 2026 on Kobo Forma".
- **Mark cloud books from their details.** A cloud book's details sheet has a **Read status** menu, as in ZenOS's book menu (Unread, Reading, On hold or Finished), so you can mark a book you've read elsewhere (on paper, say) without downloading it. It syncs like any other status. Unread removes the book's status on every device, so it shows as new; opening it again marks it as reading.
- **History includes cloud books.** A book you read on another device appears in History under its title even if it isn't downloaded here; tap it to see its details and download it, or long-press it to remove it from History (in ZenOS, also from Home's Recently read). Once downloaded, the entry becomes the file.
- **The sleep screen shows it too.** With the sleep screen set to show the book cover, a book you read more recently on another device shows its cover here even if it isn't downloaded (Athenæum 0.11.4 or later). Athenæum fetches a full-size cover for it in the background; until then the smaller list cover is used. The cover updates the next time the device goes to sleep after a sync.
- **Metadata edits sync.** With Concordance syncing (a Dropbox or WebDAV server set up), ZenOS's metadata editor keeps an EPUB's edits in KOReader's custom metadata rather than writing them into the file, so they reach your other devices. On library books they show over the catalog's metadata.
- **Downloads open where you left off.** A book Athenæum has just downloaded is matched at once, so it opens with its status and highlights from other devices.

### Book versions

Editing a book on the server (a new cover, new tags) rewrites its file, so KOReader would see a new book. Concordance reads the book ID Calibre writes into each EPUB and treats files sharing it as versions of one book.

| Shared between versions | Same book ID | Same text too |
| --- | --- | --- |
| Status, rating, review, custom metadata | Yes | Yes |
| Reading progress (percentage) | No | Yes |
| Reading statistics | Yes | Yes |
| Highlights, bookmarks, handmade table of contents, hidden flows | No | Yes |
| Reading position (KOReader's Progress sync) | No | Yes |

Highlights and positions only cross between versions with the same text, so a different edition keeps its own.

Files sharing a book ID count as one book when their titles agree, their text is the same, or they share both of Calibre's IDs. A retitled new edition with different text and only one ID in common is kept apart; so are different books that share an ID by mistake.

With Athenæum, catalog books in its folder are recognised whether or not they've been opened. A file with no book ID of its own (a PDF, or an EPUB without one) that Athenæum matches by title shares status, rating and statistics with its catalog book; an EPUB with its own ID goes by that instead. If Athenæum stops matching a file to a book, the device that made the match withdraws it at its next sync.

Tools → Concordance → **Status** shows how many books are known in more than one version; Concordance web's **Versions** page lists them.

## Tips and troubleshooting

| Problem | What to do |
| --- | --- |
| Statistics missing on a device | Concordance → More → Troubleshooting → Rebuild from server (adds only, never deletes) |
| Device restored from another device's backup | Concordance → More → Troubleshooting → Reset device ID |
| "Removed highlights waiting for you" in the menu | Choose whether to restore them here or remove them everywhere |
| Pulled settings waiting for a restart | Restart KOReader, or discard them from the menu to keep this device's settings until the next settings sync |
| Moving to another server | Copy the whole folder to the new server, then choose it under Concordance → Server on each device |

Things to avoid:

- Don't sync books' `.sdr` folders, `docsettings/`, `history.lua` or `collection.lua` with settings sync or another file sync; Concordance already handles them.
- Don't copy Concordance or Athenæum between devices with settings sync; they update themselves.
- Reading statistics and history entries you remove on one device stay on the others: to clear statistics everywhere, reset them on every device and remove the server's files by hand. Other deletions (highlights, ratings, reviews, collections, listed settings files) do sync.
- Notes and reviews are sent as plain text to your server; passwords are never logged.

Log lines start with `Athenaeum:` or `Concordance:` in KOReader's `crash.log`.

For more detail, see [PLUGIN.md](PLUGIN.md), [SETTINGS.md](SETTINGS.md), [STATISTICS.md](STATISTICS.md) and [IDENTITY.md](IDENTITY.md).
