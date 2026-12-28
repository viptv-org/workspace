#!/usr/bin/env python3
"""Whether the dev gateway takes the integration key the dev backend has
registered for it, asked through the backend's own gateway API, and a new key
for that registration when it does not. dev-gateway.sh runs it.

  registered-gateway.py check|pair|repair --backend URL --gateway URL --session FILE

  check   the gateway holds an active integration key, and the backend's saved
          key for every enabled registration of --gateway is accepted
  pair    show a device code and save the session once a person approves it
  repair  issue a key on the gateway and register it with the backend in place of
          one the gateway does not know; the registration keeps its ID, grants and
          settings. A new key the backend certainly did not save is revoked; one whose
          answer was lost stays active and pending, and the result is UNSETTLED. The
          next repair registers one more key, and revokes the pending ones only once
          the backend has confirmed that key. A key the gateway issued without the
          answer getting here was never offered to the backend: the next repair finds
          it by its label, which is unique and recorded before the request, and
          revokes it

Both URLs are https origins, --gateway the one the registration names; anything else
is refused before a request, and a redirect is an error. API_KEY in the environment
is the gateway's bootstrap key. FILE holds the device session "Dev gateway check",
which the account that approved it can sign out in its device list; FILE.pending the
labels of requested and the IDs of pending keys. No key or token is ever printed.

Exit: 0 accepted, 1 refused or unverified, 2 a service did not answer as expected,
3 repair needs a person to approve a session (pair).
"""
import argparse
import contextlib
import fcntl
import http.client
import json
import os
import re
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

REPAIR = "run scripts/agents/dev-gateway.sh repair"
SCOPES = ["capabilities", "create", "read", "renew", "release"]
QUOTAS = {"inputs": 64, "outputs": 128, "viewers": 1024}
# The gateway finishes a request after its client is gone, so a key can appear after a list without it.
LATE_ISSUE = 3600
UNKNOWN_KEY = "gateway_key_rejected"
HINTS = {
    UNKNOWN_KEY: REPAIR,
    "gateway_scope_missing": "the gateway still takes that key, so repair leaves it alone: "
                             "replace it in the backend's gateway settings, then revoke it",
}
# The backend answers these before it writes the registration; after any other failure it may hold the new key.
NOT_SAVED = {
    "gateway_already_configured", "gateway_checks_busy", "gateway_dns_unavailable", "gateway_key_rejected", "gateway_not_ready",
    "gateway_private_destination", "gateway_protocol_invalid", "gateway_redirect_rejected", "gateway_scope_missing",
    "gateway_unavailable", "invalid_gateway_configuration", "invalid_gateway_endpoint", "invalid_gateway_key",
}


class Refused(Exception):
    def __init__(self, service, status, code):
        super().__init__(f"{service} answered {code}")
        self.status = status
        self.code = code
        self.transient = status == 0 or status >= 500


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def error_code(status, raw):
    try:
        value = json.loads(raw)
        nested = value.get("error")
        code = value.get("error_code") or (nested.get("code") if isinstance(nested, dict) else None)
    except (ValueError, AttributeError):
        code = None
    return code if isinstance(code, str) and re.fullmatch(r"[a-z0-9_]{1,64}", code) else f"HTTP {status}"


class Service:
    def __init__(self, name, url, token=None):
        self.name = name
        self.url = url.rstrip("/")
        self.token = token

    def __call__(self, method, path, body=None):
        # Cloudflare answers Python's own user agent with 403.
        request = urllib.request.Request(self.url + path, method=method, headers={"User-Agent": "dev-gateway-check"})
        if self.token:
            request.add_unredirected_header("Authorization", f"Bearer {self.token}")
        if body is not None:
            request.data = json.dumps(body).encode()
            request.add_header("Content-Type", "application/json")
        try:
            try:
                with OPENER.open(request, timeout=20) as response:
                    raw = response.read()
            except urllib.error.HTTPError as error:
                raise Refused(self.name, error.code, error_code(error.code, error.read())) from None
        except (OSError, http.client.HTTPException):
            raise Refused(self.name, 0, "unreachable") from None
        try:
            return json.loads(raw) if raw else {}
        except ValueError:
            raise Refused(self.name, 0, "invalid_answer") from None


def patiently(service, *request):
    delay = float(os.environ.get("DEV_GATEWAY_RETRY_DELAY", "5"))
    for left in reversed(range(6)):
        try:
            return service(*request)
        except Refused as refusal:
            if not refusal.transient or not left:
                raise
        time.sleep(delay)


# Two runs exchanging the same refresh token make the backend drop the session.
@contextlib.contextmanager
def session_lock(args):
    with open(f"{args.session}.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def save(path, value):
    staged = f"{path}.new"
    with os.fdopen(os.open(staged, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as file:
        json.dump(value, file)
        file.flush()
        os.fsync(file.fileno())
    os.replace(staged, path)
    folder = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
    try:
        os.fsync(folder)
    finally:
        os.close(folder)


def save_session(path, answer):
    save(path, {"refresh_token": answer["refresh_token"]})


def signed_in(args):
    try:
        with open(args.session) as file:
            refresh = json.load(file)["refresh_token"]
    except (FileNotFoundError, ValueError, KeyError):
        return None
    try:
        answer = patiently(Service("the dev backend", args.backend), "POST", "/api/auth/device/refresh", {"refresh_token": refresh})
    except Refused as refusal:
        if refusal.status == 401:
            return None
        raise
    save_session(args.session, answer)
    return Service("the dev backend", args.backend, answer["access_token"])


def sign_out(args, backend):
    backend("POST", "/api/auth/device/revoke-own", {})
    os.remove(args.session)


def registrations(args, backend):
    return [
        gateway
        for gateway in patiently(backend, "GET", "/api/gateways")["items"]
        if gateway["enabled"] and gateway["endpoint"].rstrip("/") == args.gateway.rstrip("/")
    ]


def refusal_of(backend, gateway):
    try:
        patiently(backend, "POST", f"/api/gateways/{gateway['id']}/check")
    except Refused as refusal:
        return refusal.code


def report(gateway, code):
    if code is None:
        print(f"registered gateway ok: \"{gateway['name']}\"")
        return
    hint = HINTS.get(code, "a new key does not fix that")
    print(f"DRIFT: the dev gateway fails the dev backend's registration \"{gateway['name']}\" ({code}); {hint}")


def gateway_admin(args):
    return Service("the dev gateway", args.gateway, os.environ.get("API_KEY", ""))


def active_keys(args):
    return [
        key
        for key in patiently(gateway_admin(args), "GET", "/v1/keys")["items"]
        if not key["revoked"] and (key["spec"]["expires_at"] is None or key["spec"]["expires_at"] > time.time())
    ]


def unsettled_keys(args):
    """`issuing`: the label of each requested key whose ID is not recorded, with the time; `offered`: pending IDs by registration."""
    try:
        with open(f"{args.session}.pending") as file:
            return json.load(file)
    except FileNotFoundError:
        return {"issuing": {}, "offered": {}}


def save_unsettled(args, issuing, offered):
    save(f"{args.session}.pending", {"issuing": issuing, "offered": offered})


# The backend may hold any of these, whatever its check or revision says: a restored database brings back an older key.
def in_doubt(args, gateway, active):
    pending = unsettled_keys(args)["offered"].get(gateway["id"], [])
    return [key["id"] for key in active if key["id"] in pending]


# The backend never got any of these: a key is offered only after its ID has replaced its label in the record.
def never_offered(args, active):
    issuing = unsettled_keys(args)["issuing"]
    return [key for key in active if key["spec"]["label"] in issuing]


def report_never_offered():
    print(f"UNSETTLED: the dev gateway may hold a new key that was never offered to the backend; {REPAIR}")


def report_unsettled(gateway):
    print(f"UNSETTLED: a key issued for \"{gateway['name']}\" is active without certainly being the one the backend uses; {REPAIR}")


def check(args):
    try:
        active = active_keys(args)
    except Refused as refusal:
        if refusal.status != 401:
            raise
        print("DRIFT: the running dev gateway does not take the API_KEY of its env file; "
              "run scripts/agents/k8s-dev.sh apply, then scripts/agents/k8s-dev.sh restart gateway")
        return 1
    if not active:
        print(f"DRIFT: the dev gateway holds no active integration key, so it refuses every registered gateway; {REPAIR}")
        return 1
    backend = signed_in(args)
    if not backend:
        print(f"UNVERIFIED: no approved session to ask the dev backend about its registered gateway; {REPAIR} and approve its code")
        return 1
    found = registrations(args, backend)
    if not found:
        print(f"UNVERIFIED: the approved account has no enabled registration of the dev gateway; {REPAIR} and approve from the account that has it")
        return 1
    codes = [refusal_of(backend, gateway) for gateway in found]
    for gateway, code in zip(found, codes):
        report(gateway, code)
        if code is None and in_doubt(args, gateway, active):
            report_unsettled(gateway)
    if never_offered(args, active):
        report_never_offered()
    return int(any(codes))


def pair(args):
    backend = Service("the dev backend", args.backend)
    offer = backend("POST", "/api/auth/device/code",
                    {"device_name": "Dev gateway check", "client_device_id": "viptv-dev-gateway-check"})
    print("Approve \"Dev gateway check\" while signed in to the account that registered the dev gateway:\n"
          f"  {offer['verification_uri_complete']}\n"
          f"  code {offer['user_code']}, valid for {offer['expires_in'] // 60} minutes", flush=True)
    deadline = time.monotonic() + offer["expires_in"]
    while time.monotonic() < deadline:
        time.sleep(offer["interval"])
        try:
            with session_lock(args):
                save_session(args.session, backend("POST", "/api/auth/device/token", {"device_code": offer["device_code"]}))
        except Refused as refusal:
            if refusal.code == "authorization_pending" or refusal.transient:
                continue
            if refusal.code in ("access_denied", "expired_token"):
                break
            raise
        print("approved")
        return 0
    print("not approved; nothing changed")
    return 1


def revoke(args, key):
    try:
        patiently(gateway_admin(args), "DELETE", f"/v1/keys/{key}")
    except Refused as refusal:
        print(f"{refusal}; the unused key {key} stays active")
        return False
    return True


def revoke_never_offered(args):
    """Whether no key that was never offered is left active."""
    issuing = unsettled_keys(args)["issuing"]
    if not issuing:
        return True
    left = {key["spec"]["label"] for key in never_offered(args, active_keys(args)) if not revoke(args, key["id"])}
    recent = time.time() - LATE_ISSUE
    save_unsettled(args, {label: at for label, at in issuing.items() if label in left or at > recent}, unsettled_keys(args)["offered"])
    if left:
        report_never_offered()
    return not left


def issue_key(args, gateway, before):
    """The ID and the secret of a new key, whose ID is recorded with the pending ones in before."""
    record = unsettled_keys(args)
    label = f"Backend registration {gateway['id']} {secrets.token_hex(16)}"
    save_unsettled(args, {**record["issuing"], label: int(time.time())}, record["offered"])
    admin = gateway_admin(args)
    try:
        answer = admin("POST", "/v1/keys", {
            "label": label,
            "namespaces": [gateway["namespace"]],
            "scopes": SCOPES,
            "quotas": QUOTAS,
            "expires_at": None,
        })
        try:
            key, secret, answered = answer["key"]["id"], answer["secret"], answer["key"]["spec"]["label"]
        except (KeyError, TypeError):
            key = None
        if not isinstance(key, str) or answered != label:
            raise Refused(admin.name, 0, "invalid_answer")
        save_unsettled(args, record["issuing"], {**record["offered"], gateway["id"]: [*before, key]})
    except (Refused, OSError):
        report_never_offered()
        raise
    return key, secret


def replace_key(args, backend, gateway, before):
    """Whether no key is pending after the offer of a new one; before are those pending until then."""
    def leave_pending(keys):
        record = unsettled_keys(args)
        save_unsettled(args, record["issuing"], {**record["offered"], gateway["id"]: keys})
        return not keys

    new, secret = issue_key(args, gateway, before)
    maybe_saved = []

    def offer():
        try:
            answer = backend("PUT", f"/api/gateways/{gateway['id']}", {
                **{field: gateway[field] for field in ("name", "endpoint", "namespace", "priority")},
                "integration_key": secret,
            })
            if not isinstance(answer, dict) or answer.get("id") != gateway["id"]:
                raise Refused(backend.name, 0, "invalid_answer")
        except Refused as refusal:
            maybe_saved.append(refusal.code not in NOT_SAVED)
            raise

    try:
        patiently(offer)
    except Refused as refusal:
        print(f"{refusal} to the new key for \"{gateway['name']}\"")
        return not any(maybe_saved) and revoke(args, new) and leave_pending(before)
    print(f"registered a new key for \"{gateway['name']}\"")
    still_active = [key for key in before if not revoke(args, key)]
    # What is still active takes another new key to settle, which then replaces this one.
    return leave_pending([*still_active, new] if still_active else [])


def reconcile(args, backend, gateway):
    """The refusal of the registration's key, if any, and whether no key is pending that a repair could settle."""
    code = refusal_of(backend, gateway)
    if code not in (None, UNKNOWN_KEY):
        return code, True
    before = in_doubt(args, gateway, active_keys(args))
    if code is None and not before:
        return None, True
    settled = replace_key(args, backend, gateway, before)
    return refusal_of(backend, gateway), settled


def repair(args):
    tidy = revoke_never_offered(args)
    backend = signed_in(args)
    if not backend:
        return 3
    found = registrations(args, backend)
    failed = False
    for gateway in found:
        if gateway["can_manage"]:
            code, settled = reconcile(args, backend, gateway)
        else:
            code, settled = refusal_of(backend, gateway), True
            if code == UNKNOWN_KEY or code is None and in_doubt(args, gateway, active_keys(args)):
                found = []
                break
        if not settled:
            report_unsettled(gateway)
        report(gateway, code)
        failed = failed or code is not None or not settled
    if not found:
        print("the approved account does not own an enabled registration of the dev gateway; signed it out")
        sign_out(args, backend)
        return 3
    return int(failed or not tidy)


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("command", choices=["check", "pair", "repair"])
    for option in ("--backend", "--gateway", "--session"):
        parser.add_argument(option, required=True)
    args = parser.parse_args()
    if any(urllib.parse.urlsplit(url).scheme != "https" for url in (args.backend, args.gateway)):
        print("registered gateway: credentials only go to https origins", file=sys.stderr)
        return 2
    try:
        if args.command == "pair":
            return pair(args)
        with session_lock(args):
            return {"check": check, "repair": repair}[args.command](args)
    except Refused as refusal:
        print(f"registered gateway: {refusal}", file=sys.stderr)
    except OSError as error:
        print(f"registered gateway: cannot save {args.session} or its record: {error.strerror}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
