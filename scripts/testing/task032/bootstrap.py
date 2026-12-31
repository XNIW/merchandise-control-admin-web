"""Adattatore locale per db start della CLI 2.109.0.

Il bridge da solo non basta su Docker Desktop. Limitare la pubblicazione
prima della creazione. Verificare anche la porta attiva dopo le migrazioni.
Il socket privato dura soltanto per la CLI locale e non registra le richieste.
"""
from contextlib import contextmanager
import http.server
import json
import os
from pathlib import Path
import select
import socket
import socketserver
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit


def loopback(payload, instance):
    cfg = payload['HostConfig']
    bindings = cfg['PortBindings']
    if (cfg['NetworkMode'] not in (instance.network, instance.nid) or
            set(bindings) != {'5432/tcp'} or len(bindings['5432/tcp']) != 1 or
            bindings['5432/tcp'][0]['HostPort'] != str(instance.port) or
            cfg.get('PublishAllPorts')):
        raise ValueError('pubblicazione inattesa')
    bindings['5432/tcp'][0]['HostIp'] = '127.0.0.1'


def verify_active(ports, port):
    active = {k: v for k, v in ports.items() if v}
    if active != {'5432/tcp': [{'HostIp': '127.0.0.1', 'HostPort': str(port)}]}:
        raise ValueError('porta effettiva non limitata al loopback')


class LocalDaemon(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True

    def handle_error(self, *args):
        self.failed.set()


class Request(http.server.BaseHTTPRequestHandler):
    rbufsize = 0

    def log_message(self, *args):
        pass

    def handle(self):
        self.raw_requestline = self.rfile.readline(65537)
        if not self.raw_requestline or not self.parse_request():
            return
        path = urlsplit(self.path)
        instance = self.server.instance
        body = b''
        if self.command == 'POST' and path.path.endswith('/containers/create'):
            db = parse_qs(path.query).get('name') == [instance.db]
            if 'Transfer-Encoding' in self.headers or db == self.server.configured.is_set():
                raise ValueError('creazione diversa dal solo DB')
            size = int(self.headers['Content-Length'])
            if not 0 < size < 8 * 1024 * 1024:
                raise ValueError('dimensione richiesta inattesa')
            data = json.loads(self.connection.recv(size, socket.MSG_WAITALL))
            if db:
                loopback(data, instance)
            else:
                # La CLI prepara Auth e Storage con helper temporanei.
                cfg = data['HostConfig']
                if (cfg.get('PortBindings') or cfg.get('PublishAllPorts') or
                        cfg['NetworkMode'] not in (instance.network, instance.nid) or
                        cfg.get('Binds') or cfg.get('Privileged')):
                    raise ValueError('helper non isolato')
            body = json.dumps(data).encode()
            self.headers.replace_header('Content-Length', str(len(body)))
            self.server.configured.set()
        if 'Upgrade' not in self.headers:
            del self.headers['Connection']
            self.headers['Connection'] = 'close'
        with socket.socket(socket.AF_UNIX) as upstream:
            upstream.connect(self.server.endpoint)
            upstream.sendall(self.raw_requestline + self.headers.as_bytes(
                policy=self.headers.policy.clone(linesep='\r\n', max_line_length=0)) + body)
            while True:
                ready, _, _ = select.select([self.connection, upstream], [], [], 90)
                if not ready:
                    raise TimeoutError()
                for src in ready:
                    chunk = src.recv(65536)
                    if not chunk:
                        return
                    (upstream if src is self.connection else self.connection).sendall(chunk)


@contextmanager
def restricted(instance):
    # Percorso corto per il limite di sockaddr_un su macOS.
    with tempfile.TemporaryDirectory(prefix='t32-', dir='/tmp') as tmp:
        path = str(Path(tmp) / 'db.sock')
        with LocalDaemon(path, Request) as daemon:
            daemon.endpoint = urlsplit(os.environ['DOCKER_HOST']).path
            daemon.instance = instance
            daemon.configured = threading.Event()
            daemon.failed = threading.Event()
            thread = threading.Thread(target=daemon.serve_forever, daemon=True)
            thread.start()
            try:
                yield dict(os.environ, DOCKER_HOST='unix://' + path)
            finally:
                daemon.shutdown()
                thread.join()
            if not daemon.configured.is_set() or daemon.failed.is_set():
                raise RuntimeError('creazione locale non verificata')
