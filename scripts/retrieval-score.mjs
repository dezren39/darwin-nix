// SPDX-License-Identifier: MIT OR Apache-2.0
// Bun runs the exact lexical ranker over a pre-frozen local evidence set.
import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
const base = '.retrieval-rerun/';
const text = await readFile(base + 'dataset.json', 'utf8');
const dataset = JSON.parse(text);
const frozen = JSON.parse(await readFile(base + 'freeze-summary.json', 'utf8'));
const hash = value => createHash('sha256').update(value).digest('hex');
if (hash(text) !== frozen.datasetSha256) throw Error('Frozen dataset fingerprint mismatch');
for (const corpus of ['tools', 'documents']) if (dataset.queries[corpus].length < 100 || new Set(dataset.queries[corpus].map(x => x.session)).size < 20) throw Error('Pre-registered minimum not met');
const sourcePath = process.env.CODEMODE_RUNTIME_SOURCE;
if (!sourcePath) throw Error('Set CODEMODE_RUNTIME_SOURCE to the actual tool-runtime.ts');
const source = await readFile(sourcePath, 'utf8');
const start = source.indexOf('type SearchField = '), end = source.indexOf('// Each tool by its path', start);
if (start < 0 || end <= start) throw Error('Ranker source boundaries changed');
let ranker = source.slice(start, end);
const finalMap = '.map(({ entry }) => entry)';
if (ranker.split(finalMap).length !== 2) throw Error('Rank score extraction premise changed');
ranker = ranker.replace(finalMap, '.map(({ entry, score }) => ({ entry, score }))');
const js = new Bun.Transpiler({ loader: 'ts' }).transformSync(ranker + '\nconst compareText = (a,b) => a < b ? -1 : a > b ? 1 : 0;\nexport { rank, splitWords };');
const { rank, splitWords } = new Function(js.replace('export { rank, splitWords };', 'return { rank, splitWords };'))();
const prepare = (items, corpus) => items.map((item, position) => {
  const segments = (item.relative ?? item.path).split(corpus === 'tools' ? '.' : '/');
  const name = segments.at(-1);
  const fields = corpus === 'tools' ? {
    namespace: segments.slice(0, -1), name: [name], description: [item.description], parameters: item.parameters ?? [], namespaceDescription: [],
  } : {
    namespace: [item.scope, ...segments.slice(0, -1)], name: [name], description: [item.text], parameters: [], namespaceDescription: [],
  };
  return { position, id: item.id, scope: item.scope, kind: item.kind, path: item.path, nameLength: splitWords(name).length, description: { path: item.id }, text: () => fields };
});
const rss = () => Number(execFileSync('/bin/ps', ['-o', 'rss=', '-p', String(process.pid)], { encoding: 'utf8' }).trim()) * 1024;
const initialRss = rss();
const result = { datasetSha256: frozen.datasetSha256, protocolSha256: dataset.protocolSha256, sourcePath, sourceSha256: hash(source), method: 'BM25', repeats: 10, corpora: {}, resources: {} };
for (const corpus of ['tools', 'documents']) {
  const before = rss(), began = performance.now();
  const entries = prepare(dataset[corpus], corpus);
  const queries = dataset.queries[corpus];
  const cold = [], warm = [], cases = [];
  const filter = row => entries.filter(item => corpus === 'documents' ? item.scope === row.scope : row.source === 'skill' ? item.kind === 'skill' : item.kind === 'tool' && (!row.scope || item.path === row.scope.replace(/^tools\./, '') || item.path.startsWith(row.scope.replace(/^tools\./, '') + '.')));
  for (const row of queries) {
    const candidates = filter(row);
    if (!candidates.some(x => x.id === row.gold)) throw Error('Frozen gold not in query scope');
    const t = performance.now(), ranked = rank(candidates, row.query, entries).filter(x => x.entry && x.score > 0);
    cold.push(performance.now() - t);
    cases.push({ session: row.session, selection: row.selection, source: row.source, gold: row.gold, scores: ranked.map(x => [x.entry.id, x.score]) });
  }
  const indexedRss = rss();
  for (let repeat = 0; repeat < 10; repeat++) for (const row of queries) {
    const candidates = filter(row), t = performance.now();
    rank(candidates, row.query, entries);
    warm.push(performance.now() - t);
  }
  const percentile = (values, p) => [...values].sort((a,b) => a-b)[Math.min(values.length-1, Math.floor(p*(values.length-1)))];
  result.corpora[corpus] = cases;
  result.resources[corpus] = { queries: cases.length, candidates: entries.length, preparationAndColdMs: performance.now() - began - warm.reduce((a,b)=>a+b,0), firstPassMedianMs: percentile(cold,.5), firstPassP95Ms: percentile(cold,.95), warmMedianMs: percentile(warm,.5), warmP95Ms: percentile(warm,.95), rssBeforeBytes: before, rssIndexedBytes: indexedRss, rssAfterBytes: rss() };
}
result.initialRssBytes = initialRss;
await writeFile(base + 'bm25-scores.json', JSON.stringify(result));
console.log(JSON.stringify({ datasetSha256: result.datasetSha256, sourceSha256: result.sourceSha256, method: result.method, resources: result.resources }, null, 2));
