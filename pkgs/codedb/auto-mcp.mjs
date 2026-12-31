// SPDX-License-Identifier: MIT OR Apache-2.0
// Lazy per-repository CodeDB: disk snapshots survive, idle MCP workers do not.
import { spawn, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { mkdir, realpath } from 'node:fs/promises';
import { homedir } from 'node:os';
import { createInterface } from 'node:readline';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
const exec = promisify(execFile);

export class RpcWorker {
  constructor(binary, root, timeoutMs = 120000) {
    this.pending = new Map();
    this.dead = null;
    this.next = 0;
    this.child = spawn(binary, [root, 'mcp'], { stdio: ['pipe', 'pipe', 'inherit'], env: { ...process.env, CODEDB_NO_TELEMETRY: '1', CODEDB_LAZY_MCP: '1' } });
    const lines = createInterface({ input: this.child.stdout });
    lines.on('line', line => {
      try {
        const response = JSON.parse(line);
        const pending = this.pending.get(response.id);
        if (!pending) return;
        this.pending.delete(response.id);
        clearTimeout(pending.timer);
        response.error ? pending.reject(new Error(response.error.message)) : pending.resolve(response.result);
      } catch (error) { this.fail(error); }
    });
    this.child.on('error', error => this.fail(error));
    this.child.on('exit', () => this.fail(new Error('codedb MCP worker exited')));
    this.child.stdin.on('error', error => this.fail(error));
    this.timeoutMs = timeoutMs;
    this.ready = this.call('initialize', { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'codedb-auto', version: '1' } }).then(result => {
      this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
      return result;
    });
  }
  fail(error) {
    // Terminal (#2773): remember the first failure so a later call --
    // e.g. the next pool request after the worker died while idle --
    // rejects at once with the exit error instead of writing to a dead
    // stdin and waiting out the full call timeout.
    if (!this.dead) this.dead = error;
    for (const pending of this.pending.values()) { clearTimeout(pending.timer); pending.reject(error); }
    this.pending.clear();
  }
  call(method, params) {
    if (this.dead) return Promise.reject(this.dead);
    return new Promise((resolve, reject) => {
      const id = ++this.next;
      const timer = setTimeout(() => { this.pending.delete(id); reject(new Error(`codedb ${method} timed out`)); this.close(); }, this.timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    });
  }
  close() { this.fail(new Error('codedb MCP worker stopped')); this.child.kill('SIGTERM'); }
}

export class RepoPool {
  constructor({ binary, idleMs = 300000, run = exec, worker = root => new RpcWorker(binary, root), canonical = realpath, maxWorkers = 2 }) {
    if (!Number.isSafeInteger(idleMs) || idleMs <= 0) throw new Error('CODEDB_IDLE_MS must be a positive integer');
    // Same guard for the pool bound (#2745): entries.size >= NaN is
    // always false, so an unvalidated maxWorkers could unbound the
    // pool, and 0/negative wedges every new root as busy forever.
    if (!Number.isSafeInteger(maxWorkers) || maxWorkers <= 0) throw new Error('maxWorkers must be a positive integer');
    this.options = { binary, idleMs, run, worker, canonical, maxWorkers };
    this.entries = new Map();
    this.closed = false;
  }
  async root(project) {
    const { run, canonical } = this.options;
    const requested = await canonical(resolve(project ?? process.cwd()));
    // A repository boundary prevents accidentally indexing HOME or all of ~/git.
    const { stdout } = await run('git', ['-C', requested, 'rev-parse', '--show-toplevel']);
    return canonical(stdout.trim());
  }
  async use(root, fn) {
    if (this.closed) throw new Error('codedb pool is closed');
    let entry = this.entries.get(root);
    if (!entry) {
      // Never evict an active request. Reject excess active roots rather than growing unbounded.
      if (this.entries.size >= this.options.maxWorkers) {
        const idle = [...this.entries].find(([, value]) => value.busy === 0);
        if (!idle) throw new Error('codedb is busy in other repositories; retry after a request finishes');
        this.drop(...idle);
      }
      entry = { busy: 0, timer: undefined, worker: undefined, ready: undefined };
      this.entries.set(root, entry);
      entry.ready = (async () => {
        const { stdout } = await this.options.run(this.options.binary, [root, 'status'], { env: { ...process.env, CODEDB_NO_TELEMETRY: '1' }, maxBuffer: 1024 * 1024 });
        if (stdout.includes('not indexed')) {
          await this.options.run(this.options.binary, [root, 'reindex'], { env: { ...process.env, CODEDB_NO_TELEMETRY: '1' }, timeout: 120000, maxBuffer: 4 * 1024 * 1024 });
        }
        if (this.closed) throw new Error('codedb pool is closed');
        entry.worker = this.options.worker(root);
        await entry.worker.ready;
        return entry.worker;
      })();
    }
    clearTimeout(entry.timer);
    entry.busy++;
    try { return await fn(await entry.ready); }
    catch (error) { this.drop(root, entry); throw error; }
    finally {
      entry.busy--;
      if (entry.busy === 0 && this.entries.get(root) === entry) {
        entry.timer = setTimeout(() => this.drop(root, entry), this.options.idleMs);
        entry.timer.unref?.();
      }
    }
  }
  drop(root, entry) {
    clearTimeout(entry.timer);
    entry.worker?.close();
    if (this.entries.get(root) === entry) this.entries.delete(root);
  }
  close() { this.closed = true; for (const [root, entry] of this.entries) this.drop(root, entry); }
}

export function argumentsForRepo(params) {
  const args = { ...params.arguments };
  delete args.project;
  // Local-only is the default: upstream hybrid may send source snippets off-device.
  // A caller must explicitly choose hybrid to opt into that privacy boundary.
  // Only the exact enum values pass through (#2792): semantic null/""/garbage
  // used to forward verbatim, and upstream reads an unrecognized mode as its
  // hybrid default — a privacy-boundary bypass, not an explicit opt-in.
  if (params.name === 'codedb_context' && args.semantic !== 'local' && args.semantic !== 'hybrid') args.semantic = 'local';
  return args;
}

export async function serve(binary = process.env.CODEDB_BIN ?? '/run/current-system/sw/bin/codedb') {
  const pool = new RepoPool({ binary, idleMs: Number(process.env.CODEDB_IDLE_MS ?? 300000) });
  // Catalog discovery does not index any filesystem. Stop this metadata-only worker immediately.
  let metadata;
  const catalog = async () => {
    if (!metadata) metadata = (async () => {
      // Not process.cwd(): the gateway starts in HOME, which codedb refuses as a root.
      const root = join(process.env.XDG_CACHE_HOME || join(homedir(), '.cache'), 'codedb-mcp-auto', 'catalog');
      await mkdir(root, { recursive: true });
      const worker = new RpcWorker(binary, root);
      try {
        const init = await worker.ready;
        const tools = await worker.call('tools/list', {});
        for (const tool of tools.tools) {
          if (tool.inputSchema.properties.project) tool.inputSchema.properties.project.description = 'Git repository directory; automatically indexed on first use. Required when the gateway cwd is not in your repository.';
          if (tool.name !== 'codedb_context') continue;
          tool.description = 'Task neighborhood, local-only by default. Explicit semantic=hybrid opts into sending bounded source snippets to the embedding provider. max_tokens caps output.';
          tool.inputSchema.properties.semantic = { type: 'string', enum: ['local', 'hybrid'], default: 'local', description: 'Local-only by default. hybrid explicitly permits remote embedding of bounded source snippets.' };
        }
        return { init, tools };
      }
      finally { worker.close(); }
    })().catch(error => { metadata = undefined; throw error; });
    return metadata;
  };
  const lines = createInterface({ input: process.stdin });
  const output = response => process.stdout.write(JSON.stringify(response) + '\n');
  const handle = async request => {
    if (request.id === undefined) return;
    try {
      let result;
      if (request.method === 'initialize') {
        const { init } = await catalog();
        result = { ...init, instructions: init.instructions + ' Pass project for the repository; its index is built automatically on first use. Context retrieval is local-only unless semantic=hybrid explicitly opts into remote snippet embedding. Workers stop after five idle minutes and reuse disk snapshots next time.' };
      } else if (request.method === 'tools/list') result = (await catalog()).tools;
      else if (request.method === 'ping') result = {};
      else if (request.method === 'tools/call') {
        const root = await pool.root(request.params?.arguments?.project);
        const args = argumentsForRepo(request.params);
        result = await pool.use(root, worker => worker.call('tools/call', { ...request.params, arguments: args }));
      } else throw new Error(`Unsupported MCP method: ${request.method}`);
      output({ jsonrpc: '2.0', id: request.id, result });
    } catch (error) {
      if (request.method === 'tools/call') output({ jsonrpc: '2.0', id: request.id, result: { isError: true, content: [{ type: 'text', text: `codedb-auto: ${error.message}. Pass project as a Git repository directory.` }] } });
      else output({ jsonrpc: '2.0', id: request.id, error: { code: -32603, message: error.message } });
    }
  };
  const active = new Set();
  lines.on('line', line => {
    let request;
    try { request = JSON.parse(line); } catch { output({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Invalid JSON' } }); return; }
    // Valid JSON is not necessarily a request (#2838): a bare null (or
    // number/string/array) reached handle(), whose request.id access
    // threw outside its try and killed the gateway on an unhandled
    // rejection. Refuse non-object requests in band and keep serving.
    if (!request || typeof request !== 'object' || Array.isArray(request)) { output({ jsonrpc: '2.0', id: null, error: { code: -32600, message: 'Invalid Request' } }); return; }
    const task = handle(request);
    active.add(task);
    task.finally(() => active.delete(task));
  });
  lines.on('close', async () => { await Promise.allSettled(active); pool.close(); });
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => { pool.close(); lines.close(); process.stdin.destroy(); });
}
if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) await serve();
