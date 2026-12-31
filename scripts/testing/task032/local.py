"""TASK-032. Concorrenza reale in un database effimero creato da questo processo."""
from concurrent.futures import ThreadPoolExecutor
import http.client
import time
from urllib.parse import quote, urlsplit
import json
from bootstrap import restricted, verify_active
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import uuid

HERE = Path(__file__).resolve().parent
PROJECT = 'com.supabase.cli.project'


class Failure(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Failure(message)


def command(*args, data=None, timeout=60, env=None):
    p = subprocess.run(args, input=data, env=env, capture_output=True, timeout=timeout, text=True)
    if p.returncode:
        # Non stampare credenziali, risposte RPC o URI di connessione.
        code = re.search(r'(?:ERROR:\s+|SQLSTATE )([0-9A-Z]{5})\b', p.stderr)
        raise Failure(f'{args[0]} {args[1]} exit={p.returncode}' +
                      (' SQLSTATE=' + code[1] if code else ''))
    return p.stdout.strip()


def docker(*args):
    return command('docker', *args)


def local_environment():
    for key in ('STOREFRONT_PAYMENT_ALLOW_REMOTE', 'STOREFRONT_PAYMENT_DB_URL',
                'SUPABASE_DB_PASSWORD', 'SUPABASE_ACCESS_TOKEN', 'DATABASE_URL',
                'PGSERVICE', 'PGHOST', 'PGPASSWORD', 'DOCKER_HOST'):
        require(not os.environ.get(key), 'configurazione esterna non ammessa')
    require(sys.version_info >= (3, 11), 'richiesto Python 3.11+')
    endpoint = json.loads(docker('context', 'inspect', '--format', '{{json .Endpoints.docker.Host}}'))
    require(endpoint.startswith('unix:///'), 'richiesto Docker locale')
    os.environ.pop('DOCKER_CONTEXT', None)
    os.environ.update(DOCKER_HOST=endpoint, SUPABASE_TELEMETRY_DISABLED='1',
                      DO_NOT_TRACK='1', SUPABASE_NO_UPDATE_NOTIFIER='1')
    require(command('supabase', '--version') == '2.109.0', 'versione CLI inattesa')


class Engine(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(20)
        self.sock.connect(urlsplit(os.environ['DOCKER_HOST']).path)


class Instance:
    def __init__(self, base):
        self.base = base
        self.root = base / 'stage'
        helper = runpy.run_path('scripts/ci/mobile-recovery-local-replay.py')
        helper['prepare'](Path.cwd(), self.root)
        helper['prefix_manifest'](self.root)
        cfg = helper['config'](self.root)
        self.project = cfg['project_id']
        self.db = 'supabase_db_' + self.project
        self.network = 'task032_' + self.project
        self.nid = self.cid = self.created = None
        self.worker_name = 'task032_worker_' + self.project
        self.worker = None
        self.started = self.launching = False
        self.nonce = uuid.uuid4().hex
        # Solo la copia temporanea, con una porta distinta dai progetti in uso.
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            self.port = sock.getsockname()[1]
        config = self.root / 'supabase/config.toml'
        src = config.read_text()
        require(src.count('\nport = 54322\n') == 1, 'config db inattesa')
        config.write_text(src.replace('\nport = 54322\n', f'\nport = {self.port}\n'))

    def inventory(self):
        def names(kind):
            fmt = '{{.Names}}' if kind == 'container' else '{{.Name}}'
            args = ['-a'] if kind == 'container' else []
            def ls(*filters):
                return docker(kind, 'ls', *args, *filters, '--format', fmt).splitlines()
            return ({x for x in ls() if self.project in x} |
                    set(ls('--filter', f'label={PROJECT}={self.project}')))
        return [names(k) for k in ('container', 'volume', 'network')]

    def inspect(self):
        containers, volumes, networks = self.inventory()
        require(containers <= {self.db, self.worker_name} and volumes <= {self.db}
                and networks <= {self.network}, 'risorsa estranea, stop')
        if networks:
            meta = json.loads(docker('network', 'inspect', self.network))[0]
            require(meta['Labels'].get('task032') == self.nonce
                    and meta['Name'] == self.network, 'rete non di proprietà')
            # Se manca l'ACK, riconciliare il nonce registrato prima di creare.
            if not self.nid:
                self.nid = meta['Id']
            require(meta['Id'] == self.nid, 'rete sostituita')
        if volumes:
            v = json.loads(docker('volume', 'inspect', self.db))[0]
            require(v['Driver'] == 'local' and not v['Options'] and
                    v['Labels'].get(PROJECT) == self.project, 'volume non di proprietà')
            require(self.nid and self.launching, 'volume non richiesto')
            if not self.created:
                self.created = v['CreatedAt']
            require(v['CreatedAt'] == self.created, 'volume sostituito')
        if self.db in containers:
            require(self.nid and self.launching, 'container non richiesto')
            c = json.loads(docker('inspect', '--type', 'container', self.db))[0]
            require(c['Config']['Labels'].get(PROJECT) == self.project and
                    c['HostConfig']['NetworkMode'] in (self.network, self.nid) and
                    c['Name'] == '/' + self.db, 'container non di proprietà')
            if not self.cid:
                self.cid = c['Id']
            require(self.cid == c['Id'], 'container sostituito')
        if self.worker_name in containers:
            require(self.nid and self.launching and volumes, 'worker non richiesto')
            w = json.loads(docker('inspect', '--type', 'container', self.worker_name))[0]
            require(w['Name'] == '/' + self.worker_name and
                    w['Config']['Labels'].get('task032') == self.nonce and
                    w['HostConfig']['NetworkMode'] == 'none' and
                    not w['HostConfig']['PortBindings'] and
                    self.owned_volume(w), 'worker non di proprietà')
            if not self.worker:
                self.worker = w['Id']
            require(self.worker == w['Id'], 'worker sostituito')
        return containers, volumes, networks

    def owned_volume(self, info):
        mounts = info['Mounts']
        return (len(mounts) == 1 and mounts[0]['Type'] == 'volume' and
                mounts[0]['Name'] == self.db and
                mounts[0]['Destination'] == '/var/lib/postgresql/data')

    def offline(self, info):
        # La CLI necessita di una porta per le migrazioni. Per i dati di prova
        # riaprire lo stesso volume senza rete, senza pubblicare porte né
        # passare parametri di bootstrap a processi, argomenti o file.
        require(self.owned_volume(info) and info['Id'] == self.cid, 'mount inatteso')
        docker('container', 'stop', '-t', '15', self.cid)
        cfg = info['Config']
        cfg.update(Image=info['Image'], Labels={'task032': self.nonce},
                   HostConfig={'NetworkMode': 'none', 'Mounts': [
                       {'Type': 'volume', 'Source': self.db,
                        'Target': '/var/lib/postgresql/data'}]})
        client = Engine('localhost')
        try:
            client.request('POST', '/containers/create?name=' + quote(self.worker_name, safe=''),
                           body=json.dumps(cfg), headers={'Content-Type': 'application/json'})
            response = client.getresponse()
            body = response.read()
            require(response.status == 201, 'worker non creato')
            self.worker = json.loads(body)['Id']
        finally:
            client.close()
        require(self.worker_name in self.inspect()[0], 'worker assente')
        docker('container', 'start', self.worker)
        end = time.monotonic() + 75
        while True:
            metadata = json.loads(docker('inspect', '--type', 'container', self.worker))[0]
            state = metadata['State']
            require(state['Running'] and time.monotonic() < end, 'avvio DB senza rete fallito')
            if state['Health']['Status'] == 'healthy':
                break
            time.sleep(0.5)
        net = metadata['NetworkSettings']
        require(set(net['Networks']) == {'none'} and not any((net['Ports'] or {}).values()),
                'isolamento del database incompleto')

    def start(self):
        require(not any(self.inventory()), 'namespace occupato')
        (self.base / 'owner.json').write_text(json.dumps({
            'network': self.network, 'nonce': self.nonce, 'project': self.project}))
        self.started = True
        self.nid = docker('network', 'create', '--driver', 'bridge', '--opt',
                          'com.docker.network.bridge.host_binding_ipv4=127.0.0.1',
                          '--label', 'task032=' + self.nonce, self.network)
        bridge = json.loads(docker('network', 'inspect', self.nid))[0]
        require(bridge['Driver'] == 'bridge' and not bridge['Containers']
                and bridge['Options'].get('com.docker.network.bridge.host_binding_ipv4')
                == '127.0.0.1', 'bootstrap senza bridge locale dedicato')
        self.launching = True
        with restricted(self) as private:
            command('supabase', '--workdir', self.root, 'db', 'start',
                    '--network-id', self.network, timeout=720, env=private)
        require(all(self.inspect()), 'bootstrap incompleto')
        # La CLI prepara lo schema attraverso la porta locale. Per le prove
        # chiudere ogni porta prima di creare anche la prima riga sintetica.
        info = json.loads(docker('inspect', '--type', 'container', self.cid))[0]
        require(set(info['NetworkSettings']['Networks']) == {self.network}
                and info['NetworkSettings']['Networks'][self.network]['NetworkID'] == self.nid,
                'rete del database inattesa')
        bindings = info['HostConfig']['PortBindings']
        require(set(bindings) == {'5432/tcp'} and len(bindings['5432/tcp']) == 1
                and bindings['5432/tcp'][0]['HostPort'] == str(self.port),
                'porta di bootstrap inattesa')
        verify_active(info['NetworkSettings']['Ports'], self.port)
        self.offline(info)
        require(self.query("select current_database() = 'postgres' and current_user = 'postgres'"
                           " and current_setting('session_replication_role') = 'origin'"
                           " and not exists (select from public.shops)"
                           " and not exists (select from public.customer_notification_events)"
                           " and not exists (select from public.customer_orders);") == 't',
                'database non vergine o ruolo inatteso')

    def query(self, sql, **params):
        args = [x for k, v in params.items() for x in ('-v', f'{k}={v}')]
        require(self.worker, 'worker non disponibile')
        return command('docker', 'exec', '-i', self.worker, 'psql', '-XAtq', '-w',
                       '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose', '-U', 'postgres', '-d', 'postgres',
                       *args, data=sql)

    def cleanup(self):
        if not self.started:
            return
        containers, volumes, networks = self.inspect()
        if self.worker_name in containers:
            docker('container', 'rm', '-f', self.worker)
        if self.db in containers:
            docker('container', 'rm', '-f', self.cid)
        if volumes:
            require(self.inspect()[1] == {self.db}, 'volume cambiato')
            docker('volume', 'rm', self.db)
        if networks:
            docker('network', 'rm', self.nid)
        for _ in range(2):
            require(not any(self.inventory()), 'residui del test')


def exercise(db):
    quote = db.query((HERE / 'seed.sql').read_text()).splitlines()[-1]
    require(re.fullmatch(r'[a-f0-9-]{36}', quote), 'preventivo assente')
    sql = (HERE / 'order.sql').read_text()

    def create(worker):
        result = db.query(sql, quote_id=quote, worker='task032-' + worker,
                          second='true' if worker == 'b' else 'false')
        receipts = re.findall(r'^ok\|([a-f0-9-]{36})\|pay_at_pickup\|(false|true)$',
                              result, re.M)
        require(len(receipts) == 1, 'ricevuta assente o ambigua')
        return receipts[0]

    with ThreadPoolExecutor(2) as pool:
        a, b = pool.map(create, ('a', 'b'))
    require(a[1] == 'false' and b == (a[0], 'true'), 'replay non idempotente')
    result = db.query((HERE / 'verify.sql').read_text(), order_id=a[0], quote_id=quote)
    require(result == 'PASS', 'contatori o collegamenti incoerenti')


def interrupted(*_):
    raise Failure('interruzione')


def main():
    require(len(sys.argv) == 1, 'nessun parametro consentito')
    os.umask(0o077)
    local_environment()
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupted)
    temp = Path(tempfile.mkdtemp(prefix='task032-')).resolve()
    db = None
    try:
        db = Instance(temp)
        db.start()
        exercise(db)
    finally:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        try:
            if db is not None:
                db.cleanup()
        except BaseException:
            print('Pulizia non confermata, conservare', temp, db.project, file=sys.stderr)
            raise
        shutil.rmtree(temp)
    print('PASS TASK-032 locale, attesa lock, un ordine e replay, due notifiche, zero POS, zero residui')


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print('FAIL TASK-032', error if isinstance(error, Failure) else type(error).__name__,
              file=sys.stderr)
        sys.exit(1)
