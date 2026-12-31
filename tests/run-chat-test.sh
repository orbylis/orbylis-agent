#!/bin/bash
# `orbylis-agent --chat` against fake agents: what they are started with, what they print turned into one form, resuming,
# refusals, and stopping.   usage: run-chat-test.sh ORBYLIS_AGENT_BINARY
bin=$1
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
export HOME=$work/home XDG_RUNTIME_DIR=$work/run XDG_CACHE_HOME=$work/cache GSETTINGS_BACKEND=memory
export ORBYLIS_AI_POLICY_DIR=$work/policy ORBYLIS_AGENT_AI_ENABLED=1 WORK=$work
export ORBYLIS_AGENT_CATALOG=$(dirname "$(readlink -f "$0")")/../data/agents.json
mkdir -p $HOME $XDG_RUNTIME_DIR $work/policy $work/child $work/leave; chmod 700 $XDG_RUNTIME_DIR
: > $work/child/$(id -u)
echo agents > $work/leave/$(id -u)
fail() { echo "FAIL: $1"; exit 1; }

cat > $work/claude <<'AGENT'
#!/bin/bash
if [ "$1 $2" = "auth status" ]; then [ -z "$FAKE_SIGNED_OUT" ]; exit; fi
printf '%s\n' "$@" > $WORK/args
cat > $WORK/input
pwd > $WORK/cwd
env | grep -E '^(ENABLE_TOOL_SEARCH|MCP_TOOL_TIMEOUT)=' > $WORK/env
[ -n "$FAKE_HANG" ] && { echo $$ > $WORK/pid; exec sleep 30; }
if [ -n "$FAKE_RETRY" ]; then
    for i in 1 2 3 4; do echo "{\"type\":\"system\",\"subtype\":\"api_retry\",\"attempt\":$i}"; done
fi
if [ -n "$FAKE_BROKEN" ]; then echo '{"type":"result","is_error":true,"result":"Please run the sign-in"}'; exit 1; fi
echo '{"type":"system","subtype":"init","session_id":"abc-123"}'
echo '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"One "}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"moment."}}}'
echo '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Done."}}}'
echo '{"type":"result","subtype":"success","result":"Done."}'
AGENT
cat > $work/codex <<'AGENT'
#!/bin/bash
if [ "$1 $2" = "login status" ]; then exit 0; fi
printf '%s\n' "$@" > $WORK/args
cat > $WORK/input
if [ -n "$FAKE_RETRY" ]; then
    for i in 1 2 3 4; do echo "{\"type\":\"error\",\"message\":\"Reconnecting... $i/5 (no network)\"}"; done
fi
echo '{"type":"thread.started","thread_id":"0199-th"}'
echo '{"type":"item.completed","item":{"type":"agent_message","text":"From Codex."}}'
echo '{"type":"turn.completed"}'
AGENT
chmod +x $work/claude $work/codex
export ORBYLIS_AGENT_CLAUDE_BINARY=$work/claude ORBYLIS_AGENT_CODEX_BINARY=$work/codex

chat() { printf '%s' "$2" | $bin --chat --agent $1; }
request='{"system":"Be {session} brief","prompt":"the question","tools":["/usr/libexec/tools","--mcp","/run/x.sock"]}'

out=$(chat claude "$request") || fail "claude: $out"
[ "$out" = '{"type":"session","id":"abc-123"}
{"type":"text","text":"One "}
{"type":"text","text":"moment."}
{"type":"text","text":"\n\nDone."}
{"type":"done"}' ] || fail "claude's events: $out"
[ "$(cat $work/input)" = "the question" ] || fail "the prompt is not on standard input"
[ "$(cat $work/cwd)" = "$XDG_CACHE_HOME/orbylis-agent/chat" ] || fail "not in its own empty folder: $(cat $work/cwd)"
grep -qx -- "--strict-mcp-config" $work/args || fail "other MCP servers not shut out"
grep -A1 -x -- "--tools" $work/args | tail -1 | grep -qx "" || fail "its own tools are on"
grep -qx "Be {session} brief" $work/args || fail "the instructions were changed: $(cat $work/args)"
grep -qF '"orby":{"command":' $work/args || fail "MCP config: $(cat $work/args)"
grep -qx -- "--resume" $work/args && fail "resumed a new conversation"
grep -qE -- "dangerously|bypass" $work/args && fail "runs without asking"
grep -qx "ENABLE_TOOL_SEARCH=false" $work/env || fail "environment"

chat claude '{"prompt":"more","session":"abc-123"}' >/dev/null || fail "resume"
grep -A1 -x -- "--resume" $work/args | grep -qx "abc-123" || fail "not resumed: $(cat $work/args)"
out=$(chat claude '{"prompt":"x","session":"--dangerously-skip-permissions"}'); [ $? = 2 ] || fail "a flag passed as a session: $out"

out=$(chat codex "$request") || fail "codex: $out"
grep -q '"id":"0199-th"' <<<"$out" && grep -q '"text":"From Codex."' <<<"$out" && grep -q '"done"' <<<"$out" || fail "codex's events: $out"
for flag in shell_tool unified_exec view_image apps; do grep -qx "$flag" $work/args || fail "$flag not turned off"; done
grep -q '^mcp_servers.orby.args=\["--mcp",' $work/args || fail "codex MCP: $(cat $work/args)"
grep -qx 'developer_instructions="Be {session} brief"' $work/args || fail "codex instructions: $(cat $work/args)"
grep -qE -- "dangerously|bypass" $work/args && fail "codex runs without asking"
[ "$(tail -1 $work/args)" = "-" ] || fail "the prompt is not read from input"
chat codex '{"prompt":"more","session":"0199-th"}' >/dev/null || fail "codex resume"
grep -A1 -x resume $work/args | grep -qx "0199-th" || fail "codex not resumed"

info=$($bin --chat-info --agent claude)
grep -q '"available":true' <<<"$info" && grep -q '"vendor":"Anthropic"' <<<"$info" && grep -q '"near":false' <<<"$info" || fail "info: $info"
grep -q '"near":true' <<<"$($bin --chat-info --agent claude --model local:)" || fail "a model here is near"
grep -q "not signed in" <<<"$(FAKE_SIGNED_OUT=1 $bin --chat-info --agent claude)" || fail "signed out not noticed"
out=$(FAKE_SIGNED_OUT=1 chat claude "$request"); [ $? = 3 ] || fail "ran signed out: $out"

for agent in claude codex; do
    out=$(FAKE_RETRY=1 chat $agent "$request") || fail "$agent retrying: $out"
    [ "$(grep -c '"retrying"' <<<"$out")" = 1 ] || fail "$agent: not told once that it keeps trying: $out"
done

out=$(FAKE_BROKEN=1 chat claude "$request"); [ $? = 4 ] || fail "a failure passed: $out"
grep -qF '"message":"Please run the sign-in"' <<<"$out" || fail "the reason is lost: $out"

out=$(ORBYLIS_AI_POLICY_DIR=$work/child chat claude "$request"); [ $? = 3 ] || fail "a child without leave: $out"
ORBYLIS_AI_POLICY_DIR=$work/leave chat claude "$request" >/dev/null || fail "a child with leave"
out=$(ORBYLIS_AGENT_AI_ENABLED=0 chat claude "$request"); [ $? = 1 ] || fail "ran with AI off"
out=$(chat opencode "$request"); [ $? = 3 ] || fail "an agent that cannot be kept to the tools ran: $out"

printf '%s' "$request" > $work/request
FAKE_HANG=1 $bin --chat --agent claude < $work/request >/dev/null & pid=$!
for i in $(seq 50); do [ -s $work/pid ] && break; sleep 0.1; done
agent=$(cat $work/pid); kill -TERM $pid; wait $pid
sleep 0.2; kill -0 $agent 2>/dev/null && { kill $agent; fail "stopping left the agent running"; }
echo "orbylis-agent chat: all checks passed"
