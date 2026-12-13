#!/usr/bin/env bash
# Common inputs for conn-*.sh:
#   AIRTTY_E2E_CONTROL_SOCKET   netd's Unix socket path or Windows loopback endpoint.
#   AIRTTY_E2E_CONTROL_TOKEN    Windows loopback control token (or set
#                               AIRTTY_E2E_CONTROL_TOKEN_FILE to its file path).
#   AIRTTY_E2E_PORT             SSH destination port, default 22.
#   AIRTTY_E2E_AUTH_METHOD      automatic (default), password, privateKey, or agent.
#   AIRTTY_E2E_IDENTITY_FILE    identity file path on the netd host.
#   AIRTTY_E2E_IDENTITY_AGENT   SSH agent socket path on the netd host.
#   AIRTTY_E2E_PASSWORD         optional SSH password.
#   AIRTTY_E2E_SSH_CONFIG_ALIAS optional ssh_config alias on the netd host.
#   AIRTTY_E2E_PEER_SHELL      posix (default) or powershell for a native Mesh PTY.
# AIRTTY_DEBUG_RELAY_ONLY=1 is read at netd startup. Setting it on the test
# script alone cannot change an existing daemon's Mesh routes.
# Host keys for the destination and any jumps must already be trusted by netd.
# The scripts run noninteractively and require Python 3.

conn_run() {
    local scenario=$1 name lib_dir
    shift
    for name in AIRTTY_E2E_CONTROL_SOCKET "$@"; do
        if [[ -z ${!name:-} ]]; then
            printf 'SKIP: missing %s\n' "$name"
            exit 77
        fi
    done
    if ! command -v python3 >/dev/null 2>&1; then
        printf 'FAIL: python3 is required\n'
        exit 1
    fi
    lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || {
        printf 'FAIL: cannot locate conn.sh directory\n'
        exit 1
    }

    # Read the HTTP upgrade and binary stream from a single buffered socket.
    # The shell never handles binary payloads or secrets in command arguments.
    exec python3 - "$scenario" "$lib_dir" <<'PY'
import contextlib
import difflib
import http.client
import ipaddress
import json
import os
import re
import shutil
import socket
import stat
import struct
import subprocess
import sys
import time
import urllib.parse
import uuid


CONTROL_HELLO_PATH = "/v1/conn/hello"
PROTOCOL_VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+(?:\.[0-9]+)?$")


class MissingInput(Exception):
    pass


def required(name):
    value = os.environ.get(name, "").strip()
    if not value:
        raise MissingInput(f"missing {name}")
    return value


def is_protocol_version(value):
    return isinstance(value, str) and bool(PROTOCOL_VERSION_RE.fullmatch(value))


def discover_protocol_version(lib_dir):
    cli = shutil.which("airtty")
    if cli:
        proc = subprocess.run(
            [cli, "version", "--json"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=10,
            check=False,
        )
        if proc.returncode != 0:
            raise RuntimeError(f"airtty version --json exited with status {proc.returncode}")
        payload = json.loads(proc.stdout)
        data = payload.get("data") if isinstance(payload, dict) else None
        version = (data.get("protocolVersion") if isinstance(data, dict) else None) or (
            payload.get("protocolVersion") if isinstance(payload, dict) else None
        )
        if not is_protocol_version(version):
            raise RuntimeError("airtty version --json returned invalid protocolVersion")
        return version

    if lib_dir:
        proto_file = os.path.abspath(
            os.path.join(lib_dir, "..", "..", "..", "mesh", "proto", "control_protocol.go")
        )
        if os.path.isfile(proto_file):
            with open(proto_file, encoding="utf-8") as file:
                match = re.search(r'\bControlProtocolVersion\s*=\s*"([^"]+)"', file.read())
            if not match or not is_protocol_version(match.group(1)):
                raise RuntimeError("mesh/proto/control_protocol.go has invalid ControlProtocolVersion")
            return match.group(1)

    return None


def validate_hello(response, hello):
    if not isinstance(hello, dict):
        raise RuntimeError(f"{CONTROL_HELLO_PATH} returned invalid JSON object")
    protocol = hello.get("protocol")
    if not isinstance(protocol, dict):
        raise RuntimeError(f"{CONTROL_HELLO_PATH} missing protocol object")
    remote_version = protocol.get("protocolVersion")
    remote_min = protocol.get("minProtocolVersion")
    if not is_protocol_version(remote_version) or not is_protocol_version(remote_min):
        raise RuntimeError(f"{CONTROL_HELLO_PATH} returned invalid protocol version")
    capabilities = protocol.get("capabilities")
    if (
        not isinstance(capabilities, list)
        or not all(isinstance(cap, str) for cap in capabilities)
        or "pty.hosted" not in capabilities
    ):
        raise RuntimeError(f"{CONTROL_HELLO_PATH} missing required capabilities (upgradeRequired)")
    instance_id = hello.get("instanceId")
    instance_header = response.getheader("AirTTY-Instance", "").strip()
    if not isinstance(instance_id, str) or not instance_id or instance_header != instance_id:
        raise RuntimeError(f"{CONTROL_HELLO_PATH} returned invalid AirTTY-Instance")
    return remote_version, instance_id


class Control:
    def __init__(self, lib_dir=""):
        endpoint = os.environ["AIRTTY_E2E_CONTROL_SOCKET"]
        self.lib_dir = lib_dir
        self.address = endpoint
        self.token = ""
        self.tcp = False
        self.protocol_version = ""
        self.instance_id = ""
        if os.path.isfile(endpoint):
            with open(endpoint, encoding="utf-8") as file:
                endpoint = file.read(1024).strip()
            if not endpoint.startswith("tcp://"):
                raise ValueError("control endpoint file does not contain a tcp:// address")
        if endpoint.startswith(("tcp://", "127.0.0.1:", "[::1]:")):
            uri = endpoint if endpoint.startswith("tcp://") else f"tcp://{endpoint}"
            address = urllib.parse.urlsplit(uri)
            host = address.hostname
            if not (address.port and host and ipaddress.ip_address(host).is_loopback):
                raise ValueError("TCP control address must be numeric loopback with a port")
            self.address = (host, address.port)
            self.tcp = True
            self.token = os.environ.get("AIRTTY_E2E_CONTROL_TOKEN", "")
            if not self.token:
                with open(required("AIRTTY_E2E_CONTROL_TOKEN_FILE"), encoding="utf-8") as file:
                    self.token = file.read(1024).strip()
            if not re.fullmatch(r"[!-~]+", self.token):
                raise ValueError("invalid control token")
        elif not stat.S_ISSOCK(os.stat(self.address).st_mode):
            raise ValueError("control endpoint is not a Unix socket")

    @contextlib.contextmanager
    def _send(self, method, path, body=None, upgrade=False, protocol_version=None):
        if self.tcp:
            wire = socket.create_connection(self.address, timeout=45)
        else:
            wire = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        with wire:
            wire.settimeout(45)
            if not self.tcp:
                wire.connect(self.address)
            headers = [f"{method} {path} HTTP/1.1", "Host: localhost"]
            if protocol_version:
                headers.append(f"AirTTY-Protocol: {protocol_version}")
            headers.append("AirTTY-Client: cli/e2e")
            payload = b""
            if body is not None:
                payload = json.dumps(body).encode()
                headers.extend(("Content-Type: application/json", f"Content-Length: {len(payload)}"))
            if self.token:
                headers.append(f"X-SSHMon-Control-Token: {self.token}")
            if upgrade:
                headers.extend(("Connection: Upgrade", "Upgrade: sshmon-bridge"))
            else:
                headers.append("Connection: close")
            wire.sendall("\r\n".join(headers).encode() + b"\r\n\r\n" + payload)
            with http.client.HTTPResponse(wire, method=method) as response:
                response.begin()
                yield wire, response

    def _handshake(self):
        if self.protocol_version and self.instance_id:
            return
        version = discover_protocol_version(self.lib_dir)
        from_probe = version is None
        if from_probe:
            with self._send("GET", CONTROL_HELLO_PATH) as (_, response):
                if response.status == 200:
                    hello = json.loads(response.read(1024 * 1024))
                    self.protocol_version, self.instance_id = validate_hello(response, hello)
                    return
                if response.status == 412:
                    payload = json.loads(response.read(65536))
                    code = payload.get("code") if isinstance(payload, dict) else None
                    upgrade = payload.get("upgrade") if isinstance(payload, dict) else None
                    version = upgrade.get("requiredVersion") if isinstance(upgrade, dict) else None
                    if code != "upgradeRequired" or not is_protocol_version(version):
                        raise RuntimeError(
                            f"{CONTROL_HELLO_PATH} returned HTTP 412 without upgradeRequired version"
                        )
                else:
                    check_status(response, 200, CONTROL_HELLO_PATH)
        with self._send("GET", CONTROL_HELLO_PATH, protocol_version=version) as (_, response):
            check_status(response, 200, CONTROL_HELLO_PATH)
            hello = json.loads(response.read(1024 * 1024))
            remote_version, instance_id = validate_hello(response, hello)
            self.protocol_version = remote_version if from_probe else version
            self.instance_id = instance_id

    @contextlib.contextmanager
    def request(self, method, path, body=None, upgrade=False):
        self._handshake()
        with self._send(
            method,
            path,
            body=body,
            upgrade=upgrade,
            protocol_version=self.protocol_version,
        ) as (wire, response):
            instance = response.getheader("AirTTY-Instance", "").strip()
            if instance != self.instance_id:
                raise RuntimeError(f"{path.partition('?')[0]} returned mismatched AirTTY-Instance")
            yield wire, response

    def post(self, path, body=None, status=200):
        with self.request("POST", path, body) as (_, response):
            check_status(response, status, path)
            if status == 200:
                return json.loads(response.read(1024 * 1024))


def check_status(response, expected, path):
    if response.status == expected:
        return
    # Print only the API code. Plans echo target credentials.
    code = ""
    with contextlib.suppress(ValueError, AttributeError):
        supplied = json.loads(response.read(65536)).get("code", "")
        if isinstance(supplied, str) and re.fullmatch(r"[a-zA-Z][a-zA-Z0-9]+", supplied):
            code = f" ({supplied})"
    raise RuntimeError(f"{path.partition('?')[0]} returned HTTP {response.status}{code}")


def ssh_target(scenario):
    target = {
        "host": os.environ["AIRTTY_E2E_HOST"],
        "port": int(os.environ.get("AIRTTY_E2E_PORT", "22")),
        "username": os.environ["AIRTTY_E2E_USER"],
        "authMethod": os.environ.get("AIRTTY_E2E_AUTH_METHOD", "automatic"),
        "timeoutSeconds": 15,
        "bypassOverride": "on" if scenario == "bypass-tun" else "off",
    }
    for field, suffix in (
        ("privateKeyPath", "IDENTITY_FILE"),
        ("identityAgent", "IDENTITY_AGENT"),
        ("password", "PASSWORD"),
        ("sshConfigAlias", "SSH_CONFIG_ALIAS"),
    ):
        value = os.environ.get(f"AIRTTY_E2E_{suffix}")
        if value:
            target[field] = value
    return target


def jump_via(target):
    chain = json.loads(os.environ["AIRTTY_E2E_JUMP_CHAIN"])
    if not isinstance(chain, list) or not chain:
        raise ValueError("AIRTTY_E2E_JUMP_CHAIN must be a nonempty JSON array")
    via = []
    for hop in chain:
        if not isinstance(hop, dict) or not isinstance(hop.get("host"), str):
            raise ValueError("each jump must have a host")
        host = hop["host"].strip()
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        port = hop.get("port") or 22
        via.append(f"[{host}]:{port}" if ":" in host else f"{host}:{port}")
    target["jumpChain"] = chain
    return via


def scenario_target(scenario):
    if scenario in ("lan", "mesh-direct", "mesh-relay"):
        peer = os.environ["AIRTTY_E2E_PEER_NODE_ID"].strip()
        via = [peer]
        if scenario == "mesh-relay":
            via.insert(0, os.environ["AIRTTY_E2E_RELAY_VIA"].strip())
        route_kind = {"lan": "lan", "mesh-direct": "meshDirect", "mesh-relay": "meshRelay"}[scenario]
        target = {"peerNodeId": peer, "peerService": "peer", "timeoutSeconds": 15}
        return target, "pty", route_kind, "netd", via

    target = ssh_target(scenario)
    if scenario == "openssh":
        kind = os.environ.get("AIRTTY_E2E_OPENSSH_KIND", "direct")
        if kind not in ("direct", "lan", "jump"):
            raise ValueError("AIRTTY_E2E_OPENSSH_KIND must be direct, lan, or jump")
        via = []
        if kind == "jump":
            via = json.loads(required("AIRTTY_E2E_EXPECT_VIA"))
            if not isinstance(via, list) or not via or not all(isinstance(hop, str) and hop for hop in via):
                raise ValueError("AIRTTY_E2E_EXPECT_VIA must be a nonempty JSON array of hop strings")
        return target, "exec", kind, "openssh", via
    if scenario == "jump":
        return target, "exec", "jump", "sshcore", jump_via(target)
    return target, "exec", "direct", "sshcore", []


def check_route(route, kind, engine, via, interface):
    if not isinstance(route, dict):
        raise ValueError("route frame must contain a RouteInfo object")
    print(json.dumps(route, separators=(",", ":")), flush=True)
    if route.get("kind") != kind or route.get("engine") != engine or route.get("via", []) != via:
        raise RuntimeError(f"expected RouteInfo kind={kind}, engine={engine}, via={json.dumps(via)}")
    if interface and (route.get("bypassTUN") is not True or route.get("interface") != interface):
        raise RuntimeError(f"expected RouteInfo bypassTUN=true and interface={interface}")


def read_frame(reader):
    header = reader.read(5)
    if len(header) != 5:
        raise RuntimeError("stream closed before the expected frame")
    kind, size = struct.unpack("!BI", header)
    if size > 1024 * 1024:
        raise RuntimeError("stream frame exceeds 1 MiB")
    data = reader.read(size)
    if len(data) != size:
        raise RuntimeError("truncated stream frame")
    return kind, data


def stream_output(wire, reader, stream, nonce, route_expectation):
    pty = stream == "pty"
    if pty:
        kind, data = read_frame(reader)
        if kind != 8 or json.loads(data).get("type") != "session":
            raise RuntimeError("expected initial PTY session control frame")
    kind, data = read_frame(reader)
    route = json.loads(data)
    if pty:
        if kind != 8 or route.get("type") != "route":
            raise RuntimeError("expected initial PTY route control frame")
        route = route["route"]
    elif kind != 4:
        raise RuntimeError("expected first exec frame to carry RouteInfo")
    check_route(route, *route_expectation)
    if pty:
        # Split the marker so the terminal's echo of the input cannot pass.
        shell = os.environ.get("AIRTTY_E2E_PEER_SHELL", "posix")
        if shell == "posix":
            command = f"printf '\\n%s%s\\n' 'airtty-e2e-' '{nonce}'; exit\n"
        elif shell == "powershell":
            command = f"Write-Output ''; Write-Output ('airtty-e2e-' + '{nonce}'); exit 0\r\n"
        else:
            raise ValueError("AIRTTY_E2E_PEER_SHELL must be posix or powershell")
        data = command.encode()
        wire.sendall(struct.pack("!BI", 1, len(data)) + data)
    deadline = time.monotonic() + 45
    output = bytearray()
    while time.monotonic() < deadline:
        wire.settimeout(max(0.001, deadline - time.monotonic()))
        kind, data = read_frame(reader)
        if kind == 3:
            status = json.loads(data)
            if status.get("exitCode") != 0 or status.get("error"):
                raise RuntimeError(f"remote command failed (exitCode={status.get('exitCode')})")
            return output
        if kind == 1:
            output.extend(data)
            if len(output) > 4 * 1024 * 1024:
                raise RuntimeError("command stdout exceeds 4 MiB")
        elif pty and kind == 5:
            wire.sendall(struct.pack("!BI", 6, 0))
    raise RuntimeError("timed out waiting for the command exit frame")


def run_connection(control, target, stream, route_expectation):
    base = "/v1/conn"
    plan = control.post(base + "/plan", target)
    if not plan.get("candidates"):
        raise RuntimeError("plan returned no candidates")
    if route_expectation[1] == "openssh":
        reason = plan.get("reason", "")
        if plan["candidates"][0].get("engine") != "openssh" or "openssh fallback:" not in reason:
            raise RuntimeError("plan did not select OpenSSH with a fallback reason")
        print(f"Plan reason: {reason}", flush=True)

    nonce = uuid.uuid4().hex
    marker = f"airtty-e2e-{nonce}"
    request = {"target": target, "kind": stream, "interactive": False}
    if stream == "pty":
        request["pty"] = {"cols": 120, "rows": 24, "term": "xterm"}
    else:
        request["exec"] = {"command": f"echo {marker}", "timeoutSeconds": 30}
    ticket = control.post(base + "/ticket", request)
    session = urllib.parse.quote(ticket["sessionId"], safe="")
    token = urllib.parse.quote(ticket["ticket"], safe="")
    path = f"{base}/stream/{stream}?ticket={token}"
    try:
        with control.request("GET", path, upgrade=True) as (wire, response):
            check_status(response, 101, path)
            if response.getheader("Upgrade", "").lower() != "sshmon-bridge":
                raise RuntimeError("missing sshmon-bridge upgrade response")
            output = stream_output(wire, response.fp, stream, nonce, route_expectation)
        if marker.encode() not in output.splitlines():
            raise RuntimeError("remote stdout did not contain the exact command marker line")
    except Exception:
        # Only this script's fresh ticket is closed on a failed exchange.
        with contextlib.suppress(Exception):
            control.post(f"{base}/sessions/{session}/close")
        raise
    print(marker, flush=True)


def route_table():
    windows = os.name == "nt" or sys.platform in ("msys", "cygwin")
    command = ["route", "print"] if windows else ["netstat", "-rn"]
    return subprocess.check_output(command, stderr=subprocess.STDOUT, timeout=10)


def print_route_table(label, table):
    print(f"Routing table {label}:", flush=True)
    print(table.decode(errors="replace").rstrip("\r\n"), flush=True)


def main():
    scenario = sys.argv[1]
    lib_dir = sys.argv[2] if len(sys.argv) > 2 else ""
    target, stream, kind, engine, via = scenario_target(scenario)
    interface = required("AIRTTY_E2E_INTERFACE") if scenario == "bypass-tun" else ""
    control = Control(lib_dir)
    if not interface:
        run_connection(control, target, stream, (kind, engine, via, interface))
        return
    before = route_table()
    print_route_table("before", before)
    try:
        run_connection(control, target, stream, (kind, engine, via, interface))
    finally:
        after = route_table()
        print_route_table("after", after)
        if before != after:
            print("".join(difflib.unified_diff(
                before.decode(errors="replace").splitlines(keepends=True),
                after.decode(errors="replace").splitlines(keepends=True),
                fromfile="before", tofile="after",
            )), end="", flush=True)
            raise RuntimeError("routing table changed")
        print("Route tables match", flush=True)


try:
    main()
except MissingInput as error:
    print(f"SKIP: {error}")
    sys.exit(77)
except (OSError, ValueError, AttributeError, KeyError, TypeError, RuntimeError,
        http.client.HTTPException, subprocess.SubprocessError) as error:
    reason = " ".join(str(error).splitlines())
    print(f"FAIL: {reason}")
    sys.exit(1)
print("PASS")
PY
}
