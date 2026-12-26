// SPDX-License-Identifier: MIT OR Apache-2.0
// Run with Bun: the real ranker, captured path/description fields; no schema-name fields.
import { readFile } from 'node:fs/promises';
const file = process.env.CODEMODE_RUNTIME_SOURCE;
if (!file) throw new Error('Set CODEMODE_RUNTIME_SOURCE to packages/codemode/src/codemode/tool-runtime.ts');
const source = await readFile(file, 'utf8');
const start = source.indexOf('type SearchField = ');
const end = source.indexOf('// Each tool by its path', start);
if (start < 0 || end <= start) throw new Error('Ranker source boundaries changed');
const pure = source.slice(start, end) + '\nconst compareText = (left, right) => left < right ? -1 : left > right ? 1 : 0;\nexport { rank, splitWords };';
const js = new Bun.Transpiler({ loader: 'ts' }).transformSync(pure);
const { rank, splitWords } = new Function(js.replace('export { rank, splitWords };', 'return { rank, splitWords };'))();
const capture = JSON.parse(await readFile('.retrieval-bench/catalog.json', 'utf8'));
const keywords = 'OpenChamber projects, sessions, worktrees, model/provider discovery (models.list, models.search), and background waits (wait.start).';
const run = changed => {
  const entries = capture.catalog.map((tool, position) => {
    const path = tool.path.replace(/^tools\./, '');
    const parts = path.split('.');
    const name = parts.at(-1);
    const description = changed && tool.path === 'tools.openchamber' ? keywords + tool.description.slice(tool.description.indexOf('. ') + 1) : tool.description;
    return { position, nameLength: splitWords(name).length, description: { path: tool.path, description }, text: () => ({ namespace: parts.slice(0, -1), name: [name], description: [description], parameters: [], namespaceDescription: [] }) };
  });
  return capture.baseline.map(({ query }) => ({ query, top3: rank(entries, query, entries).slice(0, 3).map(x => x.description.path) }));
};
const hit = ({ query, top3 }) => query === 'datadog metrics query' ? top3.some(x => x.startsWith('tools.datadog.')) : query === 'wait' ? top3.some(x => ['tools.github.wait', 'tools.comms.msg', 'tools.openchamber'].includes(x)) : query === 'switch model session' ? top3.some(x => ['tools.opencode.session_switch_model', 'tools.openchamber'].includes(x)) : top3.includes('tools.openchamber');
const before = run(false), after = run(true);
console.log(JSON.stringify({ source: file, corpus: capture.catalog.length, queries: before.length, beforeHits: before.filter(hit).length, afterHits: after.filter(hit).length, note: 'Isolated path/description BM25 comparison; schema-name and namespace-description fields omitted. Not a live-server after measurement.', before, after }, null, 2));
