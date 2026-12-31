// SPDX-License-Identifier: MIT OR Apache-2.0
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { RepoPool, RpcWorker, argumentsForRepo } from './auto-mcp.mjs';
import { createServer } from 'node:http';
import { mkdtemp, writeFile, rm, realpath } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
const exec = promisify(execFile);
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
function fake({ indexed = false, idleMs = 15, maxWorkers = 2 } = {}) {
  const calls = [], workers = [];
  const pool = new RepoPool({ binary: 'codedb', idleMs, maxWorkers, canonical: async value => value,
    run: async (bin, args) => { calls.push([bin, ...args]); if (args[1] === 'reindex') indexed = true; return { stdout: args[1] === 'status' && !indexed ? 'files not indexed' : 'files 3' }; },
    worker: root => { const value = { root, ready: Promise.resolve(), closed: false, close() { this.closed = true; } }; workers.push(value); return value; }
  });
  return { pool, calls, workers };
}
test('first call builds missing index, concurrent callers share one worker', async () => {
  const { pool, calls, workers } = fake();
  try { await Promise.all([pool.use('/repo', () => 1), pool.use('/repo', () => 2)]); assert.equal(workers.length, 1); assert.deepEqual(calls, [['codedb', '/repo', 'status'], ['codedb', '/repo', 'reindex']]); }
  finally { pool.close(); }
});
test('idle worker stops and next call reuses disk snapshot without rebuilding', async () => {
  const { pool, calls, workers } = fake();
  try { await pool.use('/repo', () => 1); await delay(35); assert.equal(workers[0].closed, true); assert.equal(pool.entries.size, 0); await pool.use('/repo', () => 2); assert.equal(workers.length, 2); assert.equal(calls.filter(call => call.includes('reindex')).length, 1); }
  finally { pool.close(); }
});
test('idle deadline begins after the final active request, not during inference', async () => {
  const { pool, workers } = fake();
  try { await pool.use('/repo', async () => { await delay(35); assert.equal(workers[0].closed, false); }); assert.equal(workers[0].closed, false); }
  finally { pool.close(); }
});
test('separate roots are isolated; bounded pool evicts idle roots only', async () => {
  const { pool, workers } = fake({ indexed: true, idleMs: 1000, maxWorkers: 1 });
  try { await pool.use('/a', () => 1); await pool.use('/b', worker => assert.equal(worker.root, '/b')); assert.equal(workers[0].closed, true); await pool.use('/b', async () => { await assert.rejects(pool.use('/c', () => 1), /busy/); }); }
  finally { pool.close(); }
});
test('indexing failures are surfaced and retryable, never converted to empty success', async () => {
  let failure = true;
  const { pool } = fake();
  pool.options.run = async () => { if (failure) throw new Error('scan failed'); return { stdout: 'files 3' }; };
  try { await assert.rejects(pool.use('/repo', () => 1), /scan failed/); assert.equal(pool.entries.size, 0); failure = false; assert.equal(await pool.use('/repo', () => 7), 7); }
  finally { pool.close(); }
});
test('zero or invalid idle deadlines are rejected', () => { for (const idleMs of [0, -1, NaN, 1.5]) assert.throws(() => fake({ idleMs }), /positive integer/); });
test('zero or invalid worker bounds are rejected', () => { for (const maxWorkers of [0, -1, NaN, 1.5]) assert.throws(() => fake({ maxWorkers }), /maxWorkers must be a positive integer/); });
test('calls on a dead worker reject at once with the exit error, not after the timeout', async () => {
  const worker = new RpcWorker('false', '/repo', 5000);
  await assert.rejects(worker.ready, /exited|EPIPE/i);
  const started = Date.now();
  await assert.rejects(worker.call('tools/list', {}), /exited|EPIPE/i);
  assert.ok(Date.now() - started < 1000, 'dead-worker call must fail fast');
});
test('context defaults to local-only, hosted embedding requires explicit hybrid', () => {
  const original = { name: 'codedb_context', arguments: { project: '/repo', task: 'private code' } };
  assert.deepEqual(argumentsForRepo(original), { task: 'private code', semantic: 'local' });
  assert.equal(original.arguments.semantic, undefined);
  assert.equal(argumentsForRepo({ ...original, arguments: { task: 'code', semantic: 'hybrid' } }).semantic, 'hybrid');
  assert.equal(argumentsForRepo({ ...original, arguments: { task: 'code', semantic: 'local' } }).semantic, 'local');
  // #2792: only exact enum values pass; null/empty/garbage must not reach
  // upstream, where an unrecognized mode reads as the hybrid default.
  for (const semantic of [null, '', 'HYBRID', 'remote', 0, false]) {
    assert.equal(argumentsForRepo({ ...original, arguments: { task: 'code', semantic } }).semantic, 'local', `semantic=${JSON.stringify(semantic)}`);
  }
  assert.deepEqual(argumentsForRepo({ name: 'codedb_status', arguments: { project: '/repo' } }), {});
});
test('native privacy oracle: no embedding HTTP request by default; explicit hybrid reaches stub', { skip: !process.env.CODEDB_TEST_PROJECT }, async () => {
  const previous = { ...process.env };
  let calls = 0;
  const server = createServer(async (req, res) => {
    calls++;
    const chunks = []; for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString());
    const inputs = Array.isArray(body.input) ? body.input : [body.input];
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ data: inputs.map((_, index) => ({ index, embedding: Array.from({ length: 512 }, (_, i) => i === 0 ? 1 : 0) })) }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  process.env.CODEDB_EMBEDDINGS_URL = `http://127.0.0.1:${server.address().port}/v1/embeddings`;
  process.env.CODEDB_EMBEDDINGS_MODEL = 'privacy-oracle';
  process.env.CODEDB_EMBEDDINGS_DIMENSIONS = '512';
  const pool = new RepoPool({ binary: process.env.CODEDB_TEST_BIN, idleMs: 1000 });
  try {
    const root = await pool.root(process.env.CODEDB_TEST_PROJECT);
    const params = { name: 'codedb_context', arguments: { task: 'CODEDB_IDLE_MS idle MCP workers', max_tokens: 1000 } };
    const local = await pool.use(root, worker => worker.call('tools/call', { ...params, arguments: argumentsForRepo(params) }));
    assert.equal(local.isError, false);
    assert.match(JSON.stringify(local), /auto-mcp\.mjs/);
    assert.equal(calls, 0);
    await pool.use(root, worker => worker.call('tools/call', { ...params, arguments: argumentsForRepo({ ...params, arguments: { ...params.arguments, semantic: 'hybrid' } }) }));
    assert.ok(calls > 0, 'explicit hybrid must exercise the HTTP oracle');
  } finally {
    const workers = [...pool.entries.values()].map(entry => entry.worker?.child).filter(Boolean);
    pool.close();
    await Promise.all(workers.map(child => child.exitCode === null ? new Promise(resolve => child.once('exit', resolve)) : Promise.resolve()));
    await new Promise(resolve => server.close(resolve));
    for (const key of Object.keys(process.env)) if (!(key in previous)) delete process.env[key];
    Object.assign(process.env, previous);
  }
});
test('real repository: automatic index, RPC symbol retrieval, disk reuse after worker expiry', { skip: !process.env.CODEDB_TEST_BIN }, async () => {
  const root = await mkdtemp(join(process.env.OPENCODE_TEST_TMP ?? tmpdir(), 'codedb-auto-test-'));
  const binary = process.env.CODEDB_TEST_BIN;
  const pool = new RepoPool({ binary, idleMs: 25 });
  try {
    await exec('git', ['init', '-q', root]);
    await writeFile(join(root, 'hello.ts'), 'export function retrievalOracle() { return 42; }\n');
    assert.equal(await pool.root(root), root);
    const first = await pool.use(root, worker => worker.call('tools/call', { name: 'codedb_explain', arguments: { name: 'retrievalOracle' } }));
    assert.equal(first.isError, false);
    assert.match(JSON.stringify(first), /hello\.ts/);
    await delay(60);
    assert.equal(pool.entries.size, 0);
    const { stdout } = await exec(binary, [root, 'status']);
    assert.doesNotMatch(stdout, /not indexed/);
    const second = await pool.use(root, worker => worker.call('tools/call', { name: 'codedb_explain', arguments: { name: 'retrievalOracle' } }));
    assert.match(JSON.stringify(second), /hello\.ts/);
  } finally { pool.close(); await rm(root, { recursive: true, force: true }); }
});

test('a JSON null line is refused -32600 and the gateway keeps serving (#2838)', async () => {
  const child = spawn(process.execPath, [new URL('./auto-mcp.mjs', import.meta.url).pathname], { env: { ...process.env, CODEDB_BIN: '/bin/false' }, stdio: ['pipe', 'pipe', 'pipe'] });
  try {
    const lines = [];
    let buffer = '';
    child.stdout.setEncoding('utf8');
    const gotTwo = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`timed out waiting for two responses, got: ${buffer}`)), 5000);
      child.stdout.on('data', chunk => {
        buffer += chunk;
        while (buffer.includes('\n')) { const [line, ...rest] = buffer.split('\n'); buffer = rest.join('\n'); if (line) lines.push(JSON.parse(line)); }
        if (lines.length >= 2) { clearTimeout(timer); resolve(); }
      });
      child.on('exit', code => { clearTimeout(timer); reject(new Error(`gateway exited (${code}) after ${lines.length} response(s)`)); });
    });
    child.stdin.write('null\n');
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 7, method: 'ping' }) + '\n');
    await gotTwo;
    assert.equal(lines[0].id, null);
    assert.equal(lines[0].error.code, -32600);
    assert.deepEqual(lines[1], { jsonrpc: '2.0', id: 7, result: {} });
  } finally { child.kill('SIGTERM'); }
});

// codedb 0.2.5867 exits with "refusing to index temporary root" for HOME, and the mcpx
// gateway starts this server with cwd=HOME. The stand-in refuses HOME the same way.
test('catalog discovery works when the gateway starts in HOME, which codedb refuses', async () => {
  const home = await realpath(await mkdtemp(join(process.env.OPENCODE_TEST_TMP ?? tmpdir(), 'codedb-auto-home-')));
  const binary = join(home, 'codedb');
  await writeFile(binary, `#!${process.execPath}
if (require('node:fs').realpathSync(process.argv[2]) === ${JSON.stringify(home)}) process.exit(1);
require('node:readline').createInterface({ input: process.stdin }).on('line', line => {
  const request = JSON.parse(line);
  if (request.id === undefined) return;
  const result = request.method === 'tools/list' ? { tools: [{ name: 'codedb_status', inputSchema: { properties: {} } }] } : { instructions: 'fake.' };
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }) + '\\n');
});
`, { mode: 0o755 });
  const env = { ...process.env, HOME: home, CODEDB_BIN: binary };
  delete env.XDG_CACHE_HOME;
  const child = spawn(process.execPath, [fileURLToPath(new URL('./auto-mcp.mjs', import.meta.url))], { cwd: home, env, stdio: ['pipe', 'pipe', 'inherit'] });
  try {
    const answer = new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('no response')), 5000);
      child.stdout.once('data', chunk => { clearTimeout(timer); resolve(JSON.parse(String(chunk).split('\n')[0])); });
    });
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list' }) + '\n');
    assert.deepEqual((await answer).result?.tools.map(tool => tool.name), ['codedb_status']);
  } finally { child.kill('SIGTERM'); await rm(home, { recursive: true, force: true }); }
});
