#!/usr/bin/env bash
# Starts a checkout's built server on a throwaway home and checks each fork feature
# that a running server shows. Stops the server by its own PID.
#   smoke.sh <checkout> <expected-version, e.g. 0.1.8+monitor>
# CODEX_BIN picks the Codex CLI for the per-folder check; it never reaches a model.
set -euo pipefail

dir=$(cd "${1:?usage: smoke.sh <checkout> <version>}" && pwd)
want=${2:?usage: smoke.sh <checkout> <version>}
bin="$dir/apps/server/dist/bin.mjs"
[ -f "$bin" ] || { echo "no build at $bin" >&2; exit 1; }

nodev=$(sed -n 's/.*"node": *"\([0-9.]*\)".*/\1/p' "$dir/package.json" | head -1)
[ -x "$HOME/.nvm/versions/node/v$nodev/bin/node" ] && PATH="$HOME/.nvm/versions/node/v$nodev/bin:$PATH"
export DBUS_SESSION_BUS_ADDRESS=unix:path=/dev/null
[ "$(node --version)" = "v$nodev" ] || echo "warn: node $(node --version), package.json wants $nodev"

home=$(mktemp -d)
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')

# Real Codex behind a wrapper that logs each app-server's folder and requests.
codex=${CODEX_BIN:-$HOME/.local/share/agent-installs/codex/current/bin/codex}
[ -x "$codex" ] || codex=$(command -v codex || true)
mkdir -p "$home"/{userdata,codex-home,codex-log,folder-a,folder-b}
echo '{"OPENAI_API_KEY":"fake"}' >"$home/codex-home/auth.json"
echo 'openai_base_url = "http://127.0.0.1:9/v1"' >"$home/codex-home/config.toml"
cat >"$home/codex" <<EOF
#!/usr/bin/env bash
[ "\$1" = app-server ] || exec "$codex" "\$@"
echo "\$PWD" >"$home/codex-log/\$\$.cwd"
tee "$home/codex-log/\$\$.in" | "$codex" "\$@"
EOF
chmod +x "$home/codex"
cat >"$home/userdata/settings.json" <<EOF
{"providerInstances":{"codex":{"driver":"codex","enabled":true,"config":{"binaryPath":"$home/codex","homePath":"$home/codex-home","appServerPerCwd":true}}}}
EOF

T3CODE_ENVIRONMENT_LABEL=fork-smoke node "$bin" serve --base-dir "$home" --port "$port" --no-browser "$home" >"$home/server.log" 2>&1 &
pid=$!
cleanup() {
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  rm -rf "$home"
}
trap cleanup EXIT

base="http://127.0.0.1:$port"
for _ in $(seq 60); do curl -sf "$base/.well-known/t3/environment" >"$home/env.json" 2>/dev/null && break; sleep 0.5; done
[ -s "$home/env.json" ] || { echo "server did not start:"; tail -20 "$home/server.log"; exit 1; }

fails=0
check() { if [ "$2" = ok ]; then echo "PASS  $1"; else echo "FAIL  $1: $2"; fails=$((fails + 1)); fi; }
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$@"; }

got=$(field "$home/env.json" serverVersion)
check "version" "$([ "$got" = "$want" ] && echo ok || echo "got $got")"
echo "info  databaseMigration $(field "$home/env.json" databaseMigration)"
got=$(field "$home/env.json" label)
check "environment-label" "$([ "$got" = fork-smoke ] && echo ok || echo "label $got")"

node "$bin" auth mcp-token --base-dir "$home" --json >"$home/token.json" 2>"$home/token.err" || true
token=$(field "$home/token.json" token 2>/dev/null || true)
check "mcp-token" "$([ -n "$token" ] && echo ok || head -c 300 "$home/token.err")"

pair=$(node "$bin" pair --base-dir "$home" --base-url "$base" 2>&1 || true)
check "pair-base-url" "$(grep -q "Pairing URL: $base/pair" <<<"$pair" && echo ok || echo "no pairing URL on $base")"

if [ -n "$token" ]; then
  h=(-H "Authorization: Bearer $token" -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
  curl -s -D "$home/mcp.hdr" "${h[@]}" "$base/mcp" -o /dev/null \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"fork-smoke","version":"1"}}}'
  sid=$(sed -n 's/^mcp-session-id: *//Ip' "$home/mcp.hdr" | tr -d '\r')
  curl -s "${h[@]}" -H "mcp-session-id: $sid" "$base/mcp" -o /dev/null -d '{"jsonrpc":"2.0","method":"notifications/initialized"}'
  curl -s "${h[@]}" -H "mcp-session-id: $sid" "$base/mcp" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' >"$home/tools.txt"
  missing=$(python3 - "$home/tools.txt" <<'EOF'
import json, sys
raw = open(sys.argv[1]).read()
data = [l[5:] for l in raw.splitlines() if l.startswith("data:")]
tools = json.loads(data[0] if data else raw)["result"]["tools"]
schema = json.dumps(next(t for t in tools if t["name"] == "t3_thread_list").get("outputSchema", {}))
print(" ".join(f for f in ["branch", "worktreePath", "lastVisitedAt", "latestRunCompletedAt",
                           "pendingRequest", "hasActionableProposedPlan"] if f'"{f}"' not in schema))
EOF
  )
  check "list-worktree + list-unread" "$([ -z "$missing" ] && echo ok || echo "t3_thread_list lacks $missing")"
fi

if [ -n "$codex" ]; then
  turns() { cat "$home"/codex-log/*.in 2>/dev/null | grep -c '"method":"turn/start"' || true; }
  n=0
  for d in folder-a folder-b; do
    n=$((n + 1))
    git -C "$home/$d" init -q
    git -C "$home/$d" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
    node "$bin" project add "$home/$d" --base-dir "$home" >>"$home/codex.log" 2>&1 || true
    node "$bin" thread start "$home/$d" "say hi" --provider codex --model gpt-6.3-astra --json --base-dir "$home" >>"$home/codex.log" 2>&1 || true
    for _ in $(seq 60); do [ "$(turns)" -ge "$n" ] && break; sleep 0.25; done
  done
  got=$(python3 - "$home/codex-log" <<'EOF'
import json, pathlib, sys
seen = []
for log in pathlib.Path(sys.argv[1]).glob("*.in"):
    server = pathlib.Path(log.with_suffix(".cwd").read_text().strip()).name
    for line in log.read_text(errors="replace").splitlines():
        try: msg = json.loads(line)
        except ValueError: continue
        if msg.get("method") == "turn/start":
            seen.append(f'{pathlib.Path(msg["params"].get("cwd") or "?").name} in {server}')
print(", ".join(sorted(seen)))
EOF
  )
  check "codex-app-server-per-cwd" "$([ "$got" = "folder-a in folder-a, folder-b in folder-b" ] && echo ok || echo "turns ran: ${got:-none}; $(tail -c 300 "$home/codex.log")")"
else
  echo "SKIP  codex-app-server-per-cwd: no codex CLI, set CODEX_BIN"
fi
exit "$fails"
