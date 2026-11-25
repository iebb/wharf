#!/usr/bin/env python3
"""Retain baseline checks and test added protocols against builder-local fixtures."""
import json, pathlib, socket, sys, time, shutil

for port in (18080, 12121, 15000):
    deadline = time.monotonic() + 30
    while True:
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=1): break
        except OSError:
            if time.monotonic() >= deadline: raise
            time.sleep(.1)

# The three newly shipped backends must now be visible. All remaining baseline
# assertions execute unchanged, including the previously measured safety checks.
source = pathlib.Path('Engine/verify_protocols.py').read_text()
source = source.replace('check(f"backend {hidden} hidden", hidden not in names)',
    'check(f"backend {hidden} registry policy", (hidden in names) if hidden in {"webdav", "s3", "ftp"} else (hidden not in names))')
namespace = {'__name__': 'wharf_baseline'}
source = source[:source.rindex('\ntry:\n    main()')]
exec(compile(source, 'Engine/verify_protocols.py', 'exec'), namespace)
call, check, report = (namespace[x] for x in ('call', 'check', 'report'))
proc = namespace['proc']
out = pathlib.Path(sys.argv[1])

def wait(start):
    tid = start.get('data', {}).get('id')
    if not tid: return {'state':'failed', 'error':start.get('error', '')}
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        d = call({'op':'transferStatus', 'id':tid})['data']
        if d['state'] in ('completed','failed','canceled'): return d
        time.sleep(.05)
    raise TimeoutError('transfer')

def transfer(src, dst, sp, dp, action='copy', replace=False):
    return wait(call({'op':'transferStart', 'src':src, 'dst':dst,
        'srcPath':sp, 'dstPath':dp, 'action':action, 'replace':replace}))

try:
    namespace['main']()
    report['baselineChecks'] = len(report['checks'])
    root = pathlib.Path('Engine/out/extended-local').resolve()
    if root.exists(): shutil.rmtree(root)
    root.mkdir(parents=True, exist_ok=True)
    local = {'kind':'local', 'root':str(root)}
    payload = bytes(range(256)) * 4097 + b'\x00exact bytes\r\n'
    (root/'payload.bin').write_bytes(payload)
    # Editor writes must retain private modes, refuse stale versions, and
    # refuse a copy whose name is already taken through the JSON bridge.
    import base64, hashlib, stat
    editor_file = root/'private.txt'
    editor_file.write_bytes(b'original')
    editor_file.chmod(0o600)
    def editor_write(text, **options):
        return call(dict(op='writeText', spec=local, path='private.txt',
                         data=base64.b64encode(text).decode(), **options))
    saved = editor_write(b'saved')
    check('editor save preserves private mode', saved.get('ok') and
          editor_file.read_bytes() == b'saved' and stat.S_IMODE(editor_file.stat().st_mode) == 0o600)
    stale = editor_write(b'draft', expected={'size':8, 'sha256':hashlib.sha256(b'original').hexdigest()})
    check('editor save refuses stale content version', stale.get('code') == 'changed' and editor_file.read_bytes() == b'saved')
    copy = editor_write(b'copy', createOnly=True)
    check('editor copy refuses existing name', copy.get('code') == 'exists' and editor_file.read_bytes() == b'saved')
    import boto3
    client = boto3.client('s3', endpoint_url='http://127.0.0.1:15000',
        region_name='us-east-1', aws_access_key_id='fixture-access', aws_secret_access_key='fixture-secret')
    client.create_bucket(Bucket='wharf-fixture')
    specs = [
        ('webdav', {'kind':'webdav','url':'http://127.0.0.1:18080/','user':'fixture','pass':'fixture','root':'folder'}),
        ('ftp', {'kind':'ftp','host':'127.0.0.1','port':'12121','user':'fixture','pass':'fixture','root':'folder'}),
        ('s3-compatible', {'kind':'s3','provider':'Other','endpoint':'http://127.0.0.1:15000','region':'us-east-1','accessKey':'fixture-access','secretKey':'fixture-secret','root':'wharf-fixture/prefix'}),
        ('s3-AWS-config', {'kind':'s3','provider':'AWS','endpoint':'http://127.0.0.1:15000','region':'us-east-1','accessKey':'fixture-access','secretKey':'fixture-secret','root':'wharf-fixture/aws-prefix'}),
    ]
    for name, spec in specs:
        def ck(label, ok, detail=''): check(name+' '+label, ok, detail)
        call({'op':'mkdir','spec':spec,'path':''})
        uploaded = transfer(local, spec, 'payload.bin', 'payload.bin')
        ck('upload', uploaded['state']=='completed', uploaded.get('error',''))
        listing = call({'op':'list','spec':spec,'path':''})
        ck('list uploaded object', listing.get('ok') and 'payload.bin' in [i['name'] for i in listing.get('data',{}).get('items',[])])
        downloaded = transfer(spec, local, 'payload.bin', name+'.bin')
        dest = root/(name+'.bin')
        ck('download exact bytes', downloaded['state']=='completed' and dest.exists() and dest.read_bytes()==payload, downloaded.get('error',''))
        collision = transfer(local, spec, 'payload.bin','payload.bin')
        ck('collision refused', collision.get('code')=='exists')
        self_move = transfer(spec,spec,'payload.bin','payload.bin','move',True)
        ck('self move refused', self_move['state']=='failed')
        alias = dict(spec)
        if spec['kind'] == 'webdav':
            alias['url'] = spec['url'].rstrip('/') + '/' + spec['root'] + '/'
            alias['root'] = ''
        elif spec['kind'] == 's3':
            alias['region'] = ''
        aliased_move = transfer(spec,alias,'payload.bin','payload.bin','move',True)
        ck('alias self move refused', aliased_move['state']=='failed')
        moved = transfer(spec,spec,'payload.bin','moved.bin','move')
        ck('safe move removes source after write', moved['state']=='completed' and moved.get('sourcePresent') is False and moved.get('destinationExists') is True, moved.get('error',''))
        moved_down = transfer(spec, local,'moved.bin',name+'-moved.bin')
        md = root/(name+'-moved.bin')
        ck('move exact bytes', moved_down['state']=='completed' and md.exists() and md.read_bytes()==payload)
        missing = call({'op':'stat','spec':spec,'path':'payload.bin'})
        ck('no such object stat', missing.get('ok') and missing.get('data',{}).get('exists') is False)
        absent = transfer(spec, local,'absent.bin',name+'-absent.bin','move')
        ck('missing move fails without destination', absent['state']=='failed' and not (root/(name+'-absent.bin')).exists())
        deleted = call({'op':'delete','spec':spec,'path':'moved.bin','isDir':False})
        gone = call({'op':'stat','spec':spec,'path':'moved.bin'})
        ck('delete verified absent', deleted.get('ok') and gone.get('data',{}).get('exists') is False)
        again = call({'op':'delete','spec':spec,'path':'moved.bin','isDir':False})
        ck('delete missing reports failure', again.get('ok') is False)
    report['notes'].append('WebDAV=WsgiDAV; plain FTP=pyftpdlib; S3=Moto loopback fixture. AWS provider configuration exercised against Moto only, not live AWS. No external services or real credentials used.')
finally:
    out.parent.mkdir(parents=True,exist_ok=True)
    out.write_text(json.dumps(report,indent=2)+'\n')
    proc.stdin.close()
    proc.terminate()
if any(not c['ok'] for c in report['checks']): sys.exit(1)
print(f"{len(report['checks'])} checks passed ({report['baselineChecks']} baseline)")
