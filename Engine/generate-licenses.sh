#!/bin/bash
# Run on a macOS builder, never in the shared source sandbox.
# runmacos PROJECT --source PROJECT_DIR --output Wharf/ThirdPartyLicences.txt \
#   --output Engine/licence-audit.json --output Engine/out/licences \
#   --command 'bash Engine/generate-licenses.sh'
# Classifier: github.com/google/go-licenses v1.6.0 (pinned, isolated GOBIN).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
SHA=c0cef5e872f937727c89bfab71d6be11480f4d40
# The engine cache-hit path exits before ensuring Go is installed.
command -v go >/dev/null 2>&1 || brew install go
bash Engine/build-library.sh
# Module-cache trees can carry readonly directory modes from earlier evidence runs.
# Repair generated copies only, retaining archives, before saving the wharf-lib cache.
chmod -R u+w "$ROOT/Engine/out" 2>/dev/null || true
SRC="$ROOT/Engine/src/rclone"
test "$(git -C "$SRC" rev-parse HEAD)" = "$SHA"
# A cached archive can skip bridge preparation; always refresh copied sources.
mkdir -p "$SRC/wharfbridge/engine"
cp Engine/core/engine.go "$SRC/wharfbridge/engine/engine.go"
cp Engine/bridge/main.go "$SRC/wharfbridge/main.go"
OUT="$ROOT/Engine/out/licences"
rm -rf "$OUT/sources" "$OUT/review"
mkdir -p "$OUT/tool-bin"
GOBIN="$OUT/tool-bin" go install github.com/google/go-licenses@v1.6.0
cd "$SRC"
export GOWORK=off GOFLAGS=-mod=readonly
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1
export CC="$ROOT/Engine/out/cc-iphoneos"
go list -deps -json ./wharfbridge > "$OUT/packages-iphoneos.json"
CC="$ROOT/Engine/out/cc-iphonesimulator" go list -deps -json ./wharfbridge > "$OUT/packages-iphonesimulator.json"
# Keep classifier diagnostics: unknown or additional licence restrictions need review.
"$OUT/tool-bin/go-licenses" report ./wharfbridge > "$OUT/report.csv" 2> "$OUT/classifier.log"
go version > "$OUT/go-version.txt"
go env GOROOT > "$OUT/goroot.txt"
go version -m "$OUT/tool-bin/go-licenses" > "$OUT/classifier-build.txt"
export WHARF_ROOT="$ROOT" WHARF_LICENSE_OUT="$OUT"
python3 - <<'PY'
import csv, datetime, hashlib, json, os, pathlib, re, shutil, urllib.request
root=pathlib.Path(os.environ['WHARF_ROOT']); out=pathlib.Path(os.environ['WHARF_LICENSE_OUT'])
src=root/'Engine/src/rclone'; sha='c0cef5e872f937727c89bfab71d6be11480f4d40'
def objects(p):
    s=p.read_text(); dec=json.JSONDecoder(); pos=0; result=[]
    while pos<len(s):
        while pos<len(s) and s[pos].isspace(): pos+=1
        if pos==len(s): break
        obj,n=dec.raw_decode(s,pos); result.append(obj); pos=n
    return result
packages=objects(out/'packages-iphoneos.json'); sim=objects(out/'packages-iphonesimulator.json')
if {p['ImportPath'] for p in packages}!={p['ImportPath'] for p in sim}: raise SystemExit('Device/simulator dependency graphs differ: review required')
reports={r[0]:{'url':r[1],'license':r[2]} for r in csv.reader((out/'report.csv').open()) if len(r)==3}
mods={}
for p in packages:
    if p.get('Standard') or not p.get('Module'): continue
    m=p['Module']; key=m['Path']; rec=mods.setdefault(key,{'module':m,'packages':[]})
    rec['packages'].append(p)
license_name=re.compile(r'^(licen[cs]e|copying|copyright|notice|authors|patents)([._-].*)?$',re.I)
# Include root notices and any notices inherited by compiled package files.
# Also scan the compiled package directories themselves for file-level notices.
records=[]; sections=[]
archive=out/'sources'; archive.mkdir(exist_ok=True)
supplemental=archive/'supplemental/GPL-3.0.txt'
supplemental_url='https://www.gnu.org/licenses/gpl-3.0.txt'
if any('LGPL' in row['license'] for row in reports.values()):
    supplemental.parent.mkdir(parents=True,exist_ok=True)
    supplemental.write_bytes(urllib.request.urlopen(supplemental_url).read())
    if b'GNU GENERAL PUBLIC LICENSE' not in supplemental.read_bytes(): raise SystemExit('Unexpected GPL supplement download')
def source_headers(pkgs, base):
    # Preserve leading legal comment blocks verbatim, with file provenance.
    # These can contain authors or additional terms absent from a root LICENSE.
    groups={}
    for p in pkgs:
        for key in ('GoFiles','CgoFiles','CFiles','HFiles','SFiles','CXXFiles'):
            for filename in p.get(key,[]):
                f=pathlib.Path(p['Dir'])/filename
                if not f.is_file(): continue
                data=f.read_text(errors='replace')
                if f.suffix=='.go': header=re.split(r'^package\s',data,maxsplit=1,flags=re.M)[0].strip()
                else:
                    match=re.match(r'\s*((?:(?://[^\n]*\n)|(?:/\*[\s\S]*?\*/)|(?:\s+))*)',data)
                    header=match.group(1).strip() if match else ''
                if header and re.search(r'copyright|licen[cs]e|SPDX|permission is hereby|redistribution and use',header,re.I):
                    groups.setdefault(header,[]).append(f.relative_to(base).as_posix())
    return [{'paths':sorted(set(paths)),'text':header} for header,paths in sorted(groups.items())]
def proxy_escape(s):
    return ''.join('!'+c.lower() if c.isupper() else c for c in s)
for name,rec in sorted(mods.items()):
    m=rec['module']; base=pathlib.Path(m['Dir']); paths=set()
    for p in rec['packages']:
        d=pathlib.Path(p['Dir'])
        while d==base or base in d.parents:
            for f in d.iterdir():
                if f.is_file() and license_name.match(f.name): paths.add(f)
            if d==base: break
            d=d.parent
    # Common repository legal directories, including Apache supplementary notices.
    for dirname in ('LICENSES','licenses','License','legal'):
        d=base/dirname
        if d.is_dir(): paths.update(f for f in d.rglob('*') if f.is_file())
    if name=='github.com/cloudsoda/go-smb2':
        if base.resolve()!=(root/'Engine/third_party/go-smb2').resolve(): raise SystemExit('Licence graph is not using local SMB fork')
        paths.add(base/'WHARF-CHANGES.md')
    headers=source_headers(rec['packages'],base)
    if headers:
        headers_file=archive/(name.replace('/','__')+'@'+m.get('Version',sha))/'COMPILED-SOURCE-HEADERS.txt'
        headers_file.parent.mkdir(parents=True,exist_ok=True)
        headers_file.write_text('\n\n'.join('Files: '+', '.join(h['paths'])+'\n'+h['text'] for h in headers)+'\n')
    module_reports={k:v for k,v in reports.items() if k==name or k.startswith(name+'/')}
    labels=sorted(set(v['license'] for v in module_reports.values()))
    ident=name.replace('/','__')+'@'+m.get('Version',sha)
    files=[]; text=[]
    for f in sorted(paths):
        rel=f.relative_to(base).as_posix(); data=f.read_bytes(); dest=archive/ident/rel
        dest.parent.mkdir(parents=True,exist_ok=True); dest.write_bytes(data)
        digest=hashlib.sha256(data).hexdigest()
        files.append({'path':rel,'sha256':digest,'preservedSource':'Engine/out/licences/sources/'+ident+'/'+rel})
        text.append('--- '+rel+' ---\n'+data.decode('utf-8',errors='replace').rstrip())
    if headers:
        data=headers_file.read_bytes()
        files.append({'path':'COMPILED-SOURCE-HEADERS.txt','sha256':hashlib.sha256(data).hexdigest(),'preservedSource':headers_file.relative_to(root).as_posix(),'kind':'verbatim leading legal comments from compiled files'})
        text.append('--- Copyright and licence comments from compiled source files ---\n'+data.decode().rstrip())
    if any('LGPL' in label for label in labels):
        data=supplemental.read_bytes()
        files.append({'path':'GPL-3.0.txt (incorporated by LGPL-3.0)','source':supplemental_url,'sha256':hashlib.sha256(data).hexdigest(),'preservedSource':supplemental.relative_to(root).as_posix()})
        text.append('--- GNU GPL version 3, incorporated by LGPL version 3 ---\n'+data.decode().rstrip())
    finding=[]
    obligations=['Retain copyright notices, licence terms and disclaimers.']
    if 'Apache-2.0' in labels: obligations+=['Retain applicable NOTICE attribution; mark modified covered source files.']
    if 'MPL-2.0' in labels: obligations+=['MPL 2.0 section 3.2 requires recipients be informed how to obtain the covered source in a reasonable and timely manner; source URL is supplied here. Covered source modifications remain under MPL 2.0.']
    if any('LGPL' in x for x in labels):
        obligations+=['LGPL v3 section 4: prominent use notice; GNU GPL v3 and LGPL v3 copies; terms permitting library modification and reverse engineering for debugging modifications; shared-library mechanism or Minimal Corresponding Source plus Corresponding Application Code permitting relinking; Installation Information where applicable.']
        finding+=['UNRESOLVED: source README says MIT while the actual LICENSE is LGPL v3; do not treat README as a confirmed permissive grant. Obtain clarification from rights holders if relying on MIT.']
        finding+=['UNRESOLVED: LGPL library is in a Go c-archive dependency graph. No evidence here of a conforming relinking/source/installation-information distribution mechanism or review of App Store/TestFlight terms. Notices alone do not discharge these obligations.','Legacy LGPL-3.0 classifier identifier: exact -only versus -or-later grant must be checked against source grant language.']
    if not files: finding.append('MISSING license text; distribution review required')
    if not labels or any(x in ('Unknown','UNKNOWN','') for x in labels): finding.append('Classifier unresolved; inspect exact texts')
    if any(any(c in x for c in ('GPL','MPL','EPL','CDDL')) for x in labels): finding.append('Copyleft classification; review distribution obligations')
    record={'name':name,'version':m.get('Version',sha),'spdxClassifierResults':labels,'source': 'https://github.com/rclone/rclone/tree/'+sha if name=='github.com/rclone/rclone' else 'https://proxy.golang.org/'+proxy_escape(name)+'/@v/'+proxy_escape(m.get('Version',''))+'.zip','obligations':obligations,'spdx':labels[0] if len(labels)==1 and labels[0] not in ('LGPL-3.0','Unknown') else None,'spdxStatus':'legacy LGPL label; grant version unresolved' if 'LGPL-3.0' in labels else 'automated classification; see preserved texts','moduleMetadata':m,'compiledPackages':sorted(p['ImportPath'] for p in rec['packages']),'classifier':module_reports,'files':files,'findings':finding}
    if name=='github.com/cloudsoda/go-smb2':
        record['upstreamSource']=record['source']
        record['source']='Wharf local fork of '+record['upstreamSource']
        record['localSource']='Engine/third_party/go-smb2'
        record['upstreamProvenance']=json.loads((base/'WHARF-UPSTREAM.json').read_text())
        record['modifications']=(base/'WHARF-CHANGES.md').read_text()
        record['localFilesSHA256']={p.relative_to(base).as_posix():hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(base.rglob('*')) if p.is_file()}
        record['findings'].append('Local modified BSD SMB fork; upstream URL identifies original version, not the modified source. See vendored source and change notice.')
    records.append(record)
    sections.append(name+' '+record['version']+'\nSource: '+record['source']+'\nLicence classification: '+(', '.join(labels) or 'unresolved')+('\nThe source code covered by MPL-2.0 is available at the source URL above.' if 'MPL-2.0' in labels else '')+'\n\n'+'\n\n'.join(text))
goroot=pathlib.Path((out/'goroot.txt').read_text().strip()); gofiles=[]; gotext=[]
# Homebrew places Go's root licence one directory above GOROOT.
if not (goroot/'LICENSE').is_file():
    candidates=[goroot.parent/'LICENSE',goroot.parent/'LICENSE.txt']
    candidate=next((p for p in candidates if p.is_file()),None)
    if candidate is None: raise SystemExit('Missing Go root LICENSE: do not distribute incomplete notices')
    data=candidate.read_bytes(); dest=archive/'Go/LICENSE'; dest.parent.mkdir(parents=True,exist_ok=True); dest.write_bytes(data)
    gofiles.append({'path':'LICENSE','originalPath':str(candidate),'sha256':hashlib.sha256(data).hexdigest(),'preservedSource':dest.relative_to(root).as_posix()})
    gotext.append('--- LICENSE (Go distribution root, above GOROOT) ---\n'+data.decode().rstrip())
standard=[p for p in packages if p.get('Standard')]
standard_paths={goroot/'LICENSE',goroot/'PATENTS'}
for p in standard:
    d=pathlib.Path(p['Dir'])
    while d==goroot or goroot in d.parents:
        standard_paths.update(f for f in d.iterdir() if f.is_file() and license_name.match(f.name))
        if d==goroot: break
        d=d.parent
for f in sorted(standard_paths):
    if f.is_file():
        data=f.read_bytes(); dest=archive/'Go'/f.relative_to(goroot); dest.parent.mkdir(parents=True,exist_ok=True); dest.write_bytes(data)
        gofiles.append({'path':f.relative_to(goroot).as_posix(),'sha256':hashlib.sha256(data).hexdigest(),'preservedSource':dest.relative_to(root).as_posix()})
        gotext.append('--- '+f.relative_to(goroot).as_posix()+' ---\n'+data.decode().rstrip())
headers=source_headers(standard,goroot)
f=archive/'Go/COMPILED-SOURCE-HEADERS.txt'
f.write_text('\n\n'.join('Files: '+', '.join(h['paths'])+'\n'+h['text'] for h in headers)+'\n')
gofiles.append({'path':f.name,'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'preservedSource':f.relative_to(root).as_posix()})
gotext.append('--- Copyright and licence comments from compiled Go standard library files ---\n'+f.read_text().rstrip())
go_version=(out/'go-version.txt').read_text().strip()
sections.insert(0,'Go standard library and runtime\n'+go_version+'\nSource: https://go.dev/src/\nLicence: BSD-3-Clause (with Go PATENTS grant)\n\n'+'\n\n'.join(gotext))
header='Wharf — Third-party licences and notices\n\nThe Go engine includes rclone and the dependencies listed below for its local, SFTP, SMB, WebDAV, S3, FTP and read-only IMAP functionality. These notices include transitive dependencies present in the iOS compilation graph. Copyright and licence texts are reproduced from the pinned source files.\n\nThe engine uses a local modified BSD-licensed go-smb2 transport. Its change notice appears with its entry. For each MPL-2.0 dependency, the exact covered source archive is available at the source URL in its entry; those archives include the covered source and licence.\n\n'
(root/'Wharf/ThirdPartyLicences.txt').write_text(header+('\n\n'+'='*78+'\n\n').join(sections)+'\n')
audit={'schemaVersion':1,'generatedAt':datetime.datetime.now(datetime.timezone.utc).isoformat(),'rcloneCommit':sha,'inputSHA256':{p:hashlib.sha256((root/p).read_bytes()).hexdigest() for p in ('Engine/core/engine.go','Engine/core/imap_bridge.go','Engine/core/imap_readonly.go','Engine/bridge/main.go','Engine/build-library.sh','Engine/go.mod','Engine/go.sum')},'sddlRemoval':{'compiledDependencyAbsent':not any('cloudsoda/sddl' in p['ImportPath'] for p in packages),'forkVerification':json.loads((root/'Engine/out/fork-verification.json').read_text())},'target':{'GOOS':'ios','GOARCH':'arm64','CGO_ENABLED':'1','deviceAndSimulatorGraphsMatch':True},'goVersion':go_version,'method':'go list -deps -json ./wharfbridge for device and simulator; go-licenses report v1.6.0; exact module-root and compiled-package ancestor legal files copied verbatim','tool':{'module':'github.com/google/go-licenses','version':'v1.6.0','buildMetadata':(out/'classifier-build.txt').read_text(),'diagnostics':(out/'classifier.log').read_text()},'standardLibrary':{'rootLicenseSPDX':'BSD-3-Clause','additionalTerms':'Exact package-specific Go/vendor/boring licence texts and source headers are reproduced below; root licence identification is not a classification of all embedded terms.','files':gofiles,'packages':sorted(p['ImportPath'] for p in packages if p.get('Standard'))},'modules':records,'obligations':['Preserve copyright, licence conditions and disclaimers in redistributed notices.','Retain Apache-2.0 notices and applicable NOTICE texts; identify modifications when distributing modified covered source.','Review any additional patent, attribution, copyleft or unresolved terms in the reproduced texts and findings.'],'limitations':['Package graph is conservative: includes imported code even if the linker removes individual functions.','This inventory covers the Go engine, not Apple SDKs or other app components.','Automated classification and notice collection are evidence, not legal clearance.'],'evidenceArtifacts':['Engine/out/licences/packages-iphoneos.json','Engine/out/licences/packages-iphonesimulator.json','Engine/out/licences/report.csv','Engine/out/licences/classifier.log','Engine/out/licences/sources']}
# Preserve the two SMB modules for direct call-site and licence-grant review.
for m in records:
    if m['name'] in ('github.com/cloudsoda/go-smb2','github.com/cloudsoda/sddl'):
        base=pathlib.Path(m['moduleMetadata']['Dir']); dest=out/'review'/m['name'].split('/')[-1]
        
        for original in base.rglob('*'):
            if original.is_file():
                target=dest/original.relative_to(base); target.parent.mkdir(parents=True,exist_ok=True); target.write_bytes(original.read_bytes())
(root/'Engine/licence-audit.json').write_text(json.dumps(audit,indent=2)+'\n')
print('Collected',len(records),'modules;',len(packages),'packages')
for r in records:
    if r['findings']: print(r['name'],r['findings'])
PY
