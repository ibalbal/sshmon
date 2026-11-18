#!/usr/bin/env python3
"""Read-only Linux metrics for Server Monitor Watch. Python 3.10+, standard library only."""
import argparse
from collections import deque
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import threading
import time
import uuid


def read_cpu(root=Path('/proc')):
    values = [int(value) for value in (root / 'stat').read_text().splitlines()[0].split()[1:9]]
    if len(values) < 4:
        raise ValueError('CPU counters unavailable')
    return sum(values), values[3] + (values[4] if len(values) > 4 else 0)


def cpu_percent(previous, current):
    if previous is None:
        return None
    total, idle = current[0] - previous[0], current[1] - previous[1]
    if total <= 0 or idle < 0 or idle > total:
        return None
    return 100 * (total - idle) / total


def read_memory(root=Path('/proc')):
    fields = {}
    for line in (root / 'meminfo').read_text().splitlines():
        key, value = line.split(':', 1)
        fields[key] = int(value.split()[0])
    total, available = fields.get('MemTotal', 0), fields.get('MemAvailable')
    if total <= 0 or available is None or not 0 <= available <= total:
        return None
    return 100 * (total - available) / total


def read_network(interface=None, root=Path('/proc')):
    counters = {}
    for line in (root / 'net/dev').read_text().splitlines()[2:]:
        name, values = line.split(':', 1)
        values = values.split()
        if len(values) >= 9:
            counters[name.strip()] = (int(values[0]), int(values[8]))
    if not interface:
        try:
            for line in (root / 'net/route').read_text().splitlines()[1:]:
                fields = line.split()
                if len(fields) >= 4 and fields[1] == '00000000' and int(fields[3], 16) & 1:
                    interface = fields[0]
                    break
        except OSError:
            pass
    if not interface:
        interface = next((name for name in sorted(counters) if not name.startswith(('lo', 'veth', 'docker', 'br-', 'virbr'))), None)
    if interface not in counters:
        return None
    return interface, counters[interface]


def network_rates(previous, current, elapsed):
    if previous is None or current is None or previous[0] != current[0] or elapsed <= 0:
        return None, None
    changes = [current[1][i] - previous[1][i] for i in range(2)]
    return tuple(change / elapsed if change >= 0 else None for change in changes)


def read_temperature(root=Path('/sys/class/thermal')):
    # Only recognizable CPU/package sensors; never guess from a random thermal zone.
    for zone in sorted(root.glob('thermal_zone*')):
        try:
            kind = (zone / 'type').read_text().strip().lower()
            if not any(name in kind for name in ('x86_pkg', 'cpu', 'soc_thermal')):
                continue
            value = float((zone / 'temp').read_text()) / 1000
            if math.isfinite(value) and -100 <= value <= 250:
                return value
        except (OSError, ValueError):
            pass
    return None


def optional(function, *args):
    try:
        return function(*args)
    except (OSError, ValueError, IndexError, KeyError):
        return None


class Collector:
    def __init__(self, name, disk_path='/', interface=None):
        machine = optional(Path('/etc/machine-id').read_text) or socket.gethostname()
        self.host_id = str(uuid.uuid5(uuid.NAMESPACE_DNS, 'server-monitor:' + machine.strip()))
        self.name = ''.join(char for char in name if char.isprintable())[:128] or 'Linux'
        self.disk_path, self.interface = disk_path, interface
        self.previous_cpu = self.previous_network = self.previous_time = None
        self.cpu_history, self.memory_history = deque(maxlen=31), deque(maxlen=31)
        self.lock = threading.Lock()
        self.snapshot = None

    def sample(self):
        now, clock = time.time() * 1000, time.monotonic()
        current_cpu = optional(read_cpu)
        cpu = cpu_percent(self.previous_cpu, current_cpu) if current_cpu is not None else None
        memory = optional(read_memory)
        network = optional(read_network, self.interface)
        rx, tx = network_rates(self.previous_network, network, clock - self.previous_time) if self.previous_time is not None else (None, None)
        disk = optional(shutil.disk_usage, self.disk_path)
        capacity = 100 * disk.used / disk.total if disk and disk.total else None
        # Kernel state can be partially unavailable. Missing metrics stay null.
        self.cpu_history.append({'sampledAt': now, 'value': cpu})
        self.memory_history.append({'sampledAt': now, 'value': memory})
        value = {'schemaVersion': 1, 'hostID': self.host_id, 'name': self.name,
                 'status': 'connected' if current_cpu is not None or memory is not None else 'error',
                 'sampledAt': now, 'cpuPercent': cpu, 'memoryPercent': memory,
                 'temperatureCelsius': optional(read_temperature), 'receiveBytesPerSecond': rx,
                 'sendBytesPerSecond': tx, 'diskPercent': capacity,
                 'cpuHistory': list(self.cpu_history), 'memoryHistory': list(self.memory_history)}
        with self.lock:
            self.snapshot = value
        self.previous_cpu, self.previous_network, self.previous_time = current_cpu, network, clock

    def encoded(self):
        with self.lock:
            hosts = [self.snapshot] if self.snapshot else []
            return json.dumps({'schemaVersion': 1, 'generatedAt': time.time() * 1000, 'hosts': hosts},
                              ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode()

    def run(self, stopped):
        while not stopped.is_set():
            self.sample()
            stopped.wait(2)


class AgentServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    def __init__(self, address, collector, token):
        self.collector, self.token = collector, token
        self.slots = threading.BoundedSemaphore(16)
        super().__init__(address, AgentHandler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(5)
        if getattr(self, 'tls_context', None):
            # Handshake occurs on the bounded worker, not the accept loop.
            connection = self.tls_context.wrap_socket(connection, server_side=True, do_handshake_on_connect=False)
        return connection, address

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()


class AgentHandler(BaseHTTPRequestHandler):
    server_version = 'ServerMonitor'
    sys_version = ''
    def log_message(self, *_args):
        pass  # Do not log URLs, headers, tokens or host details.

    def do_GET(self):
        if self.path != '/v1/snapshots':
            self.respond(404)
            return
        authorizations = self.headers.get_all('Authorization') or []
        expected = ('Bearer ' + self.server.token).encode()
        if len(authorizations) != 1 or not hmac.compare_digest(authorizations[0].encode(), expected):
            self.respond(401)
            return
        self.respond(200, self.server.collector.encoded())

    def do_POST(self):
        self.respond(405)

    def respond(self, status, body=b''):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(body)
        self.close_connection = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bind', default='127.0.0.1')
    parser.add_argument('--port', type=int, default=18766)
    parser.add_argument('--name', default=socket.gethostname())
    parser.add_argument('--interface', help='One network interface; defaults to the default-route interface')
    parser.add_argument('--disk-path', default='/')
    parser.add_argument('--token-file', type=Path, required=True)
    parser.add_argument('--init-token', action='store_true', help='Create a new private token file and exit')
    parser.add_argument('--cert', type=Path, help='PEM certificate chain trusted by Apple Watch')
    parser.add_argument('--key', type=Path, help='PEM private key')
    args = parser.parse_args()
    if args.init_token:
        fd = os.open(args.token_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, 'w') as output:
            output.write(secrets.token_hex(24) + '\n')
        print('Created private token file. Token is not printed.')
        return
    if bool(args.cert) != bool(args.key):
        parser.error('--cert and --key must be supplied together')
    if args.bind not in ('127.0.0.1', 'localhost') and not args.cert:
        parser.error('Non-loopback binding requires --cert and --key; use a local HTTPS reverse proxy otherwise')
    if args.token_file.is_symlink() or args.token_file.stat().st_mode & 0o077:
        parser.error('Token file must not be a symlink and must have mode 0600')
    token = args.token_file.read_text().strip()
    if not 32 <= len(token) <= 128 or not all(33 <= ord(char) <= 126 for char in token):
        parser.error('Invalid token file')
    collector = Collector(args.name, args.disk_path, args.interface)
    collector.sample()
    server = AgentServer((args.bind, args.port), collector, token)
    if args.cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(args.cert, args.key)
        server.tls_context = context
    stopped = threading.Event()
    worker = threading.Thread(target=collector.run, args=(stopped,), daemon=True)
    worker.start()
    print('Server Monitor read-only collector started.')
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        stopped.set()
        server.server_close()
        worker.join(timeout=3)


if __name__ == '__main__':
    main()
