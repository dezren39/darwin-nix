// Capture only the first primary request of a fresh standalone diagnostic session.
// SPDX-License-Identifier: MIT OR Apache-2.0
// No auth headers or raw prompts are printed. Set CONTEXT_DIET_CAPTURE to a private
// absolute path prefix. Offline by default: the HTTP hook returns a deliberate 400.
// CONTEXT_DIET_CUTS=1 tests this worktree's cuts; TOOL_DEFINITIONS_DIR points at its assets.
// CONTEXT_DIET_LIVE=1 permits the real provider request for a token receipt.
// Offline 400s can trigger model failover; only the FIRST request is a baseline.
import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { homedir } from 'node:os';
import cuts from '../../plugins/tool-definitions.ts';

export default { id: 'context-diet-capture', async setup(ctx: any) {
  const path = process.env.CONTEXT_DIET_CAPTURE;
  if (!path?.startsWith('/')) throw new Error('CONTEXT_DIET_CAPTURE requires an absolute private output prefix');
  if (process.env.CONTEXT_DIET_CUTS === '1') await cuts.setup(ctx);
  const configPath = process.env.CONTEXT_DIET_CONFIG ?? `${homedir()}/.config/opencode/opencode.jsonc`;
  const sha256 = (text: string) => createHash('sha256').update(text).digest('hex');
  const config = { path: configPath, observedAt: Date.now(), observation: 'file bytes at plugin setup, not an engine-resolved config snapshot', sha256: sha256(readFileSync(configPath, 'utf8')),
    inlineConfigSha256: process.env.OPENCODE_CONFIG_CONTENT === undefined ? null : sha256(process.env.OPENCODE_CONFIG_CONTENT) };
  let captured = false;
  await ctx.session.hook('context', (event: any) => {
    if (captured) return;
    writeFileSync(path + '.context.json', JSON.stringify({ sessionID: event.sessionID, model: event.model, system: event.system, tools: event.tools }), { mode: 0o600 });
    writeFileSync(path + '.measurement.json', JSON.stringify({ sessionID: event.sessionID, agent: event.agent,
      kind: 'primary', freshHistory: event.messages.length === 1 && event.messages[0]?.role === 'user',
      messageCount: event.messages.length, config, cuts: process.env.CONTEXT_DIET_CUTS === '1',
      live: process.env.CONTEXT_DIET_LIVE === '1' }), { mode: 0o600 });
  });
  await ctx.session.hook('title', (event: any) => { event.result = 'Context diet probe'; });
  await ctx.session.hook('http.request', async (event: any) => {
    if (event.kind !== 'primary') return;
    if (!captured) {
      writeFileSync(path + '.request.json', await event.request.clone().text(), { mode: 0o600 });
      const url = new URL(event.request.url);
      writeFileSync(path + '.wire.json', JSON.stringify({ sessionID: event.sessionID, model: event.model, kind: event.kind, endpoint: url.origin + url.pathname }), { mode: 0o600 });
      const registry = await ctx.tool.list();
      writeFileSync(path + '.registry.json', JSON.stringify(registry.map((tool: any) => ({ id: tool.id, options: tool.options }))), { mode: 0o600 });
      captured = true;
    }
    if (process.env.CONTEXT_DIET_LIVE === '1') return;
    event.response = new Response(JSON.stringify({ error: { message: 'Context diet capture complete; deliberate offline stop', type: 'invalid_request_error' } }),
      { status: 400, headers: { 'content-type': 'application/json' } });
  });
} };
