// Read-only WebDAV share of Wharf's sample files, mounted at /dav/.
//
// Static files on AirHost ignore Range and send HEAD without a length, so every
// byte is served from here: build.py packs content/ into base64 modules under
// data/ and writes manifest.js. A Range request decodes only the base64 quads
// that cover it.
import { ENTRIES, BLOBS } from './manifest.js';

const PREFIX = '/dav';
const READ_ONLY_TEXT = 'This location is read-only. Files here can be viewed and copied, but not added, changed or deleted.\n';
const WRITE_METHODS = new Set(['PUT', 'DELETE', 'MOVE', 'COPY', 'MKCOL', 'PROPPATCH', 'LOCK', 'UNLOCK', 'POST', 'PATCH']);
const ALLOW = 'OPTIONS, GET, HEAD, PROPFIND';

const byPath = new Map(ENTRIES.map((entry) => [entry.path, entry]));

export default {
  async fetch(request) {
    const url = new URL(request.url);
    let path;
    try {
      path = decodeURIComponent(url.pathname);
    } catch {
      return text(400, 'Bad path.\n');
    }
    if (path === '/' || path === '/index.html') return home(request, url);
    if (path !== PREFIX && !path.startsWith(PREFIX + '/')) return text(404, 'Not found. The sample share is at /dav/.\n');

    // "/dav", "/dav/" and "/dav/Photos/" all name entries without the trailing slash.
    let rel = path.slice(PREFIX.length).replace(/\/+$/, '');
    if (rel === '') rel = '/';
    const method = request.method.toUpperCase();

    if (method === 'OPTIONS') return options();
    if (WRITE_METHODS.has(method)) return readOnly(method);

    const entry = byPath.get(rel);
    if (!entry) return text(404, 'Not found.\n');
    if (method === 'PROPFIND') return propfind(request, url, entry);
    if (method === 'GET' || method === 'HEAD') {
      if (entry.dir) return method === 'GET' ? listing(entry) : new Response(null, { headers: { 'content-type': 'text/html; charset=utf-8', ...common() } });
      return file(request, entry, method === 'HEAD');
    }
    return new Response('Method not allowed.\n', { status: 405, headers: { allow: ALLOW, 'content-type': 'text/plain; charset=utf-8', ...common() } });
  },
};

function common() {
  return { dav: '1', 'ms-author-via': 'DAV', 'access-control-allow-origin': '*' };
}

function text(status, body) {
  return new Response(body, { status, headers: { 'content-type': 'text/plain; charset=utf-8', ...common() } });
}

function options() {
  return new Response(null, { status: 200, headers: { allow: ALLOW, 'accept-ranges': 'bytes', 'content-length': '0', ...common() } });
}

function readOnly(method) {
  // A WebDAV error body names the failed precondition; clients that only show
  // the status still get a plain sentence in the reason body.
  const body = `<?xml version="1.0" encoding="utf-8"?>\n<D:error xmlns:D="DAV:"><D:need-privileges/><D:responsedescription>${escapeXML(READ_ONLY_TEXT.trim())}</D:responsedescription></D:error>\n`;
  return new Response(body, {
    status: 403,
    headers: { allow: ALLOW, 'content-type': 'application/xml; charset=utf-8', 'x-read-only': 'true', ...common() },
  });
}

// --- PROPFIND --------------------------------------------------------------

function propfind(request, url, entry) {
  const depth = (request.headers.get('depth') ?? 'infinity').trim().toLowerCase();
  if (depth !== '0' && depth !== '1') {
    // RFC 4918 lets a server refuse infinite depth.
    return new Response(
      '<?xml version="1.0" encoding="utf-8"?>\n<D:error xmlns:D="DAV:"><D:propfind-finite-depth/></D:error>\n',
      { status: 403, headers: { 'content-type': 'application/xml; charset=utf-8', ...common() } },
    );
  }
  const list = [entry];
  if (depth === '1' && entry.dir) for (const child of entry.children) list.push(byPath.get(child));
  const body =
    '<?xml version="1.0" encoding="utf-8"?>\n<D:multistatus xmlns:D="DAV:">\n' +
    list.map(response).join('') +
    '</D:multistatus>\n';
  return new Response(body, { status: 207, headers: { 'content-type': 'application/xml; charset=utf-8', ...common() } });
}

function href(entry) {
  const parts = entry.path === '/' ? [] : entry.path.slice(1).split('/');
  return PREFIX + '/' + parts.map(encodeURIComponent).join('/') + (entry.dir && parts.length ? '/' : '');
}

function response(entry) {
  const props = [
    `<D:displayname>${escapeXML(entry.name)}</D:displayname>`,
    `<D:getlastmodified>${entry.modified}</D:getlastmodified>`,
    `<D:creationdate>${entry.created}</D:creationdate>`,
    `<D:getetag>"${entry.etag}"</D:getetag>`,
  ];
  if (entry.dir) {
    props.push('<D:resourcetype><D:collection/></D:resourcetype>');
  } else {
    props.push('<D:resourcetype/>');
    props.push(`<D:getcontentlength>${entry.size}</D:getcontentlength>`);
    props.push(`<D:getcontenttype>${entry.type}</D:getcontenttype>`);
  }
  return (
    `<D:response><D:href>${escapeXML(href(entry))}</D:href>` +
    `<D:propstat><D:prop>${props.join('')}</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>` +
    '</D:response>\n'
  );
}

function escapeXML(s) {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

// --- GET / HEAD ------------------------------------------------------------

function file(request, entry, head) {
  const headers = {
    'content-type': entry.type,
    'accept-ranges': 'bytes',
    etag: `"${entry.etag}"`,
    'last-modified': entry.modified,
    'cache-control': 'public, max-age=300',
    ...common(),
  };
  const size = entry.size;
  const etagMatch = request.headers.get('if-none-match');
  if (etagMatch && etagMatch.split(',').some((t) => t.trim() === headers.etag || t.trim() === '*')) {
    return new Response(null, { status: 304, headers });
  }

  let start = 0;
  let end = size - 1;
  let partial = false;
  const rangeHeader = request.headers.get('range');
  const ifRange = request.headers.get('if-range');
  const rangeApplies = rangeHeader && (!ifRange || ifRange.trim() === headers.etag || ifRange.trim() === entry.modified);
  if (rangeApplies) {
    const range = parseRange(rangeHeader, size);
    if (range === 'unsatisfiable') {
      return new Response(null, { status: 416, headers: { ...headers, 'content-range': `bytes */${size}` } });
    }
    if (range) {
      [start, end] = range;
      partial = true;
    }
  }
  const length = end - start + 1;
  headers['content-length'] = String(length);
  if (partial) headers['content-range'] = `bytes ${start}-${end}/${size}`;
  const status = partial ? 206 : 200;
  if (head) return new Response(null, { status, headers });
  return new Response(slice(BLOBS[entry.blob], start, end), { status, headers });
}

// One range only (bytes=a-b, a-, -n); a multi-range request gets the whole
// file, which RFC 9110 allows.
function parseRange(header, size) {
  const m = /^\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*$/i.exec(header);
  if (!m) return null;
  let [, a, b] = m;
  if (a === '' && b === '') return null;
  let start;
  let end;
  if (a === '') {
    const n = Number(b);
    if (n === 0) return 'unsatisfiable';
    start = Math.max(0, size - n);
    end = size - 1;
  } else {
    start = Number(a);
    end = b === '' ? size - 1 : Math.min(Number(b), size - 1);
    if (b !== '' && Number(b) < start) return null;
  }
  if (start >= size) return 'unsatisfiable';
  return [start, end];
}

// Decode just the base64 quads that hold bytes start...end.
function slice(base64, start, end) {
  const q0 = Math.floor(start / 3);
  const q1 = Math.floor(end / 3) + 1;
  const binary = atob(base64.slice(q0 * 4, q1 * 4));
  const offset = start - q0 * 3;
  const out = new Uint8Array(end - start + 1);
  for (let i = 0; i < out.length; i++) out[i] = binary.charCodeAt(offset + i);
  return out;
}

// --- Browser pages ---------------------------------------------------------

function listing(entry) {
  const rows = entry.children
    .map((p) => byPath.get(p))
    .map((c) => `<li><a href="${escapeXML(href(c))}">${escapeXML(c.name)}${c.dir ? '/' : ''}</a>${c.dir ? '' : ` <small>${formatSize(c.size)}</small>`}</li>`)
    .join('\n');
  const up = entry.path === '/' ? '' : '<p><a href="../">Up</a></p>';
  return page(`Wharf sample files${entry.path === '/' ? '' : ' – ' + escapeXML(entry.path)}`, `${up}<ul>\n${rows}\n</ul>`);
}

function home(request, url) {
  if (request.method !== 'GET' && request.method !== 'HEAD') {
    if (request.method === 'OPTIONS') return options();
    return readOnly(request.method);
  }
  const share = `${url.origin}${PREFIX}/`;
  return page(
    'Wharf sample files',
    `<p>This is a public, read-only <strong>WebDAV</strong> share of sample files for <strong>Wharf</strong>, a file manager for iPhone and iPad, made by Kitta Ltd.</p>
<p>WebDAV address: <code>${escapeXML(share)}</code> &mdash; no username or password.</p>
<p>It holds only our own sample content: photos, videos, music and documents made by Kitta Ltd or generated with AirBuild's AI tools. Uploads, new folders, renames and deletes are refused.</p>
<p><a href="${PREFIX}/">Browse the files</a></p>`,
  );
}

function page(title, body) {
  return new Response(
    `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${title}</title>
<style>body{font:16px/1.5 -apple-system,system-ui,sans-serif;max-width:40em;margin:2em auto;padding:0 1em}code{background:#eee;padding:.1em .3em;border-radius:4px}small{color:#666}</style></head>
<body><h1>${title}</h1>${body}</body></html>\n`,
    { headers: { 'content-type': 'text/html; charset=utf-8', ...common() } },
  );
}

function formatSize(n) {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(0)} KB`;
  return `${(n / 1024 / 1024).toFixed(1)} MB`;
}
