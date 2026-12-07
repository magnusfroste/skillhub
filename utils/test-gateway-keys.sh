#!/bin/sh
# The receipt for the gateway: which key gets in where, and as whom.
#
#   sh utils/test-gateway-keys.sh
#
# Raises the real Kong image with this repo's kong.yml and kong-entrypoint.sh, an echo
# server in place of the functions container, and a handful of made-up keys. Nothing here
# touches a running store. Written 2026-12-07 when the slots went from ten to fifty: the
# list of consumers is long enough now that "I read it and it looked right" is not a check.
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
NET="gwtest-$$"; KONG="gwtest-kong-$$"; ECHO="gwtest-echo-$$"
IMAGE="$(sed -n 's/^ *image: *\(kong\/kong:[^ ]*\).*/\1/p' "$REPO/docker-compose.yml" | head -1)"
cleanup() { docker rm -f "$KONG" "$ECHO" >/dev/null 2>&1 || true; docker network rm "$NET" >/dev/null 2>&1 || true; }
trap cleanup EXIT INT TERM
cleanup
docker network create "$NET" >/dev/null

# Answers every request with the headers it received, so the test can read who Kong says is calling.
docker run -d --name "$ECHO" --network "$NET" --network-alias functions python:3-alpine python -c '
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _a(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n: self.rfile.read(n)
        b = json.dumps({k.lower(): v for k, v in self.headers.items()}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    do_GET = do_POST = do_PUT = _a
ThreadingHTTPServer(("0.0.0.0", 9000), H).serve_forever()' >/dev/null

# Before anything else: would a deploy of this tree put these files in force at all?
sh "$REPO/utils/stamp-gateway-rev.sh" --check || exit 1

PLUGINS="$(sed -n 's/^ *KONG_PLUGINS: *//p' "$REPO/docker-compose.yml" | head -1)"
# Slots 20 and 21 share a key on purpose; 13 is set but empty; 12 is not passed at all.
docker run -d --name "$KONG" --network "$NET" \
  -v "$REPO/volumes/api/kong.yml:/home/kong/temp.yml:ro" \
  -v "$REPO/volumes/api/kong-entrypoint.sh:/home/kong/kong-entrypoint.sh:ro" \
  -e KONG_DATABASE=off -e KONG_DECLARATIVE_CONFIG=/usr/local/kong/kong.yml -e KONG_ROUTER_FLAVOR=expressions \
  -e KONG_DNS_ORDER=LAST,A,CNAME -e KONG_PLUGINS="$PLUGINS" -e KONG_NGINX_WORKER_PROCESSES=1 \
  -e SUPABASE_ANON_KEY=test-anon -e SUPABASE_SERVICE_KEY=test-service \
  -e SUPABASE_PUBLISHABLE_KEY= -e SUPABASE_SECRET_KEY= \
  -e DASHBOARD_USERNAME=dash -e DASHBOARD_PASSWORD=dash-password \
  -e MCP_KEY_01=key-one -e MCP_KEY_11=key-eleven -e MCP_KEY_50=key-fifty \
  -e MCP_KEY_13= -e MCP_KEY_20=key-twice -e MCP_KEY_21=key-twice \
  --entrypoint /bin/sh "$IMAGE" /home/kong/kong-entrypoint.sh >/dev/null

n=0; until docker exec "$KONG" kong health >/dev/null 2>&1 || [ $n -ge 40 ]; do sleep 1; n=$((n+1)); done
docker exec "$KONG" kong health >/dev/null 2>&1 || { echo "Kong did not start:"; docker logs "$KONG" 2>&1 | tail -20; exit 1; }
echo "Kong is up ($IMAGE, ${n}s)"

fail=0
# call <path> [curl args...]  ->  "<http code> <x-consumer-username seen by the upstream>"
call() { p="$1"; shift; docker exec "$ECHO" python -c '
import sys, json, urllib.request
url, hdrs = sys.argv[1], dict(a.split(": ", 1) for a in sys.argv[2:])
req = urllib.request.Request(url, data=b"{}", method="POST", headers={"Content-Type": "application/json", **hdrs})
try:
    r = urllib.request.urlopen(req, timeout=10); code = r.status; body = r.read()
except urllib.error.HTTPError as e:
    code = e.code; body = e.read()
try: who = json.loads(body).get("x-consumer-username", "-")
except Exception: who = "-"
print(code, who)' "http://$KONG:8000$p" "$@"; }
check() { label="$1"; want="$2"; shift 2; got="$(call "$@")"
  if [ "$got" = "$want" ]; then printf '  %-62s ok\n' "$label"; else printf '  %-62s GOT %s WANTED %s\n' "$label" "$got" "$want"; fail=1; fi; }

echo "1. who gets in to /skillhub, and as whom"
check "no key"                                              "401 -"            /skillhub
check "a key nobody has"                                    "401 -"            /skillhub "apikey: not-a-key"
check "slot 01"                                             "200 agent_01"     /skillhub "apikey: key-one"
check "slot 11, the first of the new ones"                  "200 agent_11"     /skillhub "apikey: key-eleven"
check "slot 50, the last"                                   "200 agent_50"     /skillhub "apikey: key-fifty"
check "the service key"                                     "200 service_role" /skillhub "apikey: test-service"
check "a key sent as Bearer only"                           "401 -"            /skillhub "Authorization: Bearer key-eleven"
check "slot 11 claiming to be agent_01 in a header"         "200 agent_11"     /skillhub "apikey: key-eleven" "x-consumer-username: agent_01"
check "no key, claiming to be agent_01 in a header"         "401 -"            /skillhub "x-consumer-username: agent_01"
check "slot 11's key in the address instead of the header"   "401 -"            "/skillhub?apikey=key-eleven"

echo "2. slots that must not work"
check "a slot whose variable was never passed (literal text)" "401 -"          /skillhub 'apikey: $MCP_KEY_12'
check "a slot whose variable is empty"                      "401 -"            /skillhub "apikey: "
check "an unfilled slot's name as the key"                  "401 -"            /skillhub "apikey: MCP_KEY_30"
check "two slots given the same key: neither works"         "401 -"            /skillhub "apikey: key-twice"
if docker logs "$KONG" 2>&1 | grep -q 'THE SAME KEY is set for agent_20 agent_21'; then
  printf '  %-62s ok\n' "and the log names both slots, not the key"
else printf '  %-62s MISSING\n' "and the log names both slots, not the key"; fail=1; fi
if docker logs "$KONG" 2>&1 | grep -q 'key-twice'; then printf '  %-62s LEAKED\n' "the key itself is not in the log"; fail=1
else printf '  %-62s ok\n' "the key itself is not in the log"; fi

echo "3. an agent key opens /skillhub and nothing else"
for path in /mcp /rest/v1/ /rest/v1/rpc/index_run_end /embed /graphql/v1 /storage/v1/object/list/documents /auth/v1/settings /pg/tables /functions/v1/skillhub; do
  got="$(call "$path" "apikey: key-eleven")"; code="${got%% *}"
  case "$code" in 401|403|404) printf '  %-62s ok (%s)\n' "slot 11 on $path" "$code" ;;
    *) printf '  %-62s GOT %s\n' "slot 11 on $path" "$got"; fail=1 ;; esac
done

echo
if [ "$fail" = "0" ]; then echo "PASS -- every filled slot is itself, every other key is nobody."
else echo "FAIL -- see above."; docker logs "$KONG" 2>&1 | grep -i -E 'error|kong-entrypoint' | tail -10; exit 1; fi
