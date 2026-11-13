import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Readable } from 'node:stream';
import { createHandler, MIN_GAP_MS } from './handler.js';

const ID = '3f2c1a9e-8b7d-4c6e-9a5b-1d2e3f4a5b6c';
function call(handle, method, url, body) {
  const req = Readable.from(body === undefined ? [] : [Buffer.from(typeof body === 'string' ? body : JSON.stringify(body))]);
  Object.assign(req, { method, url });
  return new Promise((resolve) => {
    const res = { writeHead(status) { this.status = status; }, end(text = '') { resolve({ status: this.status, text }); }, headersSent: false };
    handle(req, res);
  });
}
const fakePool = () => {
  const queries = [];
  return { queries, query: async (sql, params) => { queries.push(params); return { rowCount: 1 }; } };
};

test('a transcript saved, then replaced; finished with its result', async () => {
  let t = 0;
  const pool = fakePool();
  const handle = createHandler({ pool, now: () => t });
  assert.equal((await call(handle, 'PUT', `/${ID}`, { transcript: { entries: [{ typed: 'look' }] } })).status, 204);
  t += MIN_GAP_MS;
  assert.equal((await call(handle, 'PUT', `/transcripts/${ID}`, { transcript: { entries: [{ typed: 'look' }, { typed: 'x cat' }] }, finished: true, result: { score: 11 } })).status, 204);
  assert.equal(pool.queries.length, 2);
  assert.equal(pool.queries[1][0], ID);
  assert.deepEqual(JSON.parse(pool.queries[1][1]).entries.length, 2);
  assert.equal(pool.queries[1][2], true);
  assert.deepEqual(JSON.parse(pool.queries[1][3]), { score: 11 });
});

test('not too often, unless finished; bad ids, bodies and methods refused', async () => {
  const pool = fakePool();
  const handle = createHandler({ pool, now: () => 0 });
  await call(handle, 'PUT', `/${ID}`, { transcript: { entries: [] } });
  assert.equal((await call(handle, 'PUT', `/${ID}`, { transcript: { entries: [] } })).status, 429);
  assert.equal((await call(handle, 'PUT', `/${ID}`, { transcript: { entries: [] }, finished: true })).status, 204);
  assert.equal((await call(handle, 'PUT', '/not-a-uuid', { transcript: { entries: [] } })).status, 404);
  assert.equal((await call(handle, 'PUT', `/${'0'.repeat(8)}-0000-0000-0000-${'0'.repeat(12)}`, 'nope')).status, 400);
  assert.equal((await call(handle, 'PUT', `/${'1'.repeat(8)}-0000-0000-0000-${'0'.repeat(12)}`, { entries: [] })).status, 400);
  assert.equal((await call(handle, 'GET', `/${ID}`)).status, 405);
  assert.equal((await call(handle, 'GET', '/health')).text, 'ok');
});
