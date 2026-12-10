#!/usr/bin/env python3
"""End-to-end flow test for the Desktop Commander MCP OAuth proxy.

Runs ON the host (reads owner_code from the conf dir locally, so the secret
never leaves the machine). Exercises: DCR -> authorize (owner_code) ->
token (PKCE) -> MCP initialize/tools/list/tools/call -> refresh with the
SAME refresh token twice (non-rotation check) -> second authorize using
only the login cookie (one-click approval check) -> HTTP framing (unread
request bodies on keep-alive, 400 vs 413), CSP form-action, double submit
of approval pages, input validation. Stdlib only; runs on Linux/macOS/Windows.
"""
import base64
import hashlib
import json
import os
import re
import secrets
import socket
import sys
import time
import urllib.request
import urllib.error

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8020"
CONF = os.path.expanduser(os.environ.get("MCP_PROXY_CONF", "~/.config/mcp-auth-proxy"))
REDIRECT = "https://example.com/callback"  # NOT trusted: owner_code always required
# Trusted redirect host (one-click allowed). Must match the server's
# MCP_TRUSTED_REDIRECT_HOSTS (first entry; default
# oauth-redirect.googleusercontent.com).
_TRUSTED_HOST = (os.environ.get("MCP_TRUSTED_REDIRECT_HOSTS")
                 or "oauth-redirect.googleusercontent.com,gemini.google.com"
                 ).split(",")[0].strip()
# A *.googleusercontent.com subdomain that is NOT in the trusted list:
# the trusted-host check is an exact match, so this must behave as
# untrusted even though it shares the parent domain.
SUBDOMAIN_REDIRECT = "https://unrelated.googleusercontent.com/callback"
TRUSTED_REDIRECT = f"https://{_TRUSTED_HOST}/callback"
# Loopback http redirect (desktop clients): must stay allowed by the CSP.
LOOPBACK_REDIRECT = "http://127.0.0.1:33418/callback"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def req(method, url, data=None, headers=None, raw=False, timeout=30):
    h = dict(headers or {})
    body = None
    if data is not None:
        if raw:
            body = data if isinstance(data, bytes) else data.encode()
        else:
            body = urllib.parse.urlencode(data).encode() if isinstance(data, dict) else data
            h.setdefault("Content-Type", "application/x-www-form-urlencoded")
    r = urllib.request.Request(url, data=body, method=method, headers=h)
    try:
        with _OPENER.open(r, timeout=timeout) as resp:
            return resp.status, resp.headers, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.headers, e.read().decode("utf-8", "replace")


import urllib.parse  # noqa: E402


def parse_rpc(text, want_id=None):
    # The SSE stream may carry logging notifications before the result;
    # pick the JSON-RPC message with the matching id.
    fallback = None
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("data:"):
            line = line[5:].strip()
        if not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            continue
        if want_id is not None and obj.get("id") == want_id:
            return obj
        if fallback is None and ("result" in obj or "error" in obj):
            fallback = obj
    if fallback is not None:
        return fallback
    return json.loads(text)


def csp_form_action(headers):
    """Source list of the form-action directive of the CSP header."""
    for d in (headers.get("Content-Security-Policy") or "").split(";"):
        parts = d.split()
        if parts and parts[0].lower() == "form-action":
            return parts[1:]
    return []


# ---- raw HTTP/1.1 helpers (keep-alive / framing tests) ----
_U = urllib.parse.urlsplit(BASE)
_HOST, _PORT = _U.hostname, _U.port or 80
_HOST_HDR = f"Host: {_HOST}:{_PORT}\r\n".encode("ascii")


def _read_raw_response(f):
    """Parse one response (status, lower-cased headers, body) from a socket
    file, or None if the server closed the connection."""
    line = f.readline(65537)
    if not line:
        return None
    parts = line.split(b" ", 2)
    if not line.startswith(b"HTTP/") or len(parts) < 2 or not parts[1].isdigit():
        return -1, {}, line  # not a response: the connection is out of sync
    status = int(parts[1])
    headers = {}
    while True:
        h = f.readline(65537)
        if h in (b"\r\n", b"\n", b""):
            break
        k, _, v = h.decode("latin-1").partition(":")
        headers[k.strip().lower()] = v.strip()
    n = int(headers.get("content-length") or 0)
    return status, headers, (f.read(n) if n else b"")


def raw_exchange(payload, max_responses=2, timeout=15):
    """Send raw bytes on ONE connection; return the responses read until the
    server closes (at most max_responses)."""
    s = socket.create_connection((_HOST, _PORT), timeout=timeout)
    try:
        s.sendall(payload)
        f = s.makefile("rb")
        out = []
        while len(out) < max_responses:
            try:
                r = _read_raw_response(f)
            except socket.timeout:
                break  # server neither answered nor closed: asserted below
            if r is None:
                break
            out.append(r)
        return out
    finally:
        s.close()


def raw_request(method, path, headers=b"", body=b""):
    return (f"{method} {path} HTTP/1.1\r\n".encode("ascii") + _HOST_HDR
            + headers + b"\r\n" + body)


def main():
    with open(os.path.join(CONF, "owner_code"), encoding="utf-8-sig") as f:
        owner = f.read().strip()

    # 1) DCR
    st, _, body = req("POST", BASE + "/oauth/register",
                      data=json.dumps({"redirect_uris": [REDIRECT, TRUSTED_REDIRECT, SUBDOMAIN_REDIRECT,
                                                         LOOPBACK_REDIRECT],
                                       "client_name": "flow-test"}).encode(),
                      headers={"Content-Type": "application/json"}, raw=True)
    assert st == 201, f"DCR failed {st}: {body}"
    cli = json.loads(body)
    cid, csec = cli["client_id"], cli["client_secret"]
    print("1. DCR ok:", cid)

    # 2) authorize with owner_code (+PKCE)
    verifier = secrets.token_urlsafe(32)
    chal = base64.urlsafe_b64encode(
        hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    q = urllib.parse.urlencode({
        "response_type": "code", "client_id": cid, "redirect_uri": REDIRECT,
        "state": "xyz", "code_challenge": chal, "code_challenge_method": "S256",
        "scope": "mcp:read mcp:write"})
    st, hdrs, body = req("GET", BASE + "/oauth/authorize?" + q)
    assert st == 200 and "owner_code" in body, f"authorize form {st}"
    # The owner_code input must be INSIDE the <form> element, otherwise a
    # browser submit never sends it (regression check for the form bug).
    f0, f1 = body.find("<form"), body.find("</form>")
    i0 = body.find('name="owner_code"')
    assert f0 != -1 and f0 < i0 < f1, "owner_code input is outside the form"
    # CSP form-action must allow https: (PR #3): Chromium applies form-action
    # to every redirect hop after the POST (302 -> Google -> ...).
    fa = csp_form_action(hdrs)
    assert "https:" in fa and "'self'" in fa, f"CSP form-action lacks https: ({fa})"
    assert "http:" not in fa and "*" not in fa, f"CSP form-action too broad ({fa})"
    print("2. authorize form ok (owner_code input inside form, CSP form-action https:)")
    st, hdrs, body = req("POST", BASE + "/oauth/authorize", data={
        "client_id": cid, "redirect_uri": REDIRECT, "state": "xyz",
        "scope": "mcp:read mcp:write", "code_challenge": chal,
        "code_challenge_method": "S256", "owner_code": owner})
    assert st == 302, f"authorize submit {st}: {body}"
    loc = hdrs.get("Location", "")
    code = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)["code"][0]
    cookie = hdrs.get("Set-Cookie", "")
    assert "mcp_owner=" in cookie, "login cookie not set"
    print("3. authorize submit ok (code + login cookie issued)")

    # 3) token exchange
    st, _, body = req("POST", BASE + "/oauth/token", data={
        "grant_type": "authorization_code", "code": code,
        "redirect_uri": REDIRECT, "client_id": cid, "client_secret": csec,
        "code_verifier": verifier})
    assert st == 200, f"token {st}: {body}"
    tok = json.loads(body)
    at, rt = tok["access_token"], tok["refresh_token"]
    print(f"4. token ok (expires_in={tok.get('expires_in')})")
    assert tok.get("expires_in", 0) >= 30 * 86400, "access TTL is not 30 days"

    # 4) MCP initialize + tools/list + tools/call
    auth = {"Authorization": f"Bearer {at}",
            "Accept": "application/json, text/event-stream",
            "Content-Type": "application/json"}
    st, hdrs, body = req("POST", BASE + "/mcp", data=json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2024-11-05", "capabilities": {},
            "clientInfo": {"name": "flow-test", "version": "1.0"}}}).encode(),
        headers=auth, raw=True, timeout=120)
    assert st == 200, f"initialize {st}: {body[:200]}"
    sess = hdrs.get("Mcp-Session-Id")
    if sess:
        auth["Mcp-Session-Id"] = sess
    init = parse_rpc(body, want_id=1)
    print("5. MCP initialize ok:", init["result"]["serverInfo"])
    req("POST", BASE + "/mcp", data=json.dumps({
        "jsonrpc": "2.0", "method": "notifications/initialized"}).encode(),
        headers=auth, raw=True, timeout=120)
    st, _, body = req("POST", BASE + "/mcp", data=json.dumps({
        "jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}).encode(),
        headers=auth, raw=True, timeout=120)
    tools = parse_rpc(body, want_id=2)["result"]["tools"]
    names = [t["name"] for t in tools]
    print(f"6. tools/list ok ({len(names)} tools):", ", ".join(names[:8]), "...")
    if "list_directory" in names:
        st, _, body = req("POST", BASE + "/mcp", data=json.dumps({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
                "name": "list_directory",
                "arguments": {"path": os.path.expanduser("~")}}}).encode(),
            headers=auth, raw=True, timeout=120)
        res = parse_rpc(body, want_id=3)
        txt = res["result"]["content"][0]["text"]
        print("7. tools/call list_directory ok:", txt.splitlines()[0][:80])

    # 5) refresh twice with the SAME refresh token (non-rotation)
    for i in (1, 2):
        st, _, body = req("POST", BASE + "/oauth/token", data={
            "grant_type": "refresh_token", "refresh_token": rt,
            "client_id": cid, "client_secret": csec})
        assert st == 200, f"refresh #{i} {st}: {body}"
    print("8. refresh with same token x2 ok (non-rotating)")

    # 6) second authorize with ONLY the login cookie (one-click + CSRF check)
    #    -- allowed only for a TRUSTED redirect host.
    cookie_hdr = {"Cookie": cookie.split(";")[0]}
    qt = urllib.parse.urlencode({
        "response_type": "code", "client_id": cid, "redirect_uri": TRUSTED_REDIRECT,
        "state": "xyz", "code_challenge": chal, "code_challenge_method": "S256",
        "scope": "mcp:read mcp:write"})
    st, _, body = req("GET", BASE + "/oauth/authorize?" + qt, headers=cookie_hdr)
    assert st == 200 and "ログイン済みです" in body, f"cookie form {st}"
    m = re.search(r'name="csrf_token"\s+value="([^"]+)"', body)
    assert m, "csrf_token missing from authorize form"
    csrf_tok = m.group(1)
    base_form = {"client_id": cid, "redirect_uri": TRUSTED_REDIRECT, "state": "xyz",
                 "scope": "mcp:read mcp:write", "code_challenge": chal,
                 "code_challenge_method": "S256"}
    # Without csrf_token, cookie-only POST must be rejected (CSRF protection).
    st_bad, _, _ = req("POST", BASE + "/oauth/authorize", data=base_form,
                       headers=cookie_hdr)
    assert st_bad == 403, f"expected 403 without csrf_token, got {st_bad}"
    st, hdrs, body = req("POST", BASE + "/oauth/authorize",
                         data=dict(base_form, csrf_token=csrf_tok), headers=cookie_hdr)
    assert st == 302, f"cookie authorize submit {st}: {body}"
    print("9. cookie-only authorize ok for trusted redirect (one-click + CSRF)")

    # 7) UNTRUSTED redirect: a valid login cookie must NOT give one-click.
    #    (Dynamic registration is open to anyone, so an attacker-registered
    #    client must never be approvable without typing owner_code.)
    st, _, body = req("GET", BASE + "/oauth/authorize?" + q, headers=cookie_hdr)
    assert st == 200 and "ログイン済みです" not in body and 'name="owner_code"' in body, \
        "untrusted redirect offered one-click approval"
    assert "信頼リスト" in body, "untrusted redirect warning missing"
    m = re.search(r'name="csrf_token"\s+value="([^"]+)"', body)
    ut_form = {"client_id": cid, "redirect_uri": REDIRECT, "state": "xyz",
               "scope": "mcp:read mcp:write", "code_challenge": chal,
               "code_challenge_method": "S256"}
    st, _, _ = req("POST", BASE + "/oauth/authorize",
                   data=dict(ut_form, csrf_token=m.group(1) if m else ""),
                   headers=cookie_hdr)
    assert st == 403, f"cookie+csrf approved an untrusted redirect ({st})"
    st, hdrs, _ = req("POST", BASE + "/oauth/authorize",
                      data=dict(ut_form, owner_code=owner), headers=cookie_hdr)
    assert st == 302, f"owner_code approval of untrusted redirect failed ({st})"
    print("10. untrusted redirect needs owner_code even with cookie")

    # 7b) A non-listed *.googleusercontent.com subdomain is UNTRUSTED too:
    #     the trusted check is exact-match, not a domain suffix match.
    q_sub = urllib.parse.urlencode({
        "response_type": "code", "client_id": cid,
        "redirect_uri": SUBDOMAIN_REDIRECT, "state": "xyz",
        "code_challenge": chal, "code_challenge_method": "S256",
        "scope": "mcp:read mcp:write"})
    st, _, body = req("GET", BASE + "/oauth/authorize?" + q_sub, headers=cookie_hdr)
    assert st == 200 and "\u30ed\u30b0\u30a4\u30f3\u6e08\u307f\u3067\u3059" not in body \
        and 'name="owner_code"' in body, \
        "unlisted googleusercontent subdomain offered one-click approval"
    m = re.search(r'name="csrf_token"\s+value="([^"]+)"', body)
    sub_form = {"client_id": cid, "redirect_uri": SUBDOMAIN_REDIRECT, "state": "xyz",
                "scope": "mcp:read mcp:write", "code_challenge": chal,
                "code_challenge_method": "S256"}
    m_val = m.group(1) if m else ""
    st, _, _ = req("POST", BASE + "/oauth/authorize",
                   data=dict(sub_form, csrf_token=m_val),
                   headers=cookie_hdr)
    assert st == 403, f"cookie+csrf approved a subdomain redirect ({st})"
    print("11. unlisted *.googleusercontent.com subdomain needs owner_code")

    # 8) Non-ASCII secrets must be rejected cleanly (not crash the handler).
    st, _, _ = req("POST", BASE + "/oauth/authorize",
                   data=dict(ut_form, owner_code="\u00e9"))
    assert st == 403, f"non-ASCII owner_code -> {st} (expected 403)"
    st, _, _ = req("POST", BASE + "/mcp", data=b"{}", raw=True,
                   headers={"Authorization": "Bearer \u00e9"})
    assert st == 401, f"non-ASCII bearer -> {st} (expected 401)"
    print("12. non-ASCII owner_code / bearer rejected cleanly")

    # 9) HEAD probes must not return 501 Not Implemented.
    st, _, body = req("HEAD", BASE + "/healthz")
    assert st == 200 and body == "", f"HEAD /healthz -> {st}"
    st, hdrs, body = req("HEAD", BASE + "/mcp")
    assert st == 401 and body == "" and "WWW-Authenticate" in hdrs, \
        f"HEAD /mcp unauth -> {st}"
    print("13. HEAD /healthz (200) and unauth HEAD /mcp (401) ok")

    # 10) Stateful SSE stream (GET /mcp) opens without buffering/hanging.
    if sess:
        import http.client
        u = urllib.parse.urlsplit(BASE)
        conn = http.client.HTTPConnection(u.hostname, u.port or 80, timeout=10)
        try:
            conn.request("GET", "/mcp", headers={
                "Authorization": f"Bearer {at}",
                "Accept": "text/event-stream",
                "Mcp-Session-Id": sess,
            })
            resp = conn.getresponse()
            ctype = (resp.getheader("Content-Type") or "").lower()
            assert resp.status == 200 and "text/event-stream" in ctype, \
                f"GET /mcp SSE -> {resp.status} ({ctype})"
            print("14. stateful GET /mcp SSE stream opened (200 text/event-stream)")
        finally:
            conn.close()

    # 15) Keep-alive framing: a response sent without reading the request body
    #     (401/404/405/OPTIONS...) must not leave the body on the connection,
    #     where it used to be parsed as the next request ("400 Bad request
    #     syntax ('{"jsonrpc":...supergateway-ping...')"). Pipeline a second
    #     request on the same socket: it must get its own answer, or the
    #     server must have announced Connection: close and closed cleanly.
    ping = b'{"jsonrpc":"2.0","id":"supergateway-ping:flow-test:1","result":{}}'
    cl_body = (b"Content-Type: application/json\r\nContent-Length: "
               + str(len(ping)).encode() + b"\r\n", ping)
    te_body = (b"Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n",
               b"%x\r\n" % len(ping) + ping + b"\r\n0\r\n\r\n")
    follow = raw_request("GET", "/healthz")
    cases = [("POST", "/mcp", cl_body, 401), ("POST", "/mcp", te_body, 401),
             ("POST", "/no-such-path", cl_body, 404),
             ("PUT", "/oauth/token", cl_body, 405),
             ("OPTIONS", "/mcp", cl_body, 204)]
    for method, path, (hdr, body_bytes), want in cases:
        rs = raw_exchange(raw_request(method, path, hdr, body_bytes) + follow)
        assert rs and rs[0][0] == want, f"{method} {path}: {rs[:1]} (want {want})"
        if len(rs) > 1:
            assert rs[1][0] == 200 and rs[1][2] == b"ok", \
                f"{method} {path}: unread body parsed as next request: {rs[1]}"
        else:
            assert rs[0][1].get("connection", "").lower() == "close", \
                f"{method} {path}: connection dropped without Connection: close"
    print("15. unread request bodies never desync keep-alive (401/404/405/OPTIONS)")

    # 16) Body framing errors: 413 for over-limit, 400 for malformed, and the
    #     connection is closed either way (rest of the body is unread).
    bearer = f"Authorization: Bearer {at}\r\n".encode()
    form_ct = b"Content-Type: application/x-www-form-urlencoded\r\n"
    framing = [
        ("/oauth/token", form_ct + b"Content-Length: 5000000\r\n", b"", 413),
        ("/oauth/token", form_ct + b"Transfer-Encoding: chunked\r\n", b"500000\r\n", 413),
        ("/oauth/token", form_ct + b"Content-Length: abc\r\n", b"", 400),
        ("/oauth/token", form_ct + b"Content-Length: 2\r\nContent-Length: 2\r\n", b"{}", 400),
        ("/oauth/token", form_ct + b"Transfer-Encoding: chunked\r\nContent-Length: 5\r\n",
         b"0\r\n\r\n", 400),
        ("/oauth/token", form_ct + b"Transfer-Encoding: chunked\r\n", b"zz\r\n", 400),
        ("/oauth/token", form_ct + b"Transfer-Encoding: gzip, chunked\r\n", b"0\r\n\r\n", 400),
        ("/oauth/authorize", form_ct + b"Content-Length: 5000000\r\n", b"", 413),
        ("/mcp", bearer + b"Content-Length: 5000000\r\n", b"", 413),
        ("/mcp", bearer + b"Transfer-Encoding: chunked\r\n", b"5\r\nab", 400),
    ]
    for path, hdr, body_bytes, want in framing:
        s = socket.create_connection((_HOST, _PORT), timeout=15)
        try:
            s.sendall(raw_request("POST", path, hdr, body_bytes))
            if want == 400 and body_bytes.endswith(b"ab"):
                s.shutdown(socket.SHUT_WR)  # truncated chunk: client gives up
            r = _read_raw_response(s.makefile("rb"))
        finally:
            s.close()
        assert r and r[0] == want, f"POST {path} {hdr!r}: {r and r[0]} (want {want})"
        assert r[1].get("connection", "").lower() == "close", \
            f"POST {path}: framing error without Connection: close"
    # Non-object JSON must be a clean 400, not a crashed handler.
    st, _, _ = req("POST", BASE + "/oauth/token", data=b"[]", raw=True,
                   headers={"Content-Type": "application/json"})
    assert st == 400, f"JSON array to /oauth/token -> {st}"
    print("16. body errors: 413 too large / 400 malformed framing, connection closed")

    # 17) CSP keeps loopback http redirect origins working.
    ql = urllib.parse.urlencode({
        "response_type": "code", "client_id": cid, "redirect_uri": LOOPBACK_REDIRECT,
        "state": "xyz", "code_challenge": chal, "code_challenge_method": "S256"})
    st, hdrs, _ = req("GET", BASE + "/oauth/authorize?" + ql)
    fa = csp_form_action(hdrs)
    assert st == 200 and "http://127.0.0.1:33418" in fa and "https:" in fa, \
        f"loopback CSP form-action {fa}"
    print("17. CSP form-action keeps the loopback http origin:", " ".join(fa))

    # 18) Double submit of an approval page that was rendered BEFORE the login
    #     cookie existed (its CSRF token is bound to "no cookie"). The first
    #     submit sets the cookie; the resubmit (double click, back/refresh,
    #     browser retry) must still succeed via owner_code, not invalid_csrf.
    st, _, body = req("GET", BASE + "/oauth/authorize?" + qt)
    assert st == 200 and 'name="owner_code"' in body, f"no-cookie trusted form {st}"
    csrf0 = re.search(r'name="csrf_token"\s+value="([^"]+)"', body).group(1)
    page0 = dict(base_form, csrf_token=csrf0, owner_code=owner)
    st, hdrs, _ = req("POST", BASE + "/oauth/authorize", data=page0)
    assert st == 302, f"first submit {st}"
    c1 = {"Cookie": hdrs.get("Set-Cookie", "").split(";")[0]}
    assert c1["Cookie"].startswith("mcp_owner="), "first submit set no cookie"
    st, _, body = req("POST", BASE + "/oauth/authorize", data=page0, headers=c1)
    assert st == 302, f"resubmit with the new cookie -> {st} {body}"
    # Still rejected: cookie + token from the unauthenticated GET, no owner_code
    st, _, body = req("POST", BASE + "/oauth/authorize",
                      data=dict(base_form, csrf_token=csrf0), headers=c1)
    assert st == 403 and "invalid_csrf" in body, f"replayed GET token + cookie -> {st}"
    # Still rejected: cookie only (no token, no owner_code)
    st, _, _ = req("POST", BASE + "/oauth/authorize", data=base_form, headers=c1)
    assert st == 403, f"cookie-only forged POST -> {st}"
    # Still rejected: stale token + cookie + WRONG owner_code
    st, _, _ = req("POST", BASE + "/oauth/authorize",
                   data=dict(page0, owner_code=owner + "x"), headers=c1)
    assert st == 403, f"stale token + wrong owner_code -> {st}"
    print("18. resubmitted owner_code page succeeds; cookie-only/replayed-token POSTs rejected")

    # 19) Double submit of the one-click page itself: the first approval must
    #     not change the cookie the page's CSRF token is bound to.
    st, _, body = req("GET", BASE + "/oauth/authorize?" + qt, headers=c1)
    assert st == 200 and "ログイン済みです" in body, f"one-click form {st}"
    csrf1 = re.search(r'name="csrf_token"\s+value="([^"]+)"', body).group(1)
    page1 = dict(base_form, csrf_token=csrf1)
    # Cookie expiry has 1 s resolution: wait so a re-issued cookie (the old
    # behaviour) would really differ from the one the token is bound to.
    time.sleep(1.1)
    st, hdrs, _ = req("POST", BASE + "/oauth/authorize", data=page1, headers=c1)
    assert st == 302, f"one-click submit {st}"
    c2 = c1
    if hdrs.get("Set-Cookie"):  # what a browser would send next
        c2 = {"Cookie": hdrs.get("Set-Cookie").split(";")[0]}
    st, _, body = req("POST", BASE + "/oauth/authorize", data=page1, headers=c2)
    assert st == 302, f"one-click resubmit -> {st} {body}"
    print("19. resubmitted one-click page succeeds")

    # 20) Non-ASCII redirect_uri is refused at registration (it used to crash
    #     the authorize handlers when written into Location / CSP headers).
    st, _, _ = req("POST", BASE + "/oauth/register", raw=True,
                   data=json.dumps({"redirect_uris": ["https://example.com/caf\u00e9"]}).encode(),
                   headers={"Content-Type": "application/json"})
    assert st == 400, f"non-ASCII redirect_uri registration -> {st}"
    print("20. non-ASCII redirect_uri rejected at registration")

    # 21) The proxy closes the connection after every SSE response, so it must
    #     say so (Connection: close); otherwise a keep-alive client sends its
    #     next POST on a socket that is already closed (broken pipe).
    rpc = json.dumps({"jsonrpc": "2.0", "id": 21, "method": "tools/list",
                      "params": {}}).encode()
    hdr = "".join(f"{k}: {v}\r\n" for k, v in auth.items()).encode("latin-1")
    hdr += f"Content-Length: {len(rpc)}\r\n".encode("ascii")
    res = raw_exchange(raw_request("POST", "/mcp", hdr, rpc), max_responses=1,
                       timeout=120)
    assert res and res[0][0] == 200, f"tools/list (raw) -> {res[:1]}"
    st, h, _ = res[0]
    if "text/event-stream" in h.get("content-type", "").lower():
        assert h.get("connection", "").lower() == "close", \
            f"SSE response closes the connection without Connection: close: {h}"
        print("21. SSE response announces Connection: close")
    else:
        print("21. JSON response (no SSE): connection reuse not affected")

    print("ALL PASS")


if __name__ == "__main__":
    main()
