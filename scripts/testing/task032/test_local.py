"""Guardie senza Docker, rete o configurazione TEST."""
import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import local
from bootstrap import loopback, verify_active
from types import SimpleNamespace
from plan import cases


class Tests(unittest.TestCase):
    def test_publication(self):
        instance = SimpleNamespace(network='network', nid='id', port=43210)
        for ip in ('0.0.0.0', '::', '', '192.0.2.1'):
            ports = {'5432/tcp': [{'HostIp': ip, 'HostPort': '43210'}]}
            with self.assertRaises(ValueError):
                verify_active(ports, instance.port)
            cfg = {'HostConfig': {'NetworkMode': 'network', 'PortBindings': ports}}
            loopback(cfg, instance)
            verify_active(ports, instance.port)
            ports['extra'] = ports['5432/tcp']
            with self.assertRaises(ValueError):
                verify_active(ports, instance.port)
            with self.assertRaises(ValueError):
                loopback(cfg, instance)

    def test_tap(self):
        positive = 'ok 1 - first\nok 2 - second\n1..2'
        self.assertEqual(cases(positive), 2)
        for bad in ('', '1..0', positive + '\n1..2', positive[:-1] + '3',
                    positive + '\nBail out!', positive.replace('ok 2', 'not ok 2'),
                    positive.replace('ok 1', 'ok 2'), 'ok 1\n', '1..1\nok 1',
                    'ok 1 - x # SKIP\n1..1', 'ok 1 # TODO\n1..1'):
            with self.subTest(bad=bad):
                self.assertEqual(cases(bad), 0)

    def test_external_target(self):
        for key in ('STOREFRONT_PAYMENT_ALLOW_REMOTE', 'STOREFRONT_PAYMENT_DB_URL',
                    'SUPABASE_DB_PASSWORD', 'DOCKER_HOST'):
            with patch.dict(os.environ, {key: 'invalid'}, clear=True), patch.object(local, 'docker') as d:
                with self.assertRaises(local.Failure):
                    local.local_environment()
                d.assert_not_called()

    def test_lost_network_ack(self):
        for scenario in ('absent', 'ours', 'foreign'):
            with tempfile.TemporaryDirectory() as work, self.subTest(scenario=scenario):
                item = object.__new__(local.Instance)
                item.base = Path(work)
                item.network, item.project, item.nonce = 'owned', 'test', 'nonce'
                item.nid, item.started = None, False
                item.db, item.worker_name = "test-db", "worker"
                network = set()
                item.inventory = lambda: [set(), set(), network.copy()]

                def simulate(*args):
                    if args[:2] == ('network', 'create'):
                        self.assertTrue((item.base / 'owner.json').exists())
                        if scenario != 'absent':
                            network.add(item.network)
                        raise TimeoutError()
                    if args[:2] == ('network', 'inspect'):
                        return json.dumps([dict(Name='owned', Id='unique', Internal=True,
                                                Labels={'task032': 'nonce' if scenario == 'ours' else 'other'})])
                    self.assertEqual(args, ('network', 'rm', 'unique'))
                    network.clear()

                with patch.object(local, 'docker', simulate):
                    with self.assertRaises(TimeoutError):
                        item.start()
                    if scenario == 'foreign':
                        with self.assertRaises(local.Failure):
                            item.cleanup()
                        self.assertEqual(network, {'owned'})
                    else:
                        item.cleanup()
                        item.cleanup()
                        self.assertFalse(network)

    def test_no_pass_if_cleanup_failed(self):
        with tempfile.TemporaryDirectory() as work, patch.object(local, 'local_environment'), \
             patch.object(local, 'signal'), patch.object(local, 'exercise'), \
             patch.object(local, 'Instance') as cls, patch.object(local.sys, 'argv', ['local.py']), \
             patch.object(local.tempfile, 'mkdtemp', return_value=work):
            cls.return_value.cleanup.side_effect = local.Failure('cleanup')
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                with self.assertRaisesRegex(local.Failure, 'cleanup'):
                    local.main()
            self.assertTrue(Path(work).exists())
            self.assertNotIn('PASS', out.getvalue())


if __name__ == '__main__':
    unittest.main()
