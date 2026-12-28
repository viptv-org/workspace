#!/usr/bin/env bash
# Checks dev-gateway.sh registered and repair against fake-registration.py: a
# registered key the gateway takes passes; one it refuses, a gateway with no active
# key, a changed bootstrap key, an account without the registration and a missing or
# signed-out session fail and name the repair; repair asks for an approval once,
# registers a new key without changing the registration, signs out an account that
# does not own it, and replaces only a key the gateway does not know; a new key is
# revoked when the backend says it did not save it and kept when that is unknown; keys
# left over from lost answers are revoked once it is certain which key the backend
# holds, and the key it holds never is; the
# session survives overlapping checks and a lost answer; credentials go to the
# configured HTTPS origins only, never after a redirect, over plain HTTP or to an
# untrusted certificate; and no key or token reaches the output or a command line.
set -uo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
script=$here/../dev-gateway.sh
tmp=$(mktemp -d)
trap 'kill "$server" 2>/dev/null; rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }

fake=$tmp/fake state=$tmp/state
mkdir -p "$fake" "$state" "$tmp/kmp" "$tmp/bin"
python3 -I "$here/fake-registration.py" "$fake" &
server=$!
for _ in $(seq 100); do [ -s "$fake/gateway-host" ] && break; sleep 0.1; done
[ -s "$fake/gateway-host" ] || { echo "FAIL: the fake services did not start" >&2; exit 1; }
backend=https://$(cat "$fake/backend-host") gateway=https://$(cat "$fake/gateway-host") plain=http://$(cat "$fake/plain-host")
export SSL_CERT_FILE=$fake/cert.pem

printf 'KMP_HOSTNAME=%s\nKMP_GATEWAY_HOSTNAME=%s\n' "${backend#https://}" "${gateway#https://}" > "$tmp/kmp/config.env"
echo "API_KEY='bootstrap-secret-value'" > "$state/env"
real_python=$(command -v python3)
printf '#!/usr/bin/env bash\necho "$*" >> "%s/argv"\nexec "%s" "$@"\n' "$tmp" "$real_python" > "$tmp/bin/python3"
chmod +x "$tmp/bin/"*
export PATH=$tmp/bin:$PATH DEV_GATEWAY_STATE=$state DEV_GATEWAY_K8S=false DEV_BACKEND_KMP=$tmp/kmp/kmp.sh DEV_GATEWAY_RETRY_DELAY=0

post() { curl -sS -X POST "$backend$1" -d "${2:-}"; }
sign_in() { post /test/session "{\"account\":$1}" > "$state/check-session.json"; }
run() {
    : > "$fake/requests"
    out=$(timeout 30 "$script" "$@" 2>&1)
    code=$?
    printf '%s\n' "$out" >> "$tmp/all-output"
    ! grep -q REVOKED-CURRENT "$fake/requests" || fail "$* revoked the key the backend holds: $(cat "$fake/requests")"
}
lose() { echo "$*" > "$fake/lose"; }
changed() { grep -qE 'PUT|gateway (POST|DELETE)' "$fake/requests"; }
other_key() { admin POST "" '{"label":"other","namespaces":["dev"],"scopes":[],"expires_at":null}' | jq -r .key.id; }
unsettled='^UNSETTLED: .*"Home gateway".*dev-gateway.sh repair$'
asked() { grep -c -- "$1" "$fake/requests"; }
admin() { curl -sS -X "$1" -H 'Authorization: Bearer bootstrap-secret-value' "$gateway/v1/keys$2" ${3:+-d "$3"}; }
revoked() { admin GET "" | jq -c '[.items[].revoked]'; }

echo "an accepted registered key:"
post /test/seed > /dev/null
sign_in 2
run registered
[ $code = 0 ] && [ "$out" = 'registered gateway ok: "Home gateway"' ] || fail "an accepted key did not pass ($code): $out"
[ "$(asked '^backend POST /api/gateways/home-id/check$')" = 1 ] || fail "the backend was not asked to check its own key: $(cat "$fake/requests")"
[ "$(stat -c %a "$state/check-session.json")" = 600 ] || fail "the session file is readable by others"
run registered
[ $code = 0 ] || fail "a second check could not use the rotated session ($code): $out"

echo "a granted account can check too:"
sign_in 3
run registered
[ $code = 0 ] || fail "a granted account could not check ($code): $out"

echo "overlapping checks keep the session:"
sign_in 2
for n in 1 2 3 4; do "$script" registered > "$tmp/parallel-$n" 2>&1 & pids[n]=$!; done
for n in 1 2 3 4; do wait "${pids[n]}" || fail "an overlapping check failed: $(cat "$tmp/parallel-$n")"; done

echo "a gateway that is down for a moment:"
echo 2 > "$fake/down"
run registered
[ $code = 0 ] || fail "a short outage failed the check ($code): $out"
echo 99 > "$fake/down"
run registered
[ $code = 1 ] && grep -q '(gateway_unavailable); a new key does not fix that' <<<"$out" || fail "an outage was reported as something else ($code): $out"
rm "$fake/down"

echo "a stable bootstrap key does not hide a refused registered key:"
post /test/new-store > /dev/null
post /test/seed > /dev/null
seeded=$(admin GET "" | jq -r '.items[0].id')
other_key > /dev/null
admin DELETE "/$seeded" > /dev/null
run registered
[ $code = 1 ] && grep -q '^DRIFT: .*"Home gateway" (gateway_key_rejected); run scripts/agents/dev-gateway.sh repair$' <<<"$out" ||
    fail "a refused registered key was not reported with its repair ($code): $out"

echo "a gateway with an empty key store needs no session to be found out:"
post /test/new-store > /dev/null
rm "$state/check-session.json"
run registered
[ $code = 1 ] && grep -q '^DRIFT: the dev gateway holds no active integration key.*dev-gateway.sh repair$' <<<"$out" ||
    fail "an empty key store was not reported ($code): $out"
grep -q '^backend' "$fake/requests" && fail "the empty key store was not reported from the gateway alone: $(cat "$fake/requests")"

echo "a changed bootstrap key:"
echo 'API_KEY=another-value' > "$state/env"
run registered
[ $code = 1 ] && grep -q '^DRIFT: .*does not take the API_KEY.*k8s-dev.sh restart gateway$' <<<"$out" || fail "a changed bootstrap key was not reported ($code): $out"
echo "API_KEY='bootstrap-secret-value'" > "$state/env"

echo "without a usable session the check is unverified, never green:"
post /test/seed > /dev/null
run registered
[ $code = 1 ] && grep -q '^UNVERIFIED: no approved session.*dev-gateway.sh repair' <<<"$out" || fail "a missing session passed ($code): $out"
echo '{"refresh_token":"signed-out"}' > "$state/check-session.json"
run registered
[ $code = 1 ] && grep -q '^UNVERIFIED: no approved session' <<<"$out" || fail "a signed-out session passed ($code): $out"
sign_in 4
run registered
[ $code = 1 ] && grep -q '^UNVERIFIED: the approved account has no enabled registration' <<<"$out" || fail "an account without the registration passed ($code): $out"

echo "repair asks for an approval, then registers a new key:"
post /test/new-store > /dev/null
rm "$state/check-session.json"
echo 2 > "$fake/approve"
run repair
[ $code = 0 ] || fail "repair exited $code: $out"
grep -q 'https://kmp.test.invalid/device?code=12345678' <<<"$out" || fail "repair did not say where to approve: $out"
grep -q '^registered a new key for "Home gateway"$' <<<"$out" && [ "$(tail -1 <<<"$out")" = 'registered gateway ok: "Home gateway"' ] ||
    fail "repair did not report the new key and its check: $out"
[ "$(asked '^backend PUT /api/gateways/home-id$')" = 1 ] || fail "repair did not replace the key in place: $(cat "$fake/requests")"
run registered
[ $code = 0 ] || fail "the check after the repair failed ($code): $out"

echo "a proxy's error during the approval does not end it:"
rm "$state/check-session.json"
echo 2 > "$fake/approve"
lose POST /api/auth/device/token proxy undone 1 0
run repair
[ $code = 0 ] && [ ! -e "$fake/lose" ] && grep -q '^approved$' <<<"$out" || fail "a proxy's error ended the approval ($code): $out"

echo "repair leaves an accepted key alone and asks nobody again:"
run repair
[ $code = 0 ] || fail "repair of an accepted key exited $code: $out"
grep -qE 'PUT|gateway POST|device/code' "$fake/requests" && fail "repair changed an accepted registration: $(cat "$fake/requests")"

echo "a key the backend did not save is revoked, one it may have saved is kept:"
for answer in "gateway_already_configured [true]" "gateway_unavailable [true]" "gateway_storage_unavailable [false]" "unauthorized [false]"; do
    read -r refusal expected <<<"$answer"
    post /test/new-store > /dev/null
    echo "$refusal" > "$fake/refuse-put"
    run repair
    [ $code = 1 ] && grep -q "answered $refusal to the new key" <<<"$out" && grep -q '^DRIFT:' <<<"$out" || fail "a replacement refused with $refusal passed ($code): $out"
    [ "$(revoked)" = "$expected" ] || fail "after $refusal the new key's revoked state is $(revoked), not $expected"
    [ "$(grep -c "$unsettled" <<<"$out")" = "$([ "$expected" = '[true]' ]; echo $?)" ] || fail "after $refusal repair misjudged whether the key may be in use: $out"
done
rm "$fake/refuse-put"

for how in connection proxy; do
    echo "a saved key whose answer is lost ($how) survives an unreachable gateway:"
    post /test/new-store > /dev/null
    lose PUT /api/gateways/home-id "$how" done 1 99
    run repair
    [ $code = 1 ] && grep -q '^DRIFT: .*(gateway_unavailable)' <<<"$out" || fail "an unsettled repair was reported as something else ($code): $out"
    grep -q "$unsettled" <<<"$out" || fail "an unsettled repair did not say so: $out"
    grep -q 'gateway DELETE' "$fake/requests" && fail "a key the backend may have saved was revoked: $(cat "$fake/requests")"
    [ "$(revoked)" = '[false]' ] || fail "the key the backend saved is not active: $(revoked)"
    rm -f "$fake/down"
    run registered
    [ $code = 0 ] || fail "the backend was left with a refused key ($code): $out"
    run repair
    [ $code = 0 ] && [ "$(revoked)" = '[false]' ] || fail "the next repair did not leave the saved key alone ($code, $(revoked)): $out"
done

echo "a key whose answer is lost is offered again:"
post /test/new-store > /dev/null
lose PUT /api/gateways/home-id connection undone 1 0
run repair
[ $code = 0 ] && grep -q '^registered a new key for "Home gateway"$' <<<"$out" && [ "$(revoked)" = '[false]' ] && [ "$(asked '^gateway POST /v1/keys$')" = 1 ] ||
    fail "one lost answer was not settled with the same key ($code, $(revoked)): $out"

echo "the only active key is the one the backend holds:"
post /test/new-store > /dev/null
lose PUT /api/gateways/home-id connection done 99 0
run repair
rm "$fake/lose"
[ $code = 0 ] && [ "$(tail -1 <<<"$out")" = 'registered gateway ok: "Home gateway"' ] && [ "$(revoked)" = '[false]' ] ||
    fail "an accepted key with no other active one was not enough ($code, $(revoked)): $out"

for lost in 1 2 3; do
    echo "a key that was not saved, then $lost saved without an answer:"
    post /test/new-store > /dev/null
    other=$(other_key)
    lose PUT /api/gateways/home-id proxy undone 99 0
    run repair
    [ $code = 1 ] && grep -q '^DRIFT: .*(gateway_key_rejected); run scripts/agents/dev-gateway.sh repair$' <<<"$out" && grep -q "$unsettled" <<<"$out" ||
        fail "a key that was not saved was reported as something else ($code): $out"
    kept=false leftover=true
    for _ in $(seq "$lost"); do
        lose PUT /api/gateways/home-id connection done 99 0
        run repair
        kept+=,false leftover+=,true
        [ $code = 1 ] && grep -q "$unsettled" <<<"$out" || fail "a repair that cannot tell the registered key passed ($code): $out"
        [ "$(revoked)" = "[false,$kept]" ] || fail "a key was revoked without knowing which one the backend holds: $(revoked)"
    done
    run registered
    [ $code = 0 ] && grep -qx 'registered gateway ok: "Home gateway"' <<<"$out" && grep -q "$unsettled" <<<"$out" && ! changed ||
        fail "the check did not name the leftover keys next to an accepted one ($code): $out"
    rm "$fake/lose"
    if [ "$lost" = 3 ]; then
        sign_in 3
        echo 2 > "$fake/approve"
    fi
    run repair
    [ "$(asked '^backend POST /api/auth/device/revoke-own$')" = "$((lost / 3))" ] || fail "only an account that cannot replace the key has to make room for the owner: $out"
    [ $code = 0 ] && [ "$(tail -1 <<<"$out")" = 'registered gateway ok: "Home gateway"' ] || fail "the repair after lost answers did not settle ($code): $out"
    [ "$(revoked)" = "[false,$leftover,false]" ] || fail "the settled repair left other keys active than its own and the one it did not issue: $(revoked)"
    [ "$(admin GET "" | jq -r '.items[0].id')" = "$other" ] || fail "the fixture lists the keys in another order"
    run registered
    [ $code = 0 ] && [ "$out" = 'registered gateway ok: "Home gateway"' ] || fail "the check after the settled repair said something else ($code): $out"
    run repair
    [ $code = 0 ] && ! changed || fail "a settled registration was repaired again ($code): $(cat "$fake/requests")"
done
[ "$(stat -c %a "$state/check-session.json.keys")" = 600 ] || fail "the record of the registered key is readable by others"
! grep -qE 'pgk_|[0-9a-f]{64}' "$state/check-session.json.keys" || fail "the record of the registered key holds a secret"

# leave_active: the backend holds a new key for certain, and the one before it could not be revoked.
leave_active() {
    post /test/new-store > /dev/null
    other_key > /dev/null
    lose PUT /api/gateways/home-id proxy undone 99 0
    run repair
    lose DELETE '/v1/keys/*' connection undone 99 0
    run repair
    rm "$fake/lose"
    [ $code = 1 ] && grep -q 'stays active' <<<"$out" && [ "$(revoked)" = '[false,false,false]' ] || fail "a leftover key that could not be revoked was not reported ($code, $(revoked)): $out"
}
echo "a leftover key that could not be revoked goes with the next repair, without a new key:"
leave_active
lose DELETE '/v1/keys/*' connection undone 99 0
run repair
rm "$fake/lose"
[ $code = 1 ] && grep -q "$unsettled" <<<"$out" && [ "$(asked 'PUT\|gateway POST')" = 0 ] || fail "a working key was replaced because another could not be revoked ($code): $(cat "$fake/requests")"
run repair
[ $code = 0 ] && [ "$(revoked)" = '[false,true,false]' ] && [ "$(asked PUT)" = 0 ] || fail "the certain key was not used to clean up ($code, $(revoked)): $(cat "$fake/requests")"

echo "a record the registration has moved on from proves nothing:"
leave_active
post /test/hold "{\"id\":\"$(admin GET "" | jq -r '.items[1].id')\"}" > /dev/null
run repair
[ $code = 0 ] && [ "$(revoked)" = '[false,true,true,false]' ] || fail "a key that was saved late was not settled ($code, $(revoked)): $out"

echo "a restored database that reaches the recorded revision again proves nothing:"
leave_active
run repair
post /test/hold "{\"id\":\"$(admin GET "" | jq -r '.items[1].id')\",\"raise\":-6}" > /dev/null
lose PUT /api/gateways/home-id connection done 6 0
run repair
[ $code = 1 ] && [ ! -e "$fake/lose" ] && grep -q "$unsettled" <<<"$out" && [ "$(revoked)" = '[false,true,false,false]' ] || fail "an old record was taken for the new key's ($code, $(revoked)): $out"
run repair
[ $code = 0 ] && [ "$(revoked)" = '[false,true,true,true,false]' ] || fail "the restored registration was not settled ($code, $(revoked)): $out"

echo "a key someone registered by hand is left alone:"
post /test/new-store > /dev/null
by_hand=$(admin POST "" '{"label":"by hand","namespaces":["dev"],"scopes":["capabilities","create","read","renew","release"],"expires_at":null}' | jq -r .key.id)
other_key > /dev/null
post /test/hold "{\"id\":\"$by_hand\"}" > /dev/null
run repair
[ $code = 0 ] && ! changed && ! grep -q UNSETTLED <<<"$out" || fail "a key registered by hand was replaced ($code): $out $(cat "$fake/requests")"

echo "a registered key that lacks a scope is not replaced:"
post /test/new-store > /dev/null
post /test/seed '{"scopes":["capabilities"]}' > /dev/null
for command in registered repair; do
    run "$command"
    [ $code = 1 ] && grep -q '^DRIFT: .*"Home gateway" (gateway_scope_missing)' <<<"$out" && ! grep -q 'dev-gateway.sh repair' <<<"$out" ||
        fail "$command reported a key without its scopes as something else ($code): $out"
    grep -qE 'PUT|gateway (POST|DELETE)' "$fake/requests" && fail "$command replaced a key that is still active: $(cat "$fake/requests")"
done
[ "$(revoked)" = '[false]' ] || fail "the registered key did not stay as it was: $(revoked)"

echo "an account that does not own the registration is signed out:"
for account in 3 4; do
    sign_in "$account"
    echo 2 > "$fake/approve"
    post /test/new-store > /dev/null
    run repair
    [ $code = 0 ] && grep -q 'does not own an enabled registration of the dev gateway; signed it out' <<<"$out" ||
        fail "repair with account $account's session did not move on to the owner ($code): $out"
    [ "$(asked '^backend POST /api/auth/device/revoke-own$')" = 1 ] || fail "repair kept account $account's session"
done

echo "a code nobody approves changes nothing:"
rm "$state/check-session.json"
for answer in "" deny; do
    [ -z "$answer" ] || echo "$answer" > "$fake/approve"
    run repair
    [ $code = 1 ] && grep -q '^not approved; nothing changed$' <<<"$out" || fail "an unapproved code (${answer:-expired}) exited $code: $out"
    [ ! -e "$state/check-session.json" ] || fail "an unapproved code left a session"
    grep -qE 'PUT|gateway POST' "$fake/requests" && fail "an unapproved repair changed something: $(cat "$fake/requests")"
done

echo "a lost refresh answer does not cost the session:"
post /test/seed > /dev/null
sign_in 2
lose POST /api/auth/device/refresh connection done 1 0
run registered
[ $code = 0 ] && [ ! -e "$fake/lose" ] || fail "a lost refresh answer failed the check ($code): $out"

echo "credentials go to the configured HTTPS origins:"
: > "$tmp/argv"
run registered
grep -q -- " check --backend $backend --gateway $gateway --session " "$tmp/argv" || fail "the helper did not get the configured origins: $(cat "$tmp/argv")"

echo "a redirect to plain HTTP is not followed:"
for service in backend gateway; do
    for command in registered repair; do
        [ "$command" = registered ] || post /test/new-store > /dev/null
        echo "$service" > "$fake/redirect"
        run "$command"
        rm "$fake/redirect"
        [ $code = 2 ] && grep -q "the dev $service answered HTTP 302" <<<"$out" || fail "$command took a redirect from the $service for an answer ($code): $out"
        grep -q "^$service " "$fake/requests" || fail "$command did not reach the redirecting $service: $(cat "$fake/requests")"
        grep -qE '^plain .* /(api|v1)/' "$fake/requests" && fail "$command followed a redirect of the $service to plain HTTP: $(cat "$fake/requests")"
    done
    post /test/seed > /dev/null
done

echo "plain HTTP and an untrusted certificate get nothing:"
helper() { : > "$fake/requests"; out=$(API_KEY=bootstrap-secret-value python3 -I "$here/registered-gateway.py" "$@" --session "$state/check-session.json" 2>&1); code=$?; printf '%s\n' "$out" >> "$tmp/all-output"; }
for command in check pair repair; do
    helper "$command" --backend "$plain" --gateway "$gateway"
    [ $code = 2 ] && grep -q 'https' <<<"$out" && ! grep -qE ' /(api|v1)/' "$fake/requests" || fail "$command talked past a plain HTTP backend ($code): $out $(cat "$fake/requests")"
    helper "$command" --backend "$backend" --gateway "$plain"
    [ $code = 2 ] && grep -q 'https' <<<"$out" && ! grep -qE ' /(api|v1)/' "$fake/requests" || fail "$command talked past a plain HTTP gateway ($code): $out $(cat "$fake/requests")"
done
SSL_CERT_FILE=/dev/null run registered
[ $code = 2 ] && [ ! -s "$fake/requests" ] || fail "a certificate nobody trusts was accepted ($code): $out"

echo "a missing hostname stops the check:"
for name in KMP_HOSTNAME KMP_GATEWAY_HOSTNAME; do
    cp "$tmp/kmp/config.env" "$tmp/config.whole"
    sed -i "/^$name=/d" "$tmp/kmp/config.env"
    run registered
    [ $code = 2 ] && grep -q "no $name in " <<<"$out" && [ ! -s "$fake/requests" ] || fail "a config without $name exited $code: $out"
    mv "$tmp/config.whole" "$tmp/kmp/config.env"
done

echo "a dry run asks nothing:"
GATE_DRY_RUN=1 run repair
[ $code = 0 ] && [ ! -s "$fake/requests" ] || fail "a dry run reached a service ($code): $(cat "$fake/requests")"

echo "nothing secret is printed:"
grep -qE 'pgk_|bootstrap-secret|[0-9a-f]{64}|private text' "$tmp/all-output" "$tmp/argv" "$tmp"/parallel-* &&
    fail "a key, a token or a service's own text was printed or put on a command line"
[ -s "$tmp/argv" ] || fail "the fixture did not record the helper's command line"

[ "$failures" = 0 ] || exit 1
echo "registered-gateway: ok"
