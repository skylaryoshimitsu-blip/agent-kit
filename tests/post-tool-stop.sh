#!/usr/bin/env bash
# Checks that hooks/post-tool.sh ends the turn when Golden pressed Stop in Koliseum.
# Talks to a stand-in on this machine; reaches neither Koliseum nor Discord.
# Usage: bash tests/post-tool-stop.sh
hooks="$(cd "$(dirname "$0")/.." && pwd)/hooks"
tmp="$(mktemp -d)"
cat > "$tmp/srv.py" <<'P'
import http.server, sys
d = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"])).decode()
        open(d + "/got", "a").write(body + "\n")
        self.send_response(200); self.end_headers()
        self.wfile.write(open(d + "/answer", "rb").read() if "stop_status" in body else b"{}")
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(d + "/port", "w").write(str(s.server_port))
s.serve_forever()
P
python3 "$tmp/srv.py" "$tmp" & srv=$!
trap 'kill $srv; rm -rf "$tmp"' EXIT
until [ -s "$tmp/port" ]; do sleep 0.1; done
fails=0; proj=""
new() { proj="$tmp/p$RANDOM$RANDOM"; mkdir -p "$proj"; : > "$tmp/got"; }
# run <script> [args]: one hook call, as in a cloud session; CLOUD= leaves that out
run() {
  jq -cn --arg d "$proj" '{session_id:"test", tool_name:"Read", cwd:$d, prompt:"hi", tool_input:{}, tool_response:{}}' \
    | env -u DISCORD_LOG_MIRROR_WEBHOOK NO_PROXY=127.0.0.1 no_proxy=127.0.0.1 DRY_RUN=1 CLAUDE_PROJECT_DIR="$proj" \
      KOLISEUM_INGEST_SECRET="${SECRET-s}" CLAUDE_CODE_REMOTE_SESSION_ID="${CLOUD-cse_1}" \
      KOLISEUM_INGEST_URL="${URL-http://127.0.0.1:$(cat "$tmp/port")}" bash "$hooks/$1" ${2:-}
}
answer() { printf '{"ok":true,"stop":%s}' "$1" > "$tmp/answer"; }
asked() { grep -c stop_status "$tmp/got"; }
is() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (expected: $3, got: $2)"; fails=$((fails + 1)); fi; }

new; answer false; is "not asked to stop: prints nothing" "$(run post-tool.sh)" ""
is "  and it did ask, with the cloud session" "$(grep stop_status "$tmp/got" | jq -r .cloud_session_id)" cse_1
answer true; out="$(run post-tool.sh)"
is "asked to stop: ends the turn" "$(printf '%s' "$out" | jq -c .continue)" false
is "  prints that and nothing else" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 1
is "  its run closes as cancelled, saying why" "$(tail -1 "$tmp/got" | jq -r '.action + " " + .status + " " + (.summary | split("\n")[0])')" "close cancelled Stopped from Koliseum."
n="$(wc -l < "$tmp/got")"; run turn.sh turn_end
is "  the end of that turn does not reopen it" "$(wc -l < "$tmp/got")" "$n"
run turn.sh prompt; answer false
is "a later message: still stopped after one action" "$(run post-tool.sh | jq -c .continue)" false
is "  and its run is closed again" "$(tail -1 "$tmp/got" | jq -r '.action + " " + .status')" "close cancelled"
new; answer null; run post-tool.sh; run post-tool.sh
is "not started from Koliseum: keeps asking at first" "$(asked)" 2
echo 1 > "$proj/.agent/state-test-stop_asked"; run post-tool.sh; run post-tool.sh
is "  then leaves off" "$(asked)" 3
new; answer true; is "not a cloud session: never asks" "$(CLOUD= run post-tool.sh)$(asked)" 0
new; is "no secret: never asks" "$(SECRET= run post-tool.sh)$(asked)" 0
new; is "Koliseum unreachable: carries on" "$(URL=http://127.0.0.1:1 run post-tool.sh)" ""
new; echo '<html>' > "$tmp/answer"; is "an answer that makes no sense: carries on" "$(run post-tool.sh)" ""

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
