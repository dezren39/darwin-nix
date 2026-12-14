// Measure generated guidance without starting a server or printing its text.
// SPDX-License-Identifier: MIT OR Apache-2.0
// Run with Bun: OPENCHAMBER_SOURCE=<owned checkout> GUIDANCE_CAPTURE=<private file> bun scripts/context-guidance-budget.mjs
import { pathToFileURL } from 'node:url';
import { join } from 'node:path';
if (process.argv.length !== 2) throw new Error('No positional arguments; configure source/capture paths through the documented environment variables');
if (!process.env.OPENCHAMBER_SOURCE || !process.env.GUIDANCE_CAPTURE) throw new Error('Set source and private capture paths');
const { buildKnowledgeEntries } = await import(pathToFileURL(join(process.env.OPENCHAMBER_SOURCE, 'packages/web/server/lib/session-knowledge/runtime.ts')).href);
const input = { memory: { global: [], project: [] }, linking: true, naming: true, rendering: true, secrets: true };
const before = buildKnowledgeEntries(input)['openchamber.guidance'];
const after = buildKnowledgeEntries({ ...input, operatorChild: true })['openchamber.guidance'];
if (!before || !after || !before.includes('UI blocks:') || after.includes('UI blocks:')) throw new Error('Invalid guidance measurement premise');
await Bun.write(process.env.GUIDANCE_CAPTURE, JSON.stringify({ before, after }));
console.log(JSON.stringify({ before_characters: [...before].length, after_characters: [...after].length, saved_characters: [...before].length - [...after].length }));
