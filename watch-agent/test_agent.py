import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import server_monitor_agent as agent


class CollectorTests(unittest.TestCase):
    def test_cpu_and_network_first_sample_reset_and_interface_change(self):
        self.assertIsNone(agent.cpu_percent(None, (100, 50)))
        self.assertEqual(agent.cpu_percent((100, 50), (200, 75)), 75)
        self.assertIsNone(agent.cpu_percent((100, 50), (90, 40)))
        self.assertEqual(agent.network_rates(None, ('eth0', (10, 20)), 2), (None, None))
        self.assertEqual(agent.network_rates(('eth0', (100, 20)), ('eth0', (300, 60)), 2), (100, 20))
        self.assertEqual(agent.network_rates(('eth0', (100, 20)), ('eth0', (30, 60)), 2), (None, 20))
        self.assertEqual(agent.network_rates(('eth0', (100, 20)), ('eth1', (300, 60)), 2), (None, None))

    def test_linux_proc_parsing_and_default_route_excludes_virtual_sum(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'net').mkdir()
            (root / 'stat').write_text('cpu  10 20 30 40 5 2 3 4 999 888\n')
            self.assertEqual(agent.read_cpu(root), (114, 45))  # guest counters are not counted twice
            (root / 'meminfo').write_text('MemTotal: 1000 kB\nMemAvailable: 250 kB\n')
            self.assertEqual(agent.read_memory(root), 75)
            (root / 'meminfo').write_text('MemTotal: 1000 kB\n')
            self.assertIsNone(agent.read_memory(root))
            (root / 'net/dev').write_text('header\nheader\nlo: 999 0 0 0 0 0 0 0 999\neth0: 100 0 0 0 0 0 0 0 200\ndocker0: 300 0 0 0 0 0 0 0 400\n')
            (root / 'net/route').write_text('Iface Destination Gateway Flags\neth0 00000000 00000000 0003\n')
            self.assertEqual(agent.read_network(root=root), ('eth0', (100, 200)))
            self.assertIsNone(agent.read_network('missing', root))

    def test_known_temperature_sensor_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            zone = root / 'thermal_zone0'
            zone.mkdir()
            (zone / 'type').write_text('unknown')
            (zone / 'temp').write_text('42000')
            self.assertIsNone(agent.read_temperature(root))
            (zone / 'type').write_text('x86_pkg_temp')
            self.assertEqual(agent.read_temperature(root), 42)

    def test_transport_payload_missing_metrics_bounded_history_and_no_credentials(self):
        collector = agent.Collector('production\n01')
        with patch.object(agent, 'read_cpu', return_value=(100, 50)), \
             patch.object(agent, 'read_memory', return_value=62), \
             patch.object(agent, 'read_network', return_value=None), \
             patch.object(agent, 'read_temperature', return_value=None), \
             patch.object(agent.shutil, 'disk_usage', side_effect=OSError):
            for _ in range(150):
                collector.sample()
        catalog = json.loads(collector.encoded())
        self.assertEqual(catalog['schemaVersion'], 1)
        host = catalog['hosts'][0]
        self.assertEqual(host['name'], 'production01')
        self.assertIsNone(host['cpuPercent'])
        self.assertIsNone(host['diskPercent'])
        self.assertIsNone(host['receiveBytesPerSecond'])
        self.assertEqual(host['memoryPercent'], 62)
        self.assertLessEqual(len(host['cpuHistory']), 31)
        self.assertNotIn('password', host)
        self.assertNotIn('token', host)
        self.assertNotIn('host', host)


class FakeSocket:
    def __init__(self, request):
        self.request, self.response = io.BytesIO(request), bytearray()
    def makefile(self, *_args):
        return self.request
    def sendall(self, data):
        self.response.extend(data)


class ProtocolTests(unittest.TestCase):
    def request(self, headers='', path='/v1/snapshots', method='GET'):
        connection = FakeSocket(f'{method} {path} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n\r\n'.encode())
        collector = SimpleNamespace(encoded=lambda: b'{"schemaVersion":1,"generatedAt":1000,"hosts":[]}')
        server = SimpleNamespace(token='a' * 48, collector=collector)
        agent.AgentHandler(connection, ('127.0.0.1', 1234), server)
        header, body = bytes(connection.response).split(b'\r\n\r\n', 1)
        return header, body

    def test_authenticated_payload_and_no_cache(self):
        header, body = self.request('Authorization: Bearer ' + 'a' * 48)
        self.assertIn(b'200 OK', header)
        self.assertIn(b'Cache-Control: no-store', header)
        self.assertEqual(json.loads(body)['hosts'], [])

    def test_missing_wrong_and_duplicate_authorization(self):
        for auth in ['', 'Authorization: Bearer wrong', 'Authorization: Bearer ' + 'a' * 48 + '\r\nAuthorization: Bearer ' + 'a' * 48]:
            header, body = self.request(auth)
            self.assertIn(b'401 Unauthorized', header)
            self.assertEqual(body, b'')

    def test_exact_path_and_read_only(self):
        self.assertIn(b'404 Not Found', self.request(path='/v1/snapshots?token=ignored')[0])
        self.assertIn(b'405 Method Not Allowed', self.request(method='POST')[0])


if __name__ == '__main__':
    unittest.main()
