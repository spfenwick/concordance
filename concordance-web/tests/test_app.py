#!/usr/bin/env python3
"""Requests to the web app: signing in, forms, the settings page and what it
sends to a Calibre-Web server, and pages with unusual dates and titles.

    pip install -r requirements.txt -r tests/requirements.txt
    python3 concordance-web/tests/test_app.py
"""

from __future__ import annotations

import asyncio
import base64
import json
import logging
import os
import re
import stat
import sys
import tempfile
import threading
import time
import warnings
from datetime import date, datetime, timedelta
from http.server import ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent), str(HERE)]
tmp = tempfile.TemporaryDirectory()
DATA = Path(tmp.name) / "data"
os.environ.update(CONCORDANCE_DATA_DIR=str(DATA), CONCORDANCE_READING_DIR=tmp.name, WEB_USERNAME="", WEB_PASSWORD="")
warnings.filterwarnings("ignore", message="Using `httpx`")
logging.disable(logging.CRITICAL)

import fake_cwa  # noqa: E402
import sample_data  # noqa: E402

A, B = "a" * 32, "b" * 32
TODAY = date.today()
NOON = int(datetime(TODAY.year, TODAY.month, TODAY.day).timestamp()) + 60
sample_data.write(DATA, books=[(A, "戦争と平和", "Лев Толстой"), (B, 'Say "Émile"', "Rousseau")],
                  readings=[(A, 1, NOON, 60), (B, 1, NOON - 400 * 86400, 60)])

from starlette.testclient import TestClient  # noqa: E402

from app import main  # noqa: E402
from app.cwa import CWAError, Client  # noqa: E402

main.library.reload()
failures = checks = 0


def check(cond, msg: str) -> None:
    global failures, checks
    checks += 1
    if not cond:
        failures += 1
        print("FAIL:", msg)


def browser() -> TestClient:
    return TestClient(main.app, raise_server_exceptions=False, follow_redirects=False)


def token(c: TestClient, page: str = "/settings") -> str:
    m = re.search(r'name="form_token" value="([^"]+)"', c.get(page).text)
    return m.group(1) if m else ""


def server() -> tuple[ThreadingHTTPServer, str]:
    srv = ThreadingHTTPServer(("127.0.0.1", 0), fake_cwa.Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_port}"


def login(user: str, password: str, encoding: str = "utf-8") -> str:
    return "Basic " + base64.b64encode(f"{user}:{password}".encode(encoding)).decode()


# Forms: only from this app's own pages ----------------------------------------------------

c = browser()
good = token(c)
check(good, "the settings form has a token")
check(token(c, "/") == good, "every page of a browser has the same token")
check(token(browser()) != good, "another browser has another")
main.settings.update(cwa_username="kept")
for what, headers, data in [
    ("no token", {}, {}),
    ("a wrong token", {}, {"form_token": "x" * len(good)}),
    ("a token outside ASCII", {}, {"form_token": "é"}),
    ("another site's Origin, no token", {"Origin": "https://evil.example"}, {}),
    ("another browser's token", {}, {"form_token": token(browser())}),
    ("the token, but another site", {"Sec-Fetch-Site": "cross-site"}, {"form_token": good}),
]:
    for path in ("/settings", "/sync"):
        r = c.post(path, data={"action": "remove", **data}, headers=headers)
        check(r.status_code == 403, f"{path}: {what}: refused (got {r.status_code})")
check(browser().post("/settings", data={"action": "remove", "form_token": good}).status_code == 403,
      "the token without its cookie: refused")
check(main.settings.get("cwa_username") == "kept", "nothing changed by the refused ones")
check(not main.syncer._wake.is_set(), "and no import asked for")
r = c.post("/sync", data={"form_token": good, "next": "/books"}, headers={"Origin": "https://proxy.example"})
check(r.status_code == 303 and r.headers["location"] == "/books", "with the token: accepted, whatever a proxy does to Host")
check(main.FORM_COOKIE in c.cookies and "httponly" in browser().get("/").headers["set-cookie"].lower(), "the cookie isn't for scripts")
check("secure" in TestClient(main.app, base_url="https://testserver").get("/").headers["set-cookie"].lower(), "Secure over HTTPS")
check(main.Settings(DATA / "settings.json").form_key() == main.settings.form_key(), "tokens outlive a restart")
main.settings.update(cwa_username="")
e = browser()
r = e.get("/settings", headers={"Cookie": f"{main.FORM_COOKIE}="})
check(main.FORM_COOKIE in r.headers.get("set-cookie", ""), "an empty cookie is replaced")

# Settings: the login only goes to the server it was given for --------------------------------

(srv, base), (other, other_base) = server(), server()
hits = fake_cwa.Handler.hits
opds = base + "/opds"


def save(**form):
    hits.clear()
    return c.post("/settings", data={"form_token": good, "action": "save", **form})


r = save(cwa_url=opds, cwa_username="reader", cwa_password="wrong")
check("refused the username or password" in r.text and "Nothing was saved" in r.text, "a wrong password is reported")
check(main.settings.get("cwa_url") == "" and main.settings.get("cwa_password") == "", "and not saved")
check(f'value="{opds}"' in r.text and 'value="reader"' in r.text and "wrong" not in r.text, "the form keeps what was typed, not the password")
r = save(cwa_url=opds, cwa_username="reader", cwa_password="secret")
check("notice=Connected" in r.headers.get("location", ""), "the right one is saved")
check(main.settings.get("cwa_password") == "secret", "with its password")
r = save(cwa_url=base + "/opds/", cwa_username="reader", cwa_password="")
check("notice=Connected" in r.headers.get("location", ""), "the same server, password left empty: the saved one is used")
main.settings.update(cwa_url=opds)
r = save(cwa_url=other_base + "/opds", cwa_username="reader", cwa_password="")
check(hits and not any(a == login("reader", "secret") for _, a in hits), "another server isn't sent the saved password")
check("enter the password" in r.text, "and the page says to enter it")
check(main.settings.get("cwa_url") == opds and main.settings.get("cwa_password") == "secret", "the saved settings stay")
for bad in ("http://h:notaport/x", "http://[bad/", "http://" + "a" * 70 + ".com/", "http://127.0.0.1:1/", "ftp://x/"):
    r = save(cwa_url=bad, cwa_username="reader", cwa_password="x")
    check(r.status_code == 200 and "didn't work" in r.text, f"{bad}: reported (got {r.status_code})")
check(main.settings.get("cwa_url") == opds, "bad addresses aren't saved")
mode = stat.S_IMODE((DATA / "settings.json").stat().st_mode)
check(mode == 0o600, f"settings.json is private ({mode:o})")
left = DATA / "settings.tmp"
left.write_text("")
left.chmod(0o644)
main.settings.update(cwa_url=opds)
check(stat.S_IMODE((DATA / "settings.json").stat().st_mode) == 0o600, "though a temporary file was left behind")

# The client: only HTTP(S), only the configured server ---------------------------------------

client = Client(opds, "reader", "secret")


def refused(url: str, cl: Client = client) -> str:
    hits.clear()
    try:
        cl.get(url)
    except CWAError as e:
        return str(e)
    except Exception as e:  # noqa: BLE001
        return check(False, f"{url}: {type(e).__name__} instead of CWAError") or ""
    return ""


secret = Path(tmp.name) / "local.txt"
secret.write_text("local")
check(refused(f"file://{secret}"), "file:// refused")
check(refused("data:text/plain,x") and refused("ftp://127.0.0.1/x"), "data: and ftp: refused")
check(refused(other_base + "/opds") and not hits, "a link to another server isn't followed")
check("another server" in refused("http://books.example.com/x", Client("https://books.example.com/opds", "u", "p")),
      "nor one from HTTPS to HTTP")
fake_cwa.EXTRA["/away"] = (302, b"", "text/plain", {"Location": other_base + "/opds"})
refused(base + "/away")
check([p for p, _ in hits] == ["/away", "/opds"] and hits[0][1] and hits[1][1] is None,
      f"a redirect to another server doesn't take the login along: {hits}")
fake_cwa.EXTRA["/near"] = (302, b"", "text/plain", {"Location": "/opds"})
hits.clear()
check(client.get(base + "/near")[0] == 200 and hits[1][1] == login("reader", "secret"), "a redirect on the same server does")
fake_cwa.EXTRA["/file"] = (302, b"", "text/plain", {"Location": f"file://{secret}"})
check(refused(base + "/file"), "a redirect to a file refused")
fake_cwa.EXTRA["/short"] = (200, b"x", "text/plain", {"Content-Length": "100"})
check(refused(base + "/short"), "a reply cut short is reported")

# A catalog with covers and links elsewhere.
main.cwa.refresh_catalog()
check(main.cwa.last_error == "" and len(main.cwa.by_uuid) == 4, f"the catalog is read: {main.cwa.last_error}")
page = fake_cwa.feed("All", [fake_cwa.book(11, fake_cwa.BOOKS[0][1], "P").replace("/opds/cover/11", f"file://{secret}"),
                             fake_cwa.book(12, fake_cwa.BOOKS[1][1], "M")])
fake_cwa.EXTRA["/opds/books/letter/00"] = (200, page)
main.cwa.refresh_catalog()
check(list(main.cwa.by_uuid) == [fake_cwa.BOOKS[1][1]], "a cover that isn't on the server is left out")
fake_cwa.EXTRA["/opds/books/letter/00"] = (200, fake_cwa.feed("All", [], other_base + "/more"))
main.cwa.refresh_catalog()
check("another server" in main.cwa.last_error, f"a next page elsewhere is a problem to report: {main.cwa.last_error}")
fake_cwa.EXTRA["/opds/books/letter/00"] = (200, fake_cwa.feed("All", [], "http://[bad"))
main.cwa.refresh_catalog()
check(main.cwa.last_error and "failed:" not in main.cwa.last_error, f"so is a broken link: {main.cwa.last_error}")
fake_cwa.EXTRA.clear()

# The server changed while its catalog was being read.
cwa = main.cwa
srv2, base2 = server()
first, real_crawl = cwa.url, cwa._crawl
crawled = []


def crawl_and(change):
    def crawl(cl):
        crawled.append(cl.url)
        result = real_crawl(cl)
        if len(crawled) == 1:
            change()
        return result
    crawled.clear()
    cwa._crawl = crawl
    cwa.refresh_catalog()
    cwa._crawl = real_crawl


def move():
    main.settings.update(cwa_url=base2)
    cwa.forget()


crawl_and(move)
check(crawled == [first, base2], f"the server changed while reading: the new one is read next ({crawled})")
check(cwa.catalog_url == base2 and cwa.by_uuid and all(h.startswith(base2) for h in cwa.by_uuid.values()),
      f"and only its catalog kept ({cwa.catalog_url})")
check(json.loads(cwa.catalog_path.read_text())["url"] == base2, "in the file too")


def remove():
    main.settings.update(cwa_url="")
    cwa.forget()


crawl_and(remove)
check(not cwa.by_uuid and not cwa.read_at and not cwa.catalog_path.exists(), "removed while reading: nothing kept")
check(not cwa.crawling, "and it's not left reading")


def remove_and_fail():
    remove()
    raise CWAError("the old server is down")


main.settings.update(cwa_url=first)
crawl_and(remove_and_fail)
check(cwa.last_error == "", f"nor the old server's errors ({cwa.last_error})")
main.settings.update(cwa_url=first)
cwa.refresh_catalog()

# Saved again for the same server.
check(cwa.by_uuid and not cwa.catalog_due(), "the catalog has just been read")
r = save(cwa_url=first, cwa_username="reader", cwa_password="secret")
check("notice=Connected" in r.headers.get("location", "") and cwa.catalog_due() and cwa.by_uuid,
      "saved again: the catalog is read again, what's there kept meanwhile")
cwa.refresh_catalog()
crawl_and(cwa.read_again)
check(len(crawled) == 2 and not cwa.catalog_due(), f"saved while reading: read again with the new login ({len(crawled)})")
main.settings.update(cwa_username="someone")
r = save(cwa_url=first, cwa_username="reader", cwa_password="secret")
check("notice=Connected" in r.headers.get("location", "") and not cwa.by_uuid, "another account: the old one's catalog is dropped")
cwa.refresh_catalog()

# Covers forgotten while one is sent.
href = next(iter(cwa.by_uuid.values()))
real_get = Client.get


def get_and_forget(self, *a, **k):
    result = real_get(self, *a, **k)
    cwa.forget()
    return result


Client.get = get_and_forget
got = cwa.cover(href)
Client.get = real_get
check(got and got[1] == "image/png", "covers forgotten while one is fetched: it's still sent")
check(not list(cwa.dir.glob("*")), "but not kept")
check(cwa.cover(href) and len(list(cwa.dir.glob("*"))) == 2, "fetched again, it is, with no temporary files left")
for f in cwa.dir.glob("*.json"):
    f.write_text('{"type": "ima')  # cut short, by an older version
check(cwa.cover(href), "a cover whose record was cut short is fetched again")
for f in cwa.dir.glob("*"):
    if f.suffix != ".json":
        f.unlink()
check(cwa.cover(href), "and one whose image is gone")
cwa.refresh_catalog()
srv2.shutdown()

# Dates --------------------------------------------------------------------------------------

last_year = TODAY - timedelta(days=400)
for path, want in [
    ("/stats", 200), ("/stats?year=all", 200), (f"/stats?year={TODAY.year}", 200), (f"/stats?year={last_year.year}", 200),
    ("/stats?year=0", 404), ("/stats?year=1", 404), ("/stats?year=9999", 404), ("/stats?year=10000", 404),
    ("/stats?year=-5", 404), (f"/stats?year={TODAY.year + 4}", 404), ("/stats?year=x", 200), ("/stats?year=" + "9" * 5000, 200),
    (f"/day/{TODAY}", 200), (f"/day/{last_year}", 200), ("/day/1970-01-01", 200), ("/day/1969-12-31", 200),
    ("/day/0001-01-01", 404), ("/day/9999-12-31", 404), (f"/day/{TODAY + timedelta(days=2)}", 404), ("/day/x", 404),
    ("/?month=0001-01", 200), ("/?month=1969-12", 200), ("/?month=9999-12", 200), ("/?month=x", 200),
]:
    r = c.get(path)
    check(r.status_code == want, f"{path[:40]}: {want} (got {r.status_code})")
    check(not re.search(r'viewBox="[^"]*-\d', r.text), f"{path[:40]}: no chart with a negative size")
check(f"/day/{TODAY + timedelta(days=1)}" not in c.get(f"/day/{TODAY}").text, "today's page has no next day")
check("month=1969-11" not in c.get("/?month=1969-12").text, "the first month has no month before it")

# With no readings at all, and with one on the last day there is.
snap = main.snapshot
for daily, day, want in [({}, TODAY, 200), ({}, TODAY + timedelta(days=1), 404), ({date.max: 60}, date.max, 200)]:
    main.snapshot = lambda daily=daily: (*snap()[:4], daily, snap()[5])
    r = c.get(f"/day/{day}")
    check(r.status_code == want, f"/day/{day} with {len(daily)} days of reading: {want} (got {r.status_code})")
main.snapshot = snap

# Titles in a download's name ------------------------------------------------------------------

r = c.get(f"/book/{A}/highlights.md")
check(r.status_code == 200, f"highlights of a book with a title outside Latin-1 (got {r.status_code})")
cd = r.headers.get("content-disposition", "")
check("filename*=UTF-8''%E6%88%A6%E4%BA%89%E3%81%A8%E5%B9%B3%E5%92%8C.md" in cd and 'filename="highlights.md"' in cd, f"named after it: {cd}")
cd = c.get(f"/book/{B}/highlights.md").headers.get("content-disposition", "")
check('filename="Say __mile_.md"' in cd, f"a plain name for old browsers: {cd}")
check(cd.isascii() and "filename*=UTF-8''Say%20_%C3%89mile_.md" in cd, f"and the full one: {cd}")

# Values that aren't text, and databases not ready ----------------------------------------------

odd = {"text": 1984, "note": ["x"], "chapter": 7, "color": "a&b=c", "drawer": "lighten", "datetime": 5, "page": "/p[1]", "pos0": "/p[1]"}
sample_data.write(DATA, books=[(A, "T", "Au")], readings=[(A, 1, NOON, 60)],
                  props=[(A, "meta.title", 5, 1984), (A, "meta.authors", 5, 42), (A, "meta.series", 5, 7),
                         (A, "meta.keywords", 5, 3.5), (A, "meta.description", 5, {"x": 1}), (A, "status", 5, ["odd"]),
                         (A, "note", 5, 12)],
                  highlights=[(A, "rolling", f"k{i}", 5, "d", f"h{i}", {**odd, "text": i}) for i in range(60)]
                  + [(A, "paging", "p", 5, "d", "h", {"text": "t", "page": 1, "pos0": {"y": "?"}, "drawer": "x"}),
                     (A, "paging", "q", 5, "d", "h", {"text": "t", "page": 1, "pos0": {"y": 3}, "drawer": "x"})])
main.library.reload()
for path in ("/", "/books", "/books?q=1984", "/authors", "/series", "/tags", f"/book/{A}", f"/book/{A}/highlights.md",
             "/highlights", "/highlights?q=7", "/collections", "/versions", "/status", "/stats"):
    r = c.get(path)
    check(r.status_code == 200, f"{path} with values that aren't text (got {r.status_code})")
check("1984" in c.get("/books").text, "a title that's a number is shown")
r = c.get("/highlights?color=a%26b%3Dc&notes=")
check("color=a%26b%3Dc&amp;" in r.text or "color=a%26b%3Dc&" in r.text, "the next page keeps a color with an & in it")

in_loop = []


def watch(name):
    real = getattr(main.library, name)

    def run(*args):
        try:
            asyncio.get_running_loop()
            in_loop.append(name)
        except RuntimeError:
            pass
        return real(*args)
    setattr(main.library, name, run)
    return real


reals = {n: watch(n) for n in ("sessions", "daily_for", "daily_books", "period_stats")}
for path in ("/", f"/book/{A}", f"/day/{TODAY}", "/stats"):
    check(c.get(path).status_code == 200, f"{path}: still there")
check(not in_loop, f"database queries don't hold up other requests (in the event loop: {in_loop})")
for n, real in reals.items():
    setattr(main.library, n, real)

# The first import is still creating the databases: files without tables.
for name in ("statistics.sqlite3", "state.sqlite3"):
    (DATA / name).unlink()
    (DATA / name).touch()
for path in ("/", f"/book/{A}", f"/day/{TODAY}", "/stats", "/status"):
    r = c.get(path)
    check(r.status_code == 200, f"{path} while the databases are created (got {r.status_code})")
fresh = main.Library(DATA)
fresh.reload()
check(fresh.loaded_at is None, "nothing is loaded from them, and nothing raised")


# Stopping the server stops the import that's running.
async def stop_midway() -> tuple[bool, float]:
    pid_file = Path(tmp.name) / "pid"
    s = main.Syncer(fresh, ["sh", "-c", f"echo $$ > {pid_file}; exec sleep 60"], 60)
    s.start()
    for _ in range(100):
        if pid_file.exists() and pid_file.read_text().strip():
            break
        await asyncio.sleep(0.05)
    began = time.monotonic()
    await s.stop()
    try:
        os.kill(int(pid_file.read_text()), 0)
        return False, time.monotonic() - began
    except ProcessLookupError:
        return True, time.monotonic() - began

gone, took = asyncio.run(stop_midway())
check(gone and took < 10, f"stopping ends the running import ({took:.1f} s)")

# Data that couldn't be loaded after an import is loaded after a later one,
# and the problem is shown until then.
async def reload_fails() -> list:
    s = main.Syncer(main.library, ["echo", '{"changed": true}'], 60)
    real, loads, seen = main.library.reload, [], []

    def reload():
        loads.append(1)
        if len(loads) < 3:
            raise RuntimeError("busy")
        real()
    main.library.reload = reload
    try:
        for _ in range(4):
            await s.run_once()
            seen.append((len(loads), bool(s.state.last_error)))
            s.cmd = ["echo", '{"changed": false}']
    finally:
        del main.library.reload
    return seen

sample_data.write(DATA, books=[(A, "T", "Au")], readings=[(A, 1, NOON, 60)])
got = asyncio.run(reload_fails())
check(got == [(1, True), (2, True), (3, False), (3, False)], f"a failed load is tried again (got {got})")

# "N/A": what KOReader's statistics have for a book without a title or authors.
sample_data.write(DATA, books=[(A, "N/A", "N/A"), (B, "T", "N/A")], readings=[(A, 1, NOON, 60), (B, 1, NOON, 60)])
main.library.reload()
check("N/A" not in c.get("/authors").text and "N/A" not in c.get("/books").text, "N/A isn't an author or a title")

# Times no clock should give: far in the future, and none a date can say.
sample_data.write(DATA, books=[(A, "T", "Au")], readings=[(A, 1, NOON, 60), (A, 2, 253402250000, 60)],
                  props=[(A, "status", 2 ** 50, "complete")])
main.library.reload()
r = c.get(f"/book/{A}")
check(r.status_code == 200 and len(r.content) < 200_000, f"a reading in 9999: {r.status_code}, {len(r.content)} bytes")
check(c.get("/stats").status_code == 200 and c.get("/stats?year=all").status_code == 200, "statistics with a status set far in the future")
sample_data.write(DATA, books=[(A, "T", "Au")], readings=[(A, 1, NOON, 60), (A, 2, 253402300800 + 86400, 60)])
main.library.reload()
check(list(main.library.daily) == [TODAY], "a reading after the year 9999 has no day")
for path in ("/", "/books", f"/book/{A}", f"/day/{TODAY}", "/stats", "/stats?year=all", "/versions"):
    check(c.get(path).status_code == 200, f"{path} with a reading after the year 9999")
for days, scope, most in [(80, "per day", 81), (900, "per week", 131), (2000, "per month", 68), (9000, "per year", 27)]:
    first = TODAY - timedelta(days=days)
    svg, got = main._book_chart({first: 60, TODAY: 120}, first, TODAY)
    check(got == scope and str(svg).count("data-tip") <= most, f"{days} days of reading: {scope}, {str(svg).count('data-tip')} bars")

# Signing in, and headers ----------------------------------------------------------------------

for path in ("/", "/static/app.js", "/nowhere"):
    h = c.get(path).headers
    check(h.get("x-content-type-options") == "nosniff" and h.get("x-frame-options") == "DENY", f"{path}: headers")
main.USERNAME, main.PASSWORD = "ü", "pässword"
for what, value, want in [
    ("right", login("ü", "pässword").encode(), 200),
    ("wrong password", login("ü", "password").encode(), 401),
    ("not UTF-8 inside", login("ü", "pässword", "latin-1").encode(), 401),
    ("not UTF-8", b"Basic \xff\xfe", 401),
    ("not base64", b"Basic !", 401),
    ("another scheme", b"Bearer x", 401),
]:
    r = c.get("/", headers=[(b"authorization", value)])
    check(r.status_code == want, f"login, {what}: {want} (got {r.status_code})")
r = c.get("/")
check(r.status_code == 401 and r.headers.get("x-frame-options") == "DENY", "no login: refused, with the headers")
check(c.get("/health").status_code == 200, "/health is open")
main.USERNAME = main.PASSWORD = ""
check(main.auth_warning("u", "") and main.auth_warning("", "p") and not main.auth_warning("u", "p")
      and not main.auth_warning("", ""), "a warning when only one of the two is set")

srv.shutdown()
other.shutdown()
print(f"concordance-web app tests: {checks} checks, {failures} failures")
sys.exit(1 if failures else 0)
