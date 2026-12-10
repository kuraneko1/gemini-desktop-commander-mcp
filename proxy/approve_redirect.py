#!/usr/bin/env python3
"""Serve an OAuth approval redirect Location behind a short one-shot token URL.

The Location produced by approve_latest.py is ~1,200 characters of
high-entropy text (the `state` parameter alone is ~1,000). If an agent or a
human copies it through chat, part of it can silently change, and Google
then rejects the redirect (KeymasterException: Ciphertext HMAC does not
verify). This helper avoids transcription entirely:

1. Save the Location to a 0600 file under the config directory:
       (umask 077 && python3 proxy/approve_latest.py | grep '^LOCATION:' | sed 's/^LOCATION: //' > ~/.config/mcp-auth-proxy/loc.txt)
2. Run this script. It prints a random one-shot path (192-bit token) and
   exits automatically after the first redirect or after TTL seconds (default 180).
3. Expose this port on a spare public route (e.g. `tailscale funnel
   --bg --https=10000 http://127.0.0.1:18799`) and open
   https://<host>:10000/go-<token> in the browser that started the flow.
4. Afterwards: turn the funnel route off (`tailscale funnel --https=10000 off`)
   and remove the location file (`rm -f ~/.config/mcp-auth-proxy/loc.txt`).

Usage: approve_redirect.py [location_file] [port] [ttl_seconds]

Each connection is served on its own thread with a short socket timeout,
so idle or slow connections (scanners, a half-open browser socket) can
neither block the real redirect nor keep the helper alive past the TTL.
"""
import hmac
import os
import secrets
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONN_TIMEOUT = 10  # seconds a client connection may stay idle / stall

LOC_FILE = os.path.expanduser(
    sys.argv[1] if len(sys.argv) > 1 else "~/.config/mcp-auth-proxy/loc.txt"
)
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 18799
TTL = int(sys.argv[3]) if len(sys.argv) > 3 else 180

with open(LOC_FILE, "rb") as f:
    _raw = f.read()
# Windows PowerShell may write the file as UTF-16 ("> loc.txt") or with a BOM.
if _raw.startswith((b"\xff\xfe", b"\xfe\xff")):
    location = _raw.decode("utf-16").strip()
else:
    location = _raw.decode("utf-8-sig").strip()

if not location or not location.isascii() or "\r" in location or "\n" in location \
        or urllib.parse.urlsplit(location).scheme != "https":
    raise SystemExit("invalid redirect location in " + LOC_FILE)

token = "go-" + secrets.token_urlsafe(24)
token_path = ("/" + token).encode("ascii")
served = threading.Event()
serve_lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    timeout = CONN_TIMEOUT  # applied to each connection's socket

    def do_GET(self):
        # Compare bytes: compare_digest() raises TypeError for non-ASCII str,
        # and http.server decodes the request line as latin-1.
        hit = False
        if hmac.compare_digest(self.path.encode("latin-1"), token_path):
            with serve_lock:  # one-shot even with concurrent requests
                if not served.is_set():
                    served.set()
                    hit = True
        if hit:
            self.send_response(302)
            self.send_header("Location", location)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Length", "0")
            self.end_headers()
            threading.Thread(target=self.server.shutdown, daemon=True).start()
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # Do not wait for other (idle) connections at exit: the redirect has
    # already been written when shutdown starts.
    block_on_close = False
    # Windows: SO_REUSEADDR would let a second helper bind the same port.
    allow_reuse_address = sys.platform != "win32"


srv = Server(("127.0.0.1", PORT), Handler)
timer = threading.Timer(TTL, srv.shutdown)
timer.daemon = True
timer.start()

print(f"open (one-shot, {TTL}s TTL): http://127.0.0.1:{PORT}/{token}", flush=True)
try:
    srv.serve_forever()
finally:
    timer.cancel()
    srv.server_close()
