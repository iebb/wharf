"""Loopback-only, disposable WebDAV, plain FTP and S3 fixtures. No real credentials."""
from pathlib import Path
from multiprocessing import Process
import time

def webdav():
    from wsgidav.wsgidav_app import WsgiDAVApp
    from cheroot.wsgi import Server
    root = Path('Engine/out/fixture-root/webdav').resolve()
    root.mkdir(parents=True, exist_ok=True)
    app = WsgiDAVApp({'provider_mapping': {'/': str(root)},
        'simple_dc': {'user_mapping': {'*': {'fixture': {'password': 'fixture', 'roles': []}}}},
        'http_authenticator': {'accept_basic': True, 'accept_digest': False, 'default_to_digest': False},
        'verbose': 0})
    Server(('127.0.0.1', 18080), app).start()

def ftp():
    from pyftpdlib.authorizers import DummyAuthorizer
    from pyftpdlib.handlers import FTPHandler
    from pyftpdlib.servers import FTPServer
    root = Path('Engine/out/fixture-root/ftp').resolve()
    root.mkdir(parents=True, exist_ok=True)
    auth = DummyAuthorizer()
    auth.add_user('fixture', 'fixture', str(root), perm='elradfmwMT')
    FTPHandler.authorizer = auth
    FTPServer(('127.0.0.1', 12121), FTPHandler).serve_forever()

def s3():
    from moto.server import ThreadedMotoServer
    server = ThreadedMotoServer(ip_address='127.0.0.1', port=15000, verbose=False)
    server.start()
    while True:
        time.sleep(60)

if __name__ == '__main__':
    import signal
    children = [Process(target=f) for f in (webdav, ftp, s3)]
    for p in children: p.start()
    def stop(*_):
        for p in children: p.terminate()
        for p in children: p.join()
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, stop)
    try:
        for p in children: p.join()
    finally:
        stop()
