#!/usr/bin/env python3
"""A fake dev backend and dev gateway for the registered-gateway tests.

  fake-registration.py <dir>

Serves both over TLS on localhost with the certificate <dir>/cert.pem and writes their
host:port to <dir>/backend-host and <dir>/gateway-host; <dir>/plain-host is a plain
HTTP listener nothing may talk to. The gateway keeps integration keys apart from its
bootstrap key "bootstrap-secret-value"; the backend keeps the key a registration was
given, asks the gateway about it on /check, tries a new key before it saves it,
rotates refresh tokens and drops a session whose token comes back after its successor
was used. Account 2 owns the registration "Home gateway", account 3 has a grant for
it, account 4 has nothing.

The test drives it with files in <dir>:
  approve     the account that approves the next device code, or "deny"
  refuse-put  the backend refuses to replace a key with this code
  down        the gateway is unavailable for this many backend requests
  lose        "METHOD PATH HOW done|undone TIMES DOWN": the next TIMES such requests
              (PATH may be a pattern) are carried out or not, their answer is by HOW a
              closed connection, a proxy's 502, one that is cut short, a blank 200, a
              200 about something foreign or a nameless key, and the gateway is then
              unavailable for DOWN backend requests
  trap        "fifo|full PATH": the gateway makes the next key, and before it answers a
              FIFO or a link to /dev/full at PATH
  redirect    this service sends every request on to the plain listener
POST /test/seed gives the registration a key the gateway takes, with {"scopes": [..]}
when given; /test/new-store empties the gateway's key store, /test/session prints a
session for {"account": n}, and /test/hold makes the backend hold the key {"id": ..},
or for null one the gateway does not know, and moves the revision by "raise", as a
manual change or a restored database would. Every request is a line in <dir>/requests,
without its body, and REVOKED-CURRENT is one when the gateway revokes the key the
backend holds.
"""
import fnmatch
import http.server
import json
import os
import pathlib
import secrets
import ssl
import subprocess
import sys
import threading

SCOPES = {"capabilities", "create", "read", "renew", "release"}
root = pathlib.Path(sys.argv[1])
lock = threading.Lock()
keys = {}
sessions = {}
used = {}
pairings = {}
home = {"id": "home-id", "name": "Home gateway", "endpoint": "", "namespace": "dev", "priority": 10,
        "enabled": True, "revision": 1, "share_with_all_accounts": False}
UNKNOWN = "pgk_" + "0" * 64
sealed = {"key": UNKNOWN}


def flag(name):
    path = root / name
    return path.read_text().strip() if path.exists() else ""


def lost(method, path):
    order = flag("lose").split()
    if not order or order[0] != method or not fnmatch.fnmatch(path, order[1]):
        return None
    how, done, times, down = order[2:]
    if times == "1":
        (root / "lose").unlink()
    else:
        (root / "lose").write_text(" ".join([*order[:4], str(int(times) - 1), down]))
    return how, done, down


def issue(spec):
    secret = "pgk_" + secrets.token_hex(32)
    record = {"id": "key_" + secrets.token_hex(16), "spec": spec, "created_at": 1, "revoked": False}
    keys[secret] = record
    return {"key": record, "secret": secret}


def refusal(key, namespace):
    down = int(flag("down") or 0)
    if down:
        (root / "down").write_text(str(down - 1))
        return "gateway_unavailable"
    record = keys.get(key)
    if not record or record["revoked"]:
        return "gateway_key_rejected"
    if namespace not in record["spec"]["namespaces"] or not SCOPES <= set(record["spec"]["scopes"]):
        return "gateway_scope_missing"
    return None


def session(account, sid=None):
    sid = sid or secrets.token_hex(8)
    sessions[sid] = {"account": account, "access": secrets.token_hex(32), "refresh": secrets.token_hex(32),
                     "seen": False}
    return {"session_id": sid, "account_id": account, "access_token": sessions[sid]["access"],
            "refresh_token": sessions[sid]["refresh"]}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, value):
        raw = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def handle_any(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        body = json.loads(raw) if raw else {}
        token = (self.headers.get("Authorization") or "").removeprefix("Bearer ")
        with lock:
            with (root / "requests").open("a") as log:
                log.write(f"{self.service} {self.command} {self.path}\n")
            if flag("redirect") == self.service:
                self.send_response(302)
                self.send_header("Location", f"http://{flag('plain-host')}{self.path}")
                self.send_header("Content-Length", "0")
                return self.end_headers()
            order = lost(self.command, self.path)
            if not order:
                return self.answer(*self.route(token, body))
            how, done, down = order
            if done == "done":
                self.route(token, body)
            (root / "down").write_text(down)
            if how == "proxy":
                self.answer(502, "a proxy's own page")
            if how == "cut":
                self.send_response(502)
                self.send_header("Content-Length", "100")
                self.end_headers()
            if how == "blank":
                self.answer(200, {})
            if how == "foreign":
                self.answer(200, self.foreign())
            if how == "nameless":
                self.answer(201, {"key": {"id": None, "spec": body}, "secret": UNKNOWN})
            self.close_connection = True

    do_GET = do_POST = do_PUT = do_DELETE = handle_any


class Plain(Handler):
    service = "plain"

    def route(self, token, body):
        return 200, {"items": []}


class Gateway(Handler):
    service = "gateway"

    def foreign(self):
        return {"key": next(iter(keys.values())), "secret": UNKNOWN}

    def route(self, token, body):
        if token != "bootstrap-secret-value":
            return 401, {"error": {"code": "unauthorized"}}
        if self.path == "/v1/keys" and self.command == "GET":
            return 200, {"items": list(keys.values())}
        if self.path == "/v1/keys" and self.command == "POST":
            if len(body["label"]) > 128:
                return 400, {"error": {"code": "invalid_key_configuration"}}
            if flag("trap"):
                kind, path = flag("trap").split()
                (root / "trap").unlink()
                os.mkfifo(path) if kind == "fifo" else os.symlink("/dev/full", path)
            return 201, issue(body)
        if self.path.startswith("/v1/keys/") and self.command == "DELETE":
            for secret, record in keys.items():
                if record["id"] == self.path.rsplit("/", 1)[1]:
                    record["revoked"] = True
                    if secret == sealed["key"]:
                        with (root / "requests").open("a") as log:
                            log.write("REVOKED-CURRENT\n")
            return 200, {}
        return 404, {"error": {"code": "not_found"}}


class Backend(Handler):
    service = "backend"

    def foreign(self):
        return {**home, "id": "another-id"}

    def refused(self, status, code):
        return status, {"error": "private text the script must not print", "error_code": code}

    def unusable(self, code):
        return self.refused(502 if code == "gateway_unavailable" else 422, code)

    def route(self, token, body):
        path = self.path
        if path == "/test/seed":
            sealed["key"] = issue({"label": "seed", "namespaces": ["dev"], "scopes": body.get("scopes", sorted(SCOPES)),
                                   "expires_at": None})["secret"]
            return 200, {}
        if path == "/test/new-store":
            keys.clear()
            return 200, {}
        if path == "/test/hold":
            sealed["key"] = next(secret for secret, record in [*keys.items(), (UNKNOWN, {"id": None})] if record["id"] == body["id"])
            home["revision"] += body["raise"]
            return 200, {}
        if path == "/test/session":
            return 200, session(body["account"])
        if path == "/api/auth/device/code":
            device = secrets.token_hex(32)
            pairings[device] = flag("approve")
            (root / "approve").unlink(missing_ok=True)
            return 200, {"device_code": device, "user_code": "12345678", "expires_in": 1, "interval": 0.05,
                         "verification_uri_complete": "https://kmp.test.invalid/device?code=12345678"}
        if path == "/api/auth/device/token":
            approval = pairings.get(body["device_code"], "")
            if approval == "deny":
                return self.refused(400, "access_denied")
            if not approval:
                return self.refused(400, "authorization_pending")
            del pairings[body["device_code"]]
            return 200, session(int(approval))
        if path == "/api/auth/device/refresh":
            supplied = body["refresh_token"]
            if supplied in used:
                sid = used[supplied]
                if sid in sessions and not sessions[sid]["seen"]:
                    return 200, session(sessions[sid]["account"], sid)
                sessions.pop(sid, None)
                return self.refused(401, "refresh_reuse")
            for sid, held in list(sessions.items()):
                if held["refresh"] == supplied:
                    used[supplied] = sid
                    return 200, session(held["account"], sid)
            return self.refused(401, "unauthorized")
        sid, held = next(((sid, held) for sid, held in sessions.items() if held["access"] == token), (None, None))
        if not held:
            return self.refused(401, "unauthorized")
        held["seen"] = True
        if path == "/api/auth/device/revoke-own":
            del sessions[sid]
            return 200, {"ok": True}
        account = held["account"]
        if path == "/api/gateways":
            return 200, {"items": [{**home, "can_manage": account == 2}] if account in (2, 3) else []}
        if path == "/api/gateways/home-id/check" and account in (2, 3):
            code = refusal(sealed["key"], home["namespace"])
            return self.unusable(code) if code else (200, {"ready": True, "version": 1, "available": None})
        if path == "/api/gateways/home-id" and self.command == "PUT" and account == 2:
            if set(body) != {"name", "endpoint", "namespace", "priority", "integration_key"}:
                return self.refused(400, "invalid_gateway_configuration")
            code = flag("refuse-put") or refusal(body["integration_key"], body["namespace"])
            if code:
                return self.unusable(code)
            sealed["key"] = body.pop("integration_key")
            home.update(body, revision=home["revision"] + 1)
            return 200, {**home, "can_manage": True}
        return self.refused(404, "gateway_not_found")


# Whatever probes a new port on this machine must neither block the listener nor fill the output.
class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):
        pass


subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2",
                "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-keyout", root / "key.pem", "-out", root / "cert.pem"],
               check=True, stderr=subprocess.DEVNULL)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(root / "cert.pem", root / "key.pem")
for handler in (Plain, Backend, Gateway):
    server = Server(("127.0.0.1", 0), handler)
    if handler is not Plain:
        server.socket = tls.wrap_socket(server.socket, server_side=True, do_handshake_on_connect=False)
    host = f"localhost:{server.server_port}"
    if handler is Gateway:
        home["endpoint"] = f"https://{host}/"
    threading.Thread(target=server.serve_forever).start()
    staged = root / f"{handler.service}-host.new"
    staged.write_text(f"{host}\n")
    staged.rename(root / f"{handler.service}-host")
