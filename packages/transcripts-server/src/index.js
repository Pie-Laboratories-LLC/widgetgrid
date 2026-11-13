// The Last Naming's transcripts service: the IF version's opt-in
// transcripts, kept in Postgres (packages/db, tln_transcripts). Plain
// HTTP, like the grammar and creature services: the gateway routes
// /transcripts/ here (local-k8s/envoy/envoy-local.yaml). See handler.js.
import http from 'node:http';
import { getPool } from '@widgetgrid/db/src/pool.js';
import { createHandler } from './handler.js';

const HOST = process.env.HOST ?? '127.0.0.1';
const PORT = Number(process.env.PORT ?? 5195);
// the gateway answers CORS; run alone (npm run dev), CORS=* lets the game's
// dev server reach it
const CORS = process.env.CORS && process.env.CORS !== 'non' ? process.env.CORS : null;

const handle = createHandler({ pool: getPool(), cors: CORS });
http.createServer((req, res) => {
  handle(req, res).catch((err) => {
    console.error('transcripts:', err);
    if (!res.headersSent) res.writeHead(500);
    res.end();
  });
}).listen(PORT, HOST, () => console.log(`transcripts on ${HOST}:${PORT}`));
