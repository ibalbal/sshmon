"""One-shot e2e SSH declarations and request-scoped password provider."""

import contextlib
import socket
import threading
import urllib.parse
import json
import os
import uuid


def ssh_target(scenario):
    target = {
        "serverId": str(uuid.uuid4()),
        "credentialRevision": str(uuid.uuid4()),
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
    hops = []
    seen = set()
    for hop in chain:
        if not isinstance(hop, dict) or not isinstance(hop.get("host"), str):
            raise ValueError("each jump must have a host")
        if set(hop) - {"host", "port", "username", "authMethod", "privateKeyPath", "identityAgent", "password", "id"}:
            raise ValueError("unsupported jump field")
        hop_id = hop.get("id", str(uuid.uuid4()))
        if not isinstance(hop_id, str) or not hop_id.strip() or hop_id in seen:
            raise ValueError("each jump must have a unique, non-empty id")
        seen.add(hop_id)
        declaration = {key: value for key, value in hop.items() if key != "password"}
        declaration.update(id=hop_id, credentialRevision=str(uuid.uuid4()))
        hops.append(declaration)
        host = hop["host"].strip()
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        port = hop.get("port") or 22
        via.append(f"[{host}]:{port}" if ":" in host else f"{host}:{port}")
    target["jumpChain"] = hops
    return via


def credential_reply(request, prompt):
    target = request["target"]
    if (prompt.get("serverId") != target["serverId"]
            or request["requestId"] not in prompt.get("requestIds", [])):
        return {"result": "stale"}
    endpoint = prompt["endpoint"]
    hops = target.get("jumpChain", [])
    index = endpoint["index"]
    if endpoint["role"] == "target" and index == len(hops):
        record = target
        record_id = target["serverId"]
    elif endpoint["role"] == "transit" and 0 <= index < len(hops):
        record = hops[index]
        record_id = record["id"]
    else:
        return {"result": "stale"}
    if (endpoint["recordId"] != record_id
            or prompt["credentialRevision"] != record["credentialRevision"]):
        return {"result": "stale"}
    if prompt["need"] != ["password"]:
        return {"result": "missing"}
    if record is target:
        password = os.environ.get("AIRTTY_E2E_PASSWORD")
    else:
        password = json.loads(os.environ["AIRTTY_E2E_JUMP_CHAIN"])[index].get("password")
    return {"result": "available", "password": password} if password else {"result": "missing"}


@contextlib.contextmanager
def credential_provider(control, request):
    with control.request("GET", "/v1/conn/events?provider=1") as (wire, response):
        if response.status != 200:
            raise RuntimeError("credential provider registration failed")
        stopping = threading.Event()
        failed = threading.Event()

        def respond():
            try:
                event = b""
                for line in response:
                    if line.startswith(b"event:"):
                        event = line[6:].strip()
                    elif event == b"prompt" and line.startswith(b"data:"):
                        prompt = json.loads(line[5:])
                        if prompt.get("kind") == "credential":
                            path = "/v1/conn/prompts/" + urllib.parse.quote(prompt["promptId"], safe="")
                            control.post(path, credential_reply(request, prompt), status=204)
            except Exception:
                if not stopping.is_set():
                    failed.set()

        worker = threading.Thread(target=respond)
        worker.start()
        try:
            yield
        finally:
            stopping.set()
            with contextlib.suppress(OSError):
                wire.shutdown(socket.SHUT_RDWR)
            worker.join()
        if failed.is_set():
            raise RuntimeError("credential provider failed")
