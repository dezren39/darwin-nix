// SPDX-License-Identifier: MIT OR Apache-2.0
// Capture Code Mode's real catalog, compare lexical vs Arctic on recorded queries.
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { createHash } from 'node:crypto';
import { resolve, join } from 'node:path';
import { RepoPool } from '../pkgs/codedb/auto-mcp.mjs';
const exec = promisify(execFile);
const dir = resolve('.retrieval-bench');
await mkdir(dir, { recursive: true });
const queries = [
  ['openchamber session send', 'tools.openchamber'],
  ['datadog metrics query', 'datadog'],
  ['session.create', 'tools.openchamber'],
  ['openchamber session', 'tools.openchamber'],
  ['session create ownWork', 'tools.openchamber'],
  ['models list', 'tools.openchamber'],
  ['switch model session', 'tools.openchamber'],
  ['openchamber', 'tools.openchamber'],
  ['wait', 'tools.openchamber'],
  ['openchamber session.create ownWork model directory prompt', 'tools.openchamber'],
];
export { queries };
if (process.argv[2] === 'capture') {
  // Read only this session's tagged public tool-catalog receipt, never arbitrary prompts.
  const session = process.argv[3];
  if (!session?.startsWith('ses_')) throw new Error('capture requires the session that returned retrievalCatalogCapture');
  const python = `import sqlite3,json,sys,os
c=sqlite3.connect('file:'+os.path.expanduser('~/.local/share/opencode/opencode.db')+'?mode=ro',uri=True)
for (raw,) in c.execute('select data from session_part where session_id=? and type=? order by time_created desc limit 100',(sys.argv[1],'tool')):
 d=json.loads(raw)
 for part in d.get('state',{}).get('content',[]):
  text=part.get('text','')
  if text.startswith('{\"retrievalCatalogCapture\":true,'):
   print(text);sys.exit(0)
sys.exit('No tagged catalog receipt in this session')`;
  const { stdout } = await exec('python3', ['-I', '-c', python, session], { maxBuffer: 4 * 1024 * 1024 });
  const body = JSON.parse(stdout);
  await writeFile(join(dir, 'catalog.json'), JSON.stringify(body));
  console.log(JSON.stringify({ catalog: body.catalog.length, queries: body.baseline.length }));
} else {
  const queryMode = process.argv[2] === 'query';
  const question = process.argv.slice(3).join(' ');
  if (queryMode && !question) throw new Error('query requires a question');
  const capture = queryMode ? { catalog: [], baseline: [] } : JSON.parse(await readFile(join(dir, 'catalog.json'), 'utf8'));
  const mcp = queryMode ? [] : JSON.parse((await exec('mcpx', ['--json', 'search', '--search-limit', '1000', ''], { maxBuffer: 16 * 1024 * 1024 })).stdout);
  const corpus = [];
  const add = (id, text) => { for (let offset = 0; offset < text.length; offset += 2000) corpus.push({ id, text: id + '\n' + text.slice(offset, offset + 2000) }); };
  capture.catalog.forEach(x => add(x.path, x.description));
  for (const x of mcp) if (!corpus.some(y => y.id === 'tools.' + x.function)) add('tools.' + x.function, x.description);
  // Local tracked documentation only: do not embed logs, home config, or secrets.
  const documentFiles = new Map();
  for (const folder of ['instructions', '.agents/skills', 'docs']) {
    const paths = await exec('git', ['ls-files', folder], { maxBuffer: 4 * 1024 * 1024 });
    for (const file of paths.stdout.trim().split('\n').filter(x => /\.(md|json)$/.test(x))) {
      const text = await readFile(file, 'utf8');
      documentFiles.set(file, text);
      for (let offset = 0; offset < text.length; offset += 2000) corpus.push({ id: `${file}:${offset}`, text: file + '\n' + text.slice(offset, offset + 2000) });
    }
  }
  for (const file of ['mcpx.config.nix', 'pkgs/codedb/package.nix', 'pkgs/codedb/auto-mcp.mjs', 'opencode-global.jsonc']) {
    const text = await readFile(file, 'utf8');
    documentFiles.set(file, text);
    for (let offset = 0; offset < text.length; offset += 2000) corpus.push({ id: `${file}:${offset}`, text: file + '\n' + text.slice(offset, offset + 2000) });
  }
  const model = 'local-embed/snowflake-arctic-embed-m-v2.0';
  const cachePath = join(dir, 'vectors.json');
  let cache = {}; try { cache = JSON.parse(await readFile(cachePath, 'utf8')); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  const key = text => createHash('sha256').update(model + '\n256\n' + text).digest('hex');
  const runtime = process.env.ARCTIC_RUNTIME_DIR;
  // The fixed installed wrapper supplies its runtime. This override is for
  // isolated testing before the operator activates the new package.
  const env = runtime ? { ...process.env, DYLD_LIBRARY_PATH: runtime } : { ...process.env };
  const embed = async texts => {
    const vectors = [];
    for (let offset = 0; offset < texts.length; offset += 12) {
      const batch = texts.slice(offset, offset + 12);
      const missing = [...new Set(batch.filter(x => !cache[key(x)]))];
      if (missing.length) {
        const start = performance.now();
        const { stdout } = await exec('opencode', ['--standalone', 'api', 'post', '/v1/embeddings', '--data', JSON.stringify({ model, input: missing, dimensions: 256 })], { env, timeout: 120000, maxBuffer: 4 * 1024 * 1024 }).catch(error => { throw new Error(`Arctic batch ${offset} exited ${error.code}: ${error.stderr?.slice(-500) ?? error.message}`); });
        const result = JSON.parse(stdout);
        if (result.data?.length !== missing.length) throw new Error('Embedding response count mismatch');
        for (const row of result.data) { if (row.embedding.length !== 256 || !row.embedding.every(Number.isFinite)) throw new Error('Invalid vector'); cache[key(missing[row.index])] = row.embedding; }
        await writeFile(cachePath, JSON.stringify(cache));
        console.log(JSON.stringify({ embedded: offset + batch.length, total: texts.length, batchMs: Math.round(performance.now() - start) }));
      }
      vectors.push(...batch.map(x => cache[key(x)]));
    }
    return vectors;
  };
  const start = performance.now();
  const vectors = await embed(corpus.map(x => x.text));
  const dot = (a, b) => a.reduce((sum, x, index) => sum + x * b[index], 0);
  if (queryMode) {
    const [vector] = await embed(['query: ' + question]);
    const best = new Map();
    corpus.forEach((x, index) => { const id = x.id.replace(/:\d+$/, ''); const score = dot(vector, vectors[index]); if (score > (best.get(id)?.score ?? -Infinity)) best.set(id, { path: id, score, excerpt: x.text.slice(0, 500) }); });
    console.log(JSON.stringify({ question, model, matches: [...best.values()].sort((a, b) => b.score - a.score).slice(0, 3) }, null, 2));
    process.exit(0); // No server: inference subprocesses ended before returning.
  }
  const queryVectors = await embed(queries.map(([query]) => 'query: ' + query));
  const results = queries.map(([query, expected], index) => {
    const lexicalRanks = capture.baseline.find(x => x.query === query)?.paths ?? [];
    const lexical = lexicalRanks.slice(0, 3);
    const scores = new Map();
    corpus.forEach((x, i) => scores.set(x.id, Math.max(scores.get(x.id) ?? -Infinity, dot(queryVectors[index], vectors[i]))));
    const ranked = [...scores].map(([id, score]) => ({ id, score })).sort((a, b) => b.score - a.score);
    const semantic = ranked.slice(0, 3).map(x => x.id);
    const bm = new Map(lexicalRanks.map((id, rank) => [id, 1 / (61 + rank)]));
    ranked.forEach((x, rank) => bm.set(x.id, (bm.get(x.id) ?? 0) + 1 / (61 + rank)));
    const hybrid = [...bm].sort((a, b) => b[1] - a[1]).slice(0, 3).map(x => x[0]);
    // Bare "wait" is intentionally underspecified; both native wait surfaces
    // implement it. "switch model session" has an explicit native tool.
    const hit = paths => paths.some(x => query === 'wait' ? ['tools.github.wait', 'tools.comms.msg', 'tools.openchamber'].includes(x) : query === 'switch model session' ? ['tools.opencode.session_switch_model', 'tools.openchamber'].includes(x) : expected === 'datadog' ? /tools\.datadog\.(query_metrics|list_metrics|search_metrics|.*metrics.*)/.test(x) : x === expected);
    return { query, expected, lexical, semantic, hybrid, lexicalHit: hit(lexical), semanticHit: hit(semantic), hybridHit: hit(hybrid) };
  });
  const documentQueries = [
    ['global model routing pools copilot default', 'opencode-global.jsonc'],
    ['Durable isolated worktrees', 'instructions/worktrees.md'],
    ['anything persistent like codedb should have a way to shutdown when inactive for a certain time and restart reuse when called again', 'pkgs/codedb/auto-mcp.mjs'],
  ];
  const documentVectors = await embed(documentQueries.map(([query]) => 'query: ' + query));
  // Give CodeDB exactly the same document/code candidate set, excluding this
  // benchmark's own query strings. The fixture is durable, not a temporary root.
  const documentRoot = join(dir, 'document-corpus');
  await mkdir(documentRoot, { recursive: true });
  await exec('git', ['init', '-q', documentRoot]);
  for (const [file, text] of documentFiles) { const destination = join(documentRoot, file); await mkdir(resolve(destination, '..'), { recursive: true }); await writeFile(destination, text); }
  const binary = process.env.CODEDB_BIN ?? '/run/current-system/sw/bin/codedb';
  await exec(binary, [documentRoot, 'reindex'], { maxBuffer: 4 * 1024 * 1024 });
  const pool = new RepoPool({ binary });
  const documentResults = [];
  try {
    for (const [index, [query, expected]] of documentQueries.entries()) {
      const response = await pool.use(documentRoot, worker => worker.call('tools/call', { name: 'codedb_context', arguments: { task: query, semantic: 'local', format: 'json', max_tokens: 2000 } }));
      if (response.isError) throw new Error('CodeDB local document baseline failed');
      const context = JSON.parse(response.content[0].text);
      const lexical = (context.sections.find(x => x.id === 'most_relevant_files')?.items ?? []).slice(0, 3).map(x => x.path);
      const scores = new Map();
      corpus.forEach((x, i) => { if (!x.id.startsWith('tools.')) { const id = x.id.replace(/:\d+$/, ''); scores.set(id, Math.max(scores.get(id) ?? -Infinity, dot(documentVectors[index], vectors[i]))); } });
      const semantic = [...scores].sort((a, b) => b[1] - a[1]).slice(0, 3).map(x => x[0]);
      documentResults.push({ query, expected, lexical, semantic, lexicalHit: lexical.includes(expected), semanticHit: semantic.includes(expected) });
    }
  } finally {
    const workers = [...pool.entries.values()].map(entry => entry.worker?.child).filter(Boolean);
    pool.close();
    await Promise.all(workers.map(child => child.exitCode === null ? new Promise(resolve => child.once('exit', resolve)) : Promise.resolve()));
  }
  const report = { model, dimensions: 256, corpus: corpus.length, codeModeTools: capture.catalog.length, mcpTools: mcp.length, queries: queries.length, seconds: (performance.now() - start) / 1000, lexicalHits: results.filter(x => x.lexicalHit).length, semanticHits: results.filter(x => x.semanticHit).length, hybridHits: results.filter(x => x.hybridHit).length, results, documentQueries: documentQueries.length, documentLexicalHits: documentResults.filter(x => x.lexicalHit).length, documentSemanticHits: documentResults.filter(x => x.semanticHit).length, documentResults };
  report.documentFiles = documentFiles.size;
  report.method = 'Ten literal queries captured from Lead/lane recent session logs; CodeMode live BM25 baseline. Arctic ranks an expanded catalog, so the Datadog gain also reflects discovery scope. Document baseline uses an identical durable candidate fixture. Bare wait and native model switch have documented alternate valid tools. This is a small test, not a production-quality estimate.';
  await writeFile(process.env.RETRIEVAL_REPORT ?? join(dir, 'results.json'), JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report, null, 2));
}
