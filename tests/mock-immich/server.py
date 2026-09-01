#!/usr/bin/env python3
"""Minimal Immich 3.1 API stand-in for exercising the background plugin.

    python3 tests/mock-immich/server.py [port]

API key: test-key-123. Shared link key: SHARE123. MOCK_DENY=person.read,tag.read
(comma-separated Immich permissions) answers those endpoints with 403 to
exercise the permission probe. Generates its own images
into ./img on first run (needs ImageMagick's `magick`, else solid PNGs).

For screenshots against a live shell: MOCK_ANYKEY=1 accepts whatever API
key the plugin already holds (so the keyring is left alone), and
MOCK_META=<json file> overrides per-asset fields — {"<file>": {"city": …,
"country": …, "taken": …, "name": …}} keyed by the image file stem, plus an
optional "account" name — so captions match real photos dropped into ./img.
"""
import json, os, subprocess, sys, struct, time, zlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs

HERE = os.path.dirname(os.path.abspath(__file__))
IMG = os.path.join(HERE, "img")
KEY = "test-key-123"
SHARE = "SHARE123"
U = "%08x-0000-4000-8000-%012x"
# id, file, w, h, orientation, album, favorite, rating, taken, city, country, person, tag
ASSETS = [
  (U % (1,1), "1", 1920, 1080, "1", "a", True,  5, "2024-03-12T10:00:00.000Z", "Lisbon", "Portugal", "p1", "t1"),
  (U % (2,2), "2", 1920, 1080, "1", "a", False, 3, "2023-07-01T10:00:00.000Z", "Paris",  "France",   "p1", ""),
  (U % (3,3), "3", 1080, 1920, "1", "a", True,  0, "2022-01-05T10:00:00.000Z", "",       "",         "",   "t1"),
  (U % (4,4), "4", 2560, 1440, "1", "b", False, 4, "2025-05-20T10:00:00.000Z", "Oslo",   "Norway",   "p2", ""),
  (U % (5,5), "5", 1080, 1920, "6", "b", False, 0, "2021-11-11T10:00:00.000Z", "",       "",         "",   ""),
  (U % (6,6), "6", 1600, 1200, "1", "b", True,  2, "2020-02-02T10:00:00.000Z", "Rome",   "Italy",    "p2", "t2"),
  (U % (7,7), "7", 1920, 1080, "1", "",  False, 0, "2019-09-09T10:00:00.000Z", "",       "",         "",   ""),   # not in any album
]
ALBUMS = {"a": ("a0000000-0000-4000-8000-00000000000a", "Holidays"), "b": ("b0000000-0000-4000-8000-00000000000b", "Wallpapers")}
PEOPLE = {"p1": ("c0000000-0000-4000-8000-0000000000p1".replace("p", "0"), "Alice"), "p2": ("c0000000-0000-4000-8000-000000000002", "Bob")}
PEOPLE["p1"] = ("c0000000-0000-4000-8000-000000000001", "Alice")
TAGS = {"t1": ("d0000000-0000-4000-8000-000000000001", "beach"), "t2": ("d0000000-0000-4000-8000-000000000002", "city")}
DENY = set(p for p in os.environ.get("MOCK_DENY", "").split(",") if p)
ANYKEY = os.environ.get("MOCK_ANYKEY", "") != ""
# MOCK_REDIRECT=1: /api/albums answers 302 to /api/albums-moved, which serves
# the list. The client must NOT follow it (it would forward the key).
REDIRECT = os.environ.get("MOCK_REDIRECT", "") != ""
# MOCK_VERSION_REDIRECT=1: the unauthenticated /api/server/version probe
# answers 302 to another host. The client must report it, not follow it.
VERSION_REDIRECT = os.environ.get("MOCK_VERSION_REDIRECT", "") != ""
# MOCK_VERSION_JUNK=1: the version document carries a non-numeric minor and
# a null patch, to exercise the probe's reduction of every part to a number.
VERSION_JUNK = os.environ.get("MOCK_VERSION_JUNK", "") != ""
# MOCK_HUGE=<bytes>: /api/albums streams a chunked (no Content-Length) JSON
# array of about that many bytes, to exercise the response-size cap.
HUGE = int(os.environ.get("MOCK_HUGE", "0") or 0)
# MOCK_ALBUMS=<n>: /api/albums lists n generated albums, to exercise the
# list cap.
MANY_ALBUMS = int(os.environ.get("MOCK_ALBUMS", "0") or 0)
# MOCK_SLOW=<seconds>: /api/albums and image downloads wait that long before
# answering, so a test can look at process command lines mid-request.
SLOW = float(os.environ.get("MOCK_SLOW", "0") or 0)
META = json.load(open(os.environ["MOCK_META"])) if os.environ.get("MOCK_META") else {}
COLORS = ["tomato", "steelblue", "seagreen", "goldenrod", "slateblue", "darkorange", "orchid"]

def ensure_images():
  os.makedirs(IMG, exist_ok=True)
  for a, color in zip(ASSETS, COLORS):
    path = os.path.join(IMG, a[1] + ".jpg")
    if os.path.exists(path): continue
    try:
      subprocess.run(["magick", "-size", "%dx%d" % (a[2], a[3]), "gradient:%s-black" % color, "-gravity", "center",
                      "-pointsize", "120", "-fill", "white", "-annotate", "0", "photo " + a[1], path], check=True)
    except Exception:
      # Tiny valid PNG so the pipeline still runs without ImageMagick.
      raw = b"".join(b"\x00" + b"\x80\x80\x80" * 4 for _ in range(4))
      def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
      png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
      open(path.replace(".jpg", ".png"), "wb").write(png)

def dto(a):
  m = META.get(a[1], {})
  return {"id": a[0], "type": "IMAGE", "originalFileName": m.get("name", a[1] + ".jpg"), "isFavorite": a[6],
          "exifInfo": {"exifImageWidth": a[2], "exifImageHeight": a[3], "orientation": a[4],
                       "dateTimeOriginal": m.get("taken", a[8]), "city": m.get("city", a[9]) or None,
                       "country": m.get("country", a[10]) or None, "rating": a[7]}}

class H(BaseHTTPRequestHandler):
  def log_message(self, f, *args): sys.stderr.write("%s %s\n" % (self.command, self.path))
  def send_json(self, obj, code=200):
    b = json.dumps(obj).encode(); self.send_response(code)
    self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
  def auth(self, allow_share=False):
    if self.headers.get("x-api-key") == KEY or (ANYKEY and self.headers.get("x-api-key")): return "key"
    q = parse_qs(urlparse(self.path).query)
    if allow_share and (self.headers.get("x-immich-share-key") == SHARE or q.get("key", [None])[0] == SHARE): return "share"
    self.send_json({"message": "Invalid API key"}, 401); return None
  def denied(self, perm):
    if perm in DENY: self.send_json({"message": "Forbidden", "error": "Forbidden", "statusCode": 403}, 403); return True
    return False
  def do_GET(self):
    p = urlparse(self.path).path
    if p == "/api/server/version":
      if VERSION_REDIRECT:
        self.send_response(302); self.send_header("Location", "https://photos.example.invalid/api/server/version"); self.send_header("Content-Length", "0"); self.end_headers(); return
      if VERSION_JUNK: return self.send_json({"major": 3, "minor": "<img src=x>", "patch": None})
      return self.send_json({"major": 3, "minor": 1, "patch": 0})
    if p == "/api/shared-links/me":
      if not self.auth(allow_share=True): return
      return self.send_json({"id": "s", "type": "ALBUM", "key": SHARE, "album": {"id": ALBUMS["b"][0], "albumName": "Wallpapers", "assets": [dto(a) for a in ASSETS if a[5] == "b"]}, "assets": []})
    if p.startswith("/api/assets/") and (p.endswith("/thumbnail") or p.endswith("/original")):
      if not self.auth(allow_share=True): return
      if self.denied("asset.download" if p.endswith("/original") else "asset.view"): return
      if SLOW: time.sleep(SLOW)
      aid = p.split("/")[3]
      for a in ASSETS:
        if a[0] == aid:
          for ext in ("jpg", "png"):
            f = os.path.join(IMG, a[1] + "." + ext)
            if os.path.exists(f):
              data = open(f, "rb").read(); self.send_response(200); self.send_header("Content-Type", "image/" + ("jpeg" if ext == "jpg" else "png"))
              self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); return
      return self.send_json({"message": "not found"}, 404)
    if not self.auth(): return
    if p == "/api/users/me" and self.denied("user.read"): return
    if p == "/api/albums" and self.denied("album.read"): return
    if p == "/api/people" and self.denied("person.read"): return
    if p == "/api/tags" and self.denied("tag.read"): return
    if p == "/api/users/me": return self.send_json({"name": META.get("account", "Mock User"), "email": "mock@example.com"})
    if p == "/api/albums" and SLOW: time.sleep(SLOW)
    if p == "/api/albums" and REDIRECT:
      self.send_response(302); self.send_header("Location", "/api/albums-moved"); self.send_header("Content-Length", "0"); self.end_headers(); return
    if p == "/api/albums" and HUGE:
      self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
      item = json.dumps({"id": ALBUMS["a"][0], "albumName": "x" * 1000, "assetCount": 1, "shared": False}).encode()
      sent, first = 0, True
      try:
        self.wfile.write(b"1\r\n[\r\n")
        while sent < HUGE:
          blk = (b"" if first else b",") + item; first = False
          self.wfile.write(b"%x\r\n%s\r\n" % (len(blk), blk)); sent += len(blk)
        self.wfile.write(b"1\r\n]\r\n0\r\n\r\n")
      except (BrokenPipeError, ConnectionResetError):
        pass
      return
    if p == "/api/albums" and MANY_ALBUMS:
      return self.send_json([{"id": U % (1000 + i, i), "albumName": "Album %05d" % i, "assetCount": 1, "shared": False} for i in range(MANY_ALBUMS)])
    if p in ("/api/albums", "/api/albums-moved"): return self.send_json([{"id": i, "albumName": n, "assetCount": sum(1 for a in ASSETS if a[5] == k), "shared": k == "b"} for k, (i, n) in ALBUMS.items()])
    if p == "/api/people": return self.send_json({"total": 2, "hidden": 0, "people": [{"id": i, "name": n} for i, n in PEOPLE.values()]})
    if p == "/api/tags": return self.send_json([{"id": i, "value": n, "name": n} for i, n in TAGS.values()])
    self.send_json({"message": "nope"}, 404)
  def do_POST(self):
    if not self.auth(): return
    if self.denied("asset.read"): return
    body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0")) or b"{}") or b"{}")
    if urlparse(self.path).path != "/api/search/metadata": return self.send_json({"message": "nope"}, 404)
    sel = list(ASSETS)
    if body.get("albumIds"):
      keys = [k for k, (i, n) in ALBUMS.items() if i in set(body["albumIds"])]; sel = [a for a in sel if a[5] in keys]
    if body.get("isFavorite"): sel = [a for a in sel if a[6]]
    if body.get("isNotInAlbum"): sel = [a for a in sel if a[5] == ""]
    if body.get("personIds"):
      pids = set(body["personIds"]); sel = [a for a in sel if a[11] and PEOPLE[a[11]][0] in pids]
    if body.get("tagIds"):
      tids = set(body["tagIds"]); sel = [a for a in sel if a[12] and TAGS[a[12]][0] in tids]
    if body.get("rating") is not None: sel = [a for a in sel if a[7] == int(body["rating"])]
    if body.get("takenAfter"): sel = [a for a in sel if a[8] >= body["takenAfter"]]
    if body.get("takenBefore"): sel = [a for a in sel if a[8] <= body["takenBefore"]]
    items = [dto(a) for a in sel]
    page = int(body.get("page") or 1); size = 2  # tiny pages to exercise pagination
    chunk = items[(page - 1) * size:page * size]; nxt = str(page + 1) if page * size < len(items) else None
    self.send_json({"albums": {"total": 0, "count": 0, "items": [], "facets": []},
                    "assets": {"total": len(items), "count": len(chunk), "items": chunk, "facets": [], "nextPage": nxt}})

if __name__ == "__main__":
  ensure_images()
  port = int(sys.argv[1]) if len(sys.argv) > 1 else 2283
  HTTPServer(("127.0.0.1", port), H).serve_forever()
