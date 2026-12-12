#!/usr/bin/env bats

load test_helper

setup() {
    setup_test_env
    # Use Bats' private directory directly. Nesting the control socket below
    # TEST_HOME can exceed the macOS Unix socket path limit.
    export TEST_ROOT="$BATS_TEST_TMPDIR"
    export SOCKET="$TEST_ROOT/request.sock"
    export CONTROL="$TEST_ROOT/control.sock"
    export POLICY="$TEST_ROOT/policy.json"
    export CREDENTIAL="$TEST_ROOT/credential"
    export UPSTREAM="$TEST_ROOT/fake-mcp.py"
    export STARTED="$TEST_ROOT/upstream.started"
    export BROKER="$REAL_DOTFILES_DIR/bin/agent-secret-broker"
    export PROXY="$REAL_DOTFILES_DIR/bin/agent-secret-proxy"
    export CTL="$REAL_DOTFILES_DIR/bin/agent-secretctl"
    export PYTHON=/usr/bin/python3

    [[ -x "$PYTHON" ]] || skip "/usr/bin/python3 is required"
    printf 'sentinel-credential-value' > "$CREDENTIAL"
    cat > "$UPSTREAM" <<EOF
#!$PYTHON
import json
import os
import signal
import sys
import time
from pathlib import Path

started = Path(sys.argv[1])
started.touch()
# Record the inherited signal mask: a blocked SIGTERM makes terminate() a no-op.
Path(f"{started}.mask").write_text("blocked" if signal.SIGTERM in signal.pthread_sigmask(signal.SIG_BLOCK, []) else "clear")
for line in sys.stdin:
    request = json.loads(line)
    method = request.get("method")
    request_id = request.get("id")
    if method == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {}}
    elif method == "ping":
        time.sleep(2.2)
        result = {"delayed": True}
    elif method == "notifications/initialized":
        continue
    elif method == "tools/list":
        result = {"tools": [{"name": "read.item"}, {"name": "write.item"}, {"name": "hidden.item"}]}
    elif method == "tools/call":
        name = request.get("params", {}).get("name")
        if name == "read.item":
            result = {"content": [{"text": "read-ok"}], "credential_env": os.environ.get("FAKE_SECRET", "missing")}
        elif name == "write.item":
            result = {"content": [{"text": "write-ok"}]}
        else:
            result = {"content": [{"text": "unexpected"}]}
    else:
        result = {"echo": method}
    if "id" in request:
        print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}, separators=(",", ":")), flush=True)
EOF
    chmod 700 "$UPSTREAM"
    cat > "$POLICY" <<EOF
{"consumer":"fixture","request_uid":$(id -u),"operator_uid":$(id -u),"upstream":{"argv":["$PYTHON","$UPSTREAM","$STARTED"],"credential_env":"FAKE_SECRET","credential_file":"$CREDENTIAL"},"tools":{"read":["read.item"],"write":["write.item"]}}
EOF
    chmod 600 "$POLICY" "$CREDENTIAL"
    "$BROKER" --policy "$POLICY" --socket "$SOCKET" --control-socket "$CONTROL" >"$TEST_ROOT/broker.log" 2>&1 &
    export BROKER_PID=$!
    # Python start-up under a parallel `just check` can exceed one second;
    # wait up to five before declaring the broker dead.
    for _ in {1..250}; do
        [[ -S "$SOCKET" && -S "$CONTROL" ]] && return
        sleep 0.02
    done
    cat "$TEST_ROOT/broker.log" >&2
    return 1
}

teardown() {
    if [[ -n "${BROKER_PID:-}" ]]; then
        kill "$BROKER_PID" 2>/dev/null || true
        wait "$BROKER_PID" 2>/dev/null || true
    fi
    # The orphan test's broker is not a child of this shell; reap it by pid.
    if [[ -s "$TEST_ROOT/orphan.pid" ]]; then
        kill "$(<"$TEST_ROOT/orphan.pid")" 2>/dev/null || true
    fi
    teardown_test_env
}

proxy_call() {
    printf '%s\n' "$1" | "$PROXY" --socket "$SOCKET"
}

pending_nonce() {
    python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["pending"][0]["nonce"])'
}

@test "initialize, tools/list filtering, and allowed read never return the credential" {
    run proxy_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    assert_success
    [[ "$output" == *'"protocolVersion":"2025-06-18"'* ]]

    run proxy_call '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
    assert_success
    [[ "$output" == '{"id":2,"jsonrpc":"2.0","result":{"tools":[{"name":"read.item"},{"name":"write.item"}]}}' ]]

    run proxy_call '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read.item","arguments":{}}}'
    assert_success
    [[ "$output" == *'"text":"read-ok"'* ]]
    [[ "$output" == *'"credential_env":"[REDACTED]"'* ]]
    [[ "$output" != *'sentinel-credential-value'* ]]
}

@test "unlisted MCP methods fail closed without forwarding" {
    for request in \
        '{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"secret://hidden"}}' \
        '{"jsonrpc":"2.0","id":5,"method":"prompts/get","params":{"name":"hidden"}}' \
        '{"jsonrpc":"2.0","id":6,"method":"x-vendor/secret"}'; do
        run proxy_call "$request"
        assert_success
        [[ "$output" == *'"code":-32601'* ]]
        [[ "$output" == *'"message":"method not allowed"'* ]]
    done
    [[ ! -e "$STARTED" ]]
}

@test "response delivery completes before the client session becomes idle" {
    run "$PYTHON" - "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" <<'PY'
import importlib.util
import json
import sys
import threading
import time
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("agent_secret_broker", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class SlowConnection:
    def __init__(self):
        self.closed = threading.Event()
        self.payloads = []

    def sendall(self, payload):
        time.sleep(0.1)
        if self.closed.is_set():
            raise OSError("session closed before response delivery")
        self.payloads.append(payload)


connection = SlowConnection()
broker = SimpleNamespace(policy=SimpleNamespace(credential="sentinel"))
session = module.ClientSession(broker, connection)
session._methods["1"] = "initialize"
session._idle.clear()
ready = threading.Event()


def close_when_idle():
    ready.set()
    if session._idle.wait(1):
        connection.closed.set()


closer = threading.Thread(target=close_when_idle)
closer.start()
ready.wait()
session._upstream_line(
    json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"ready": True}}).encode()
)
closer.join()

assert connection.payloads == [
    b'{"id":1,"jsonrpc":"2.0","result":{"ready":true}}\n'
]
PY
    assert_success
}

@test "methodless response from client is forwarded upstream, not rejected" {
    run "$PYTHON" - "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" <<'PY'
import importlib.util
import json
import sys
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("agent_secret_broker", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class RecordingConnection:
    def __init__(self):
        self.payloads = []

    def sendall(self, payload):
        self.payloads.append(payload)


class FakeUpstream:
    def __init__(self):
        self.sent = []

    def send(self, payload):
        self.sent.append(payload)


connection = RecordingConnection()
broker = SimpleNamespace(policy=SimpleNamespace(credential="sentinel"))
session = module.ClientSession(broker, connection)
session._upstream = FakeUpstream()

response_line = json.dumps({"jsonrpc": "2.0", "id": 42, "result": {"roots": []}}).encode()
session.handle_line(response_line + b"\n")

assert session._upstream.sent == [response_line], session._upstream.sent
assert connection.payloads == [], connection.payloads
PY
    assert_success
}

@test "initialize capabilities are filtered to match the allowed method set" {
    run "$PYTHON" - "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" <<'PY'
import importlib.util
import json
import sys
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("agent_secret_broker", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)


class RecordingConnection:
    def __init__(self):
        self.payloads = []

    def sendall(self, payload):
        self.payloads.append(payload)


connection = RecordingConnection()
broker = SimpleNamespace(policy=SimpleNamespace(credential="sentinel"))
session = module.ClientSession(broker, connection)
session._methods["1"] = "initialize"

session._upstream_line(
    json.dumps(
        {
            "jsonrpc": "2.0",
            "id": 1,
            "result": {
                "protocolVersion": "2025-06-18",
                "capabilities": {
                    "tools": {"listChanged": True},
                    "resources": {},
                    "prompts": {},
                    "logging": {},
                },
            },
        }
    ).encode()
)

sent = json.loads(connection.payloads[0])
assert sent["result"]["capabilities"] == {"tools": {"listChanged": True}}, sent
PY
    assert_success
}

@test "proxy loop returns cleanly when the selector loop raises OSError" {
    run "$PYTHON" - "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" <<'PY'
import importlib.util
import pathlib
import socket
import sys
import tempfile

spec = importlib.util.spec_from_file_location("agent_secret_broker", sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

sock_path = pathlib.Path(tempfile.mkdtemp()) / "proxy-test.sock"
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(str(sock_path))
server.listen(1)


class Args:
    socket = str(sock_path)
    consumer = None
    sub_socket = None


class FailingSelector:
    def register(self, fileobj, events, data=None):
        pass

    def unregister(self, fileobj):
        pass

    def get_map(self):
        return {"placeholder": True}

    def select(self, timeout=None):
        raise OSError("simulated failure")

    def close(self):
        pass


module.selectors.DefaultSelector = lambda: FailingSelector()

result = module.run_proxy(Args())
assert result == 1, result
server.close()
PY
    assert_success
}

@test "proxy drains an in-flight response after standard input closes" {
    run proxy_call '{"jsonrpc":"2.0","id":30,"method":"ping"}'
    assert_success
    [[ "$output" == '{"id":30,"jsonrpc":"2.0","result":{"delayed":true}}' ]]
}

@test "unknown tool is denied without forwarding or starting upstream" {
    run proxy_call '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hidden.item","arguments":{}}}'
    assert_success
    [[ "$output" == '{"error":{"code":-32602,"message":"tool denied"},"id":4,"jsonrpc":"2.0"}' ]]
    [[ ! -e "$STARTED" ]]
}

@test "write returns pending, rejects mismatch, approves once, and rejects replay" {
    request='{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"write.item","arguments":{}}}'
    run proxy_call "$request"
    assert_success
    [[ "$output" == *'"code":-32001'* ]]
    nonce="$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.load(sys.stdin)["error"]["data"]["nonce"])')"

    run "$CTL" pending --socket "$CONTROL"
    assert_success
    [[ "$output" == *"$nonce"* ]]
    [[ "$output" != *'sentinel-credential-value'* ]]

    run "$CTL" approve --socket "$CONTROL" --nonce "$nonce" --approval wrong
    assert_failure
    [[ "$output" == *'"code":"mismatch"'* ]]

    run "$CTL" approve --socket "$CONTROL" --nonce "$nonce"
    assert_success
    [[ "$output" == "{\"action\":\"approve\",\"nonce\":\"$nonce\",\"ok\":true}" ]]
    run proxy_call "$request"
    assert_success
    [[ "$output" == *'"code":-32001'* ]]
    [[ ! -e "$STARTED" ]]

    run proxy_call "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"write.item\",\"arguments\":{},\"approval_nonce\":\"$nonce\"}}"
    assert_success
    [[ "$output" == *'"text":"write-ok"'* ]]
    [[ "$output" != *'sentinel-credential-value'* ]]
    run proxy_call "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"write.item\",\"arguments\":{},\"approval_nonce\":\"$nonce\"}}"
    assert_success
    [[ "$output" == *'"code":-32003'* ]]
    [[ "$output" == *'"message":"approval replay"'* ]]

    run "$CTL" approve --socket "$CONTROL" --nonce "$nonce"
    assert_failure
    [[ "$output" == *'"code":"replay"'* ]]
}

@test "control approval from a different UID is denied" {
    command -v runuser >/dev/null 2>&1 || skip "runuser is required"
    id nobody >/dev/null 2>&1 || skip "nobody user is required"
    ((EUID == 0)) || skip "different-UID test requires root"
    run proxy_call '{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"write.item","arguments":{}}}'
    assert_success
    nonce="$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.load(sys.stdin)["error"]["data"]["nonce"])')"
    run runuser -u nobody -- "$CTL" approve --socket "$CONTROL" --nonce "$nonce"
    assert_failure
    [[ "$output" == *'control request failed'* ]]

    run "$CTL" pending --socket "$CONTROL"
    assert_success
    [[ "$output" == *"$nonce"* ]]
}

@test "approval succeeds within TTL and is rejected once the TTL elapses" {
    local ttl_socket="$TEST_ROOT/ttl-request.sock"
    local ttl_control="$TEST_ROOT/ttl-control.sock"
    AGENT_SECRET_BROKER_APPROVAL_TTL=5 "$BROKER" --policy "$POLICY" --socket "$ttl_socket" --control-socket "$ttl_control" >"$TEST_ROOT/ttl-broker.log" 2>&1 &
    local ttl_pid=$!
    for _ in {1..50}; do
        [[ -S "$ttl_socket" && -S "$ttl_control" ]] && break
        sleep 0.02
    done

    run bash -c "printf '%s\n' \"\$1\" | '$PROXY' --socket '$ttl_socket'" _ '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"write.item","arguments":{}}}'
    assert_success
    within_nonce="$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.load(sys.stdin)["error"]["data"]["nonce"])')"
    run "$CTL" approve --socket "$ttl_control" --nonce "$within_nonce"
    assert_success
    [[ "$output" == "{\"action\":\"approve\",\"nonce\":\"$within_nonce\",\"ok\":true}" ]]

    run bash -c "printf '%s\n' \"\$1\" | '$PROXY' --socket '$ttl_socket'" _ '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"write.item","arguments":{"expiry":true}}}'
    assert_success
    expiring_nonce="$(printf '%s' "$output" | python3 -c 'import json,sys; print(json.load(sys.stdin)["error"]["data"]["nonce"])')"
    [[ -n "$expiring_nonce" ]]
    # Leave the request pending and let the 5s TTL elapse. The first approve
    # after expiry deterministically reports "expired": cleanup marks the
    # still-pending item expired within that same call, so there is no
    # transient window to race and no bounded poll loop to exhaust under load.
    sleep 6
    run "$CTL" approve --socket "$ttl_control" --nonce "$expiring_nonce"
    assert_failure
    if [[ "$output" != *'"code":"expired"'* ]]; then
        echo "Expected expired approval, got: $output" >&2
        cat "$TEST_ROOT/ttl-broker.log" >&2
        return 1
    fi

    kill "$ttl_pid" 2>/dev/null || true
    wait "$ttl_pid" 2>/dev/null || true
}

@test "socket mode is narrowed before ownership leaves the broker" {
    run "$PYTHON" - \
        "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" \
        "$TEST_ROOT/ordering.sock" <<'PY'
import importlib.util
import os
import pathlib
import sys

module_path, socket_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("broker_under_test", module_path)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

# The systemd unit grants CAP_CHOWN/CAP_SETGID/CAP_SETUID only. Without
# CAP_FOWNER the kernel requires the caller to still own a file to chmod it,
# so handing the socket to another uid first makes the chmod fail with EPERM.
# Model exactly that: pretend to run as root and refuse a chmod issued after
# ownership has already moved away.
real_chmod = os.chmod
owner = {"uid": 0}

def guarded_chmod(path, mode):
    if owner["uid"] != 0:
        raise PermissionError(1, "Operation not permitted")
    real_chmod(path, mode)

def recording_chown(path, uid, gid):
    owner["uid"] = uid

os.chmod = guarded_chmod
os.chown = recording_chown
os.geteuid = lambda: 0

listener = module.Broker._bind(pathlib.Path(socket_path), 12345)
listener.close()
assert owner["uid"] == 12345, "ownership was never transferred"
print("bound")
PY
    assert_success
    [[ "$output" == *bound* ]]
}

@test "generated nonces are CLI-safe (never begin with a dash)" {
    run "$PYTHON" - "$REAL_DOTFILES_DIR/scripts/agent-secret-broker.py" <<'PY'
import importlib.util
import secrets
import sys

module_path = sys.argv[1]
spec = importlib.util.spec_from_file_location("broker_under_test", module_path)
module = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = module
spec.loader.exec_module(module)

# A nonce that begins with "-" is read by argparse as a flag, so
# `agent-secretctl approve --nonce -Xyz` fails with "expected one argument".
# Deterministic guard: force the generator to emit a dash-leading token first
# and confirm _new_nonce re-rolls past it.
seq = iter(["-dash-leading-should-skip", "Safe_nonce_value"])
real = secrets.token_urlsafe
secrets.token_urlsafe = lambda n: next(seq)
try:
    got = module._new_nonce()
finally:
    secrets.token_urlsafe = real
assert got == "Safe_nonce_value", got

# Statistical guard on the real os.urandom path: no live draw may begin with
# "-". Unfixed, ~1/64 of draws do, so 5000 samples catch it with near
# certainty.
for _ in range(5000):
    assert not module._new_nonce().startswith("-")
print("cli-safe")
PY
    assert_success
    [[ "$output" == *cli-safe* ]]
}

@test "approve accepts a nonce that begins with a dash (CLI hardening)" {
    # A pre-fix broker could still hold a pending nonce that begins with "-".
    # Before the hardening argparse aborts with exit 2 and "expected one
    # argument"; after it, parsing succeeds and only the socket connection to a
    # nonexistent path fails (exit 1).
    run "$CTL" approve --socket "$TEST_ROOT/no-such.sock" --nonce "-Ab3xyz_dashlead"
    [[ "$status" -eq 1 ]]
    [[ "$output" != *"expected one argument"* ]]

    # A genuinely missing nonce value must still error, not swallow --consumer.
    run "$CTL" approve --socket "$TEST_ROOT/no-such.sock" --nonce --consumer fixture
    [[ "$output" == *"expected one argument"* ]]
}

# wait_exit <pid> — succeed once <pid> exits, fail if it is still alive after 5 s.
wait_exit() {
    local _
    for _ in {1..100}; do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.05
    done
    return 1
}

@test "a second broker refuses a socket that a live broker still serves" {
    "$BROKER" --policy "$POLICY" --socket "$SOCKET" --control-socket "$TEST_ROOT/second-control.sock" \
        >"$TEST_ROOT/second.log" 2>&1 &
    local second=$! rc=0
    if ! wait_exit "$second"; then
        kill "$second" 2>/dev/null || true
        echo "second broker kept running and took over the live socket" >&2
        return 1
    fi
    wait "$second" || rc=$?
    [[ "$rc" -eq 2 ]]
    grep -q "already served" "$TEST_ROOT/second.log"
    [[ ! -e "$TEST_ROOT/second-control.sock" ]]

    run proxy_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    assert_success
    [[ "$output" == *'"protocolVersion":"2025-06-18"'* ]]
}

@test "a broker replaces a stale socket left by a killed predecessor" {
    kill -KILL "$BROKER_PID"
    wait "$BROKER_PID" 2>/dev/null || true
    [[ -S "$SOCKET" && -S "$CONTROL" ]]

    "$BROKER" --policy "$POLICY" --socket "$SOCKET" --control-socket "$CONTROL" >"$TEST_ROOT/next.log" 2>&1 &
    export BROKER_PID=$!
    # The stale socket files already exist, so wait until the new broker answers.
    local _
    for _ in {1..100}; do
        run proxy_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
        [[ "$status" -eq 0 && "$output" == *protocolVersion* ]] && break
        sleep 0.05
    done
    assert_success
    [[ "$output" == *'"protocolVersion":"2025-06-18"'* ]]
}

@test "SIGTERM stops the broker, removes both sockets, and still dies by the signal" {
    local rc=0
    kill -TERM "$BROKER_PID"
    wait_exit "$BROKER_PID"
    wait "$BROKER_PID" || rc=$?
    unset BROKER_PID
    [[ ! -e "$SOCKET" && ! -e "$CONTROL" ]]
    # launchd restarts a KeepAlive job only after an unsuccessful exit. A
    # broker that exits 0 on SIGTERM stays down until the next reboot.
    [[ "$rc" -eq 143 ]]
    # A client can no longer reach the stopped broker.
    run proxy_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    assert_failure
    [[ "$output" != *protocolVersion* ]]
}

@test "SIGTERM sent as soon as both sockets appear still removes them" {
    # Setup, launchd, and systemd treat the sockets as the ready signal. A
    # SIGTERM that arrives before the handler is set must not leak them.
    # A plain bash child spins on the sockets: the bats DEBUG trap is too slow
    # to hit the start-up window.
    run bash -c 'for i in {1..20}; do
            s="$3/early$i.sock" c="$3/early$i-control.sock" rc=0
            "$0" --policy "$1" --socket "$s" --control-socket "$c" >"$2" 2>&1 &
            pid=$!
            until [[ -S "$s" && -S "$c" ]]; do
                kill -0 "$pid" 2>/dev/null || { cat "$2"; exit 2; }
            done
            kill -TERM "$pid"
            wait "$pid" || rc=$?
            [[ "$rc" -eq 143 ]] || { echo "run $i: exit $rc"; exit 1; }
            [[ ! -e "$s" && ! -e "$c" ]] || { echo "run $i: sockets leaked"; exit 1; }
        done' "$BROKER" "$POLICY" "$TEST_ROOT/early.log" "$TEST_ROOT"
    assert_success
}

@test "the upstream MCP server starts with SIGTERM unblocked" {
    # The broker blocks SIGTERM while it binds its sockets. The mask survives
    # fork and exec, so a leaked block makes the upstream ignore terminate().
    run proxy_call '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    assert_success
    [[ "$(<"$STARTED.mask")" == clear ]]
}

@test "a broker exits when the process that started it exits" {
    local orphan_socket="$TEST_ROOT/orphan.sock" orphan_control="$TEST_ROOT/orphan-control.sock"
    # The parent shell backgrounds the broker, waits for its socket, then
    # exits: the same shape as an aborted test run or a closed agent session.
    bash -c '"$0" --policy "$1" --socket "$2" --control-socket "$3" >/dev/null 2>&1 &
        echo $! > "$4"
        for _ in {1..100}; do [[ -S "$2" ]] && exit 0; sleep 0.02; done
        exit 1' "$BROKER" "$POLICY" "$orphan_socket" "$orphan_control" "$TEST_ROOT/orphan.pid"
    local orphan
    orphan=$(<"$TEST_ROOT/orphan.pid")
    if ! wait_exit "$orphan"; then
        kill "$orphan" 2>/dev/null || true
        echo "orphaned broker $orphan kept running after its parent exited" >&2
        return 1
    fi
    [[ ! -e "$orphan_socket" && ! -e "$orphan_control" ]]
    run "$PROXY" --socket "$orphan_socket" <<< '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}'
    assert_failure
    [[ "$output" != *protocolVersion* ]]
}
