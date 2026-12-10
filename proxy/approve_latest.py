#!/usr/bin/env python3
"""Approve the latest pending Gemini authorize request, server-side.

Fallback for when typing the owner_code into the approval page does not
work (browser autofill overwriting the field, IME conversion, ...).
Extracts the most recent Gemini GET /oauth/authorize?... query from the
proxy's log, replays it as a form POST with the owner_code read
locally (the code never leaves this host), and prints the redirect
Location. Open that Location in the browser that started the Gemini
connection flow; the authorization code in it is single-use, expires in
10 minutes, and is PKCE-bound to Gemini.

Where the proxy log is read from (first source with a match wins):
  MCP_PROXY_LOG set  -> that file (then <file>.old)
  Linux              -> journalctl --user -u $MCP_PROXY_UNIT,
                        then $MCP_PROXY_CONF/proxy.log(.old)
  macOS              -> ~/Library/Logs/mcp-auth-proxy.log(.old),
                        then $MCP_PROXY_CONF/proxy.log(.old)
  Windows            -> $MCP_PROXY_CONF\\proxy.log(.old)
                        (default %USERPROFILE%\\.config\\mcp-auth-proxy)

Env: MCP_PROXY_CONF (default ~/.config/mcp-auth-proxy),
     MCP_PROXY_LOG  (explicit log file; overrides the defaults above),
     MCP_PROXY_UNIT (default mcp-auth-proxy),
     MCP_PROXY_PORT (default 8020).
"""
import codecs
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

TAIL_LINES = 1000            # newest log lines searched per source
TAIL_BYTES = 4 * 1024 * 1024  # newest bytes read from a log file

# Gemini's real redirect hosts (exact match only: a wildcard over
# *.googleusercontent.com would also match unrelated user-content
# subdomains, which must not be auto-approved).
_GOOGLE_REDIRECT_HOSTS = {
    "oauth-redirect.googleusercontent.com",
    "oauth-redirect-sandbox.googleusercontent.com",
    "oauth-redirect-test.googleusercontent.com",
}
_AUTHORIZE_RE = re.compile(r"GET /oauth/authorize\?(\S+) HTTP")


def conf_dir(env=None):
    env = os.environ if env is None else env
    return os.path.expanduser(env.get("MCP_PROXY_CONF") or "~/.config/mcp-auth-proxy")


def log_sources(platform=None, env=None):
    """Ordered list of ("journal", unit) / ("file", path) sources to search."""
    platform = sys.platform if platform is None else platform
    env = os.environ if env is None else env
    explicit = env.get("MCP_PROXY_LOG")
    if explicit:
        return [("file", os.path.expanduser(explicit))]
    conf_log = ("file", os.path.join(conf_dir(env), "proxy.log"))
    if platform.startswith("linux"):
        return [("journal", env.get("MCP_PROXY_UNIT") or "mcp-auth-proxy"), conf_log]
    if platform == "darwin":
        return [("file", os.path.expanduser("~/Library/Logs/mcp-auth-proxy.log")), conf_log]
    return [conf_log]  # Windows (start-proxy.ps1) and anything else


def read_log_tail(path, max_bytes=TAIL_BYTES, max_lines=TAIL_LINES):
    """Last lines of a log file. The lines searched for are pure ASCII, so
    decoding as UTF-8 and dropping NUL bytes reads them correctly whether the
    file is UTF-8, UTF-16LE/BE (logs written by Windows PowerShell 5.1's
    `>>` in older start-proxy.ps1 versions) or a mix of both (UTF-8 appended
    after a UTF-16 head), at any byte alignment of the tail."""
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        start = max(0, size - max_bytes)
        f.seek(start)
        raw = f.read()
    text = raw.decode("utf-8", errors="replace").replace("\x00", "")
    lines = text.splitlines()
    if start > 0 and lines:
        lines = lines[1:]  # the first line may be cut in the middle
    return lines[-max_lines:]


def journal_tail(unit, max_lines=TAIL_LINES):
    """Returns (lines, None) or (None, reason)."""
    try:
        p = subprocess.run(
            ["journalctl", "--user", "-u", unit, "--no-pager", "-n", str(max_lines)],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=30)
    except FileNotFoundError:
        return None, "journalctl not found (not a systemd system?)"
    except (OSError, subprocess.SubprocessError) as e:
        return None, f"journalctl failed: {e}"
    if p.returncode != 0:
        return None, f"journalctl exited {p.returncode}: {p.stderr.strip()[:200]}"
    return p.stdout.splitlines(), None


def _is_google_redirect(query_str):
    params = dict(urllib.parse.parse_qsl(query_str))
    ru = params.get("redirect_uri", "")
    try:
        u = urllib.parse.urlsplit(ru)
    except ValueError:
        return False
    host = (u.hostname or "").lower()
    return u.scheme == "https" and host in _GOOGLE_REDIRECT_HOSTS


def find_gemini_queries(lines):
    return [m for line in lines for m in _AUTHORIZE_RE.findall(line)
            if _is_google_redirect(m)]


def latest_authorize_query(sources):
    """Returns (query, where, tried). A file source falls back to its rotated
    <file>.old copy when the current file has no match."""
    tried = []
    for kind, target in sources:
        if kind == "journal":
            candidates = [("journal", target)]
        else:
            candidates = [("file", target), ("file", target + ".old")]
        for ckind, ctarget in candidates:
            label = f"journalctl --user -u {ctarget}" if ckind == "journal" else ctarget
            if ckind == "journal":
                lines, why = journal_tail(ctarget)
            elif not os.path.isfile(ctarget):
                lines, why = None, "not found"
            else:
                try:
                    lines, why = read_log_tail(ctarget), None
                except OSError as e:
                    lines, why = None, f"unreadable: {e}"
            if lines is None:
                tried.append(f"{label}: {why}")
                continue
            matches = find_gemini_queries(lines)
            if matches:
                return matches[-1], label, tried
            tried.append(f"{label}: no Gemini authorize request in the last "
                         f"{len(lines)} lines")
    return None, None, tried


def _read_owner_code(path):
    with open(path, "rb") as f:
        raw = f.read()
    if raw.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        return raw.decode("utf-16").strip()
    return raw.decode("utf-8-sig").strip()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def main():
    base = f"http://127.0.0.1:{os.environ.get('MCP_PROXY_PORT', '8020')}"
    query, where, tried = latest_authorize_query(log_sources())
    if not query:
        raise SystemExit(
            "no Gemini authorize GET found in the proxy log. Tried:\n  - "
            + "\n  - ".join(tried)
            + "\nStart the connection from Gemini first, or set MCP_PROXY_LOG to "
              "the proxy's log file.")
    params = dict(urllib.parse.parse_qsl(query))
    print("source:", where)
    print("client_id:", params.get("client_id"))
    params["owner_code"] = _read_owner_code(os.path.join(conf_dir(), "owner_code"))

    data = urllib.parse.urlencode(params).encode()
    opener = urllib.request.build_opener(NoRedirect)
    req = urllib.request.Request(base + "/oauth/authorize", data=data, method="POST")
    try:
        with opener.open(req, timeout=15) as resp:
            print("UNEXPECTED STATUS", resp.status)
    except urllib.error.HTTPError as e:
        loc = e.headers.get("Location")
        print("status:", e.code)
        if loc:
            print("LOCATION:", loc)
        else:
            print("body:", e.read().decode("utf-8", "replace")[:200])
    except urllib.error.URLError as e:
        raise SystemExit(f"cannot reach the proxy at {base}: {e.reason}")


if __name__ == "__main__":
    main()
