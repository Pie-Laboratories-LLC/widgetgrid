// The transcripts service's requests (index.js serves them), apart from
// the server so the tests can call it with a pool of their own.
//
//   GET  /health       ok
//   PUT  /<game id>    { transcript: { entries: [...] , ... }, finished?, result? }
//                      -- the game's transcript so far, replacing the last
//                      one kept for that game; 204
//
// The gateway cuts /transcripts off the front (envoy-local.yaml), and
// answers CORS, as it does for /grammar and /creatures. A game id is a
// UUID the browser made; nothing else identifies the player.

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const MAX_BYTES = 2_000_000; // a long game is a few hundred KB
export const MIN_GAP_MS = 2_000; // between saves of one game

const UPSERT = `
  INSERT INTO tln_transcripts (id, transcript, finished, result)
  VALUES ($1, $2, $3, $4)
  ON CONFLICT (id) DO UPDATE
    SET transcript = EXCLUDED.transcript, finished = EXCLUDED.finished,
        result = EXCLUDED.result, updated_at = now()`;

export function createHandler({ pool, now = () => Date.now(), cors = null }) {
  const last = new Map(); // game id -> when it was last saved

  const send = (res, status, body = '') => {
    const headers = { 'Content-Type': 'text/plain; charset=utf-8' };
    if (cors) Object.assign(headers, { 'Access-Control-Allow-Origin': cors, 'Access-Control-Allow-Methods': 'PUT, GET, OPTIONS', 'Access-Control-Allow-Headers': 'Content-Type' });
    res.writeHead(status, headers);
    res.end(body);
  };

  const readBody = (req) => new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', (c) => {
      size += c.length;
      if (size > MAX_BYTES) {
        reject(Object.assign(new Error('too large'), { status: 413 }));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });

  return async function handle(req, res) {
    const url = new URL(req.url, 'http://x');
    const path = url.pathname.replace(/^\/transcripts/, '');
    if (req.method === 'OPTIONS') return send(res, 204);
    if (req.method === 'GET' && path === '/health') return send(res, 200, 'ok');
    const id = path.replace(/^\//, '');
    if (!UUID.test(id)) return send(res, 404, 'not found');
    if (req.method !== 'PUT') return send(res, 405, 'PUT only');
    // one game's saves no closer than MIN_GAP_MS (a page gone wrong); the
    // finished one always gets through
    let body;
    try {
      body = JSON.parse(await readBody(req));
    } catch (err) {
      return send(res, err.status ?? 400, err.status ? 'too large' : 'not JSON');
    }
    const { transcript, finished = false, result = null } = body ?? {};
    if (!transcript || typeof transcript !== 'object' || !Array.isArray(transcript.entries)) return send(res, 400, 'transcript.entries wanted');
    const t = now();
    if (!finished && t - (last.get(id) ?? -Infinity) < MIN_GAP_MS) return send(res, 429, 'too soon');
    last.set(id, t);
    if (last.size > 10_000) last.clear();
    try {
      await pool.query(UPSERT, [id, JSON.stringify(transcript), Boolean(finished), result === null ? null : JSON.stringify(result)]);
    } catch (err) {
      console.error('transcripts: save failed', err.message);
      return send(res, 500, 'not saved');
    }
    return send(res, 204);
  };
}
