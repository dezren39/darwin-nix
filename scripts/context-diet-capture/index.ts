// Capture only the first primary request of a fresh standalone diagnostic session.
// SPDX-License-Identifier: MIT OR Apache-2.0
// No auth headers or raw prompts are printed. Set CONTEXT_DIET_CAPTURE to a private
// absolute path prefix. Offline by default: the HTTP hook returns a deliberate 400.
// CONTEXT_DIET_CUTS=1 tests this worktree's cuts; TOOL_DEFINITIONS_DIR points at its assets.
// CONTEXT_DIET_LIVE=1 permits the real provider request for a token receipt.
// Offline 400s can trigger model failover; only the FIRST request is a baseline.
import { lstatSync, readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { homedir } from 'node:os';
import cuts from '../../plugins/tool-definitions.ts';

export default { id: 'context-diet-capture', async setup(ctx: any) {
  const path = process.env.CONTEXT_DIET_CAPTURE;
  if (!path?.startsWith('/')) throw new Error('CONTEXT_DIET_CAPTURE requires an absolute private output prefix');
  // Fresh prefix only (#2828): mode 0o600 applies only on creation,
  // so writing over a pre-existing capture file kept its old
  // permissions and truncated it, and a symlinked output was
  // followed into its target. Refuse any existing output (lstat,
  // so a dangling symlink counts) before registering hooks, and
  // write exclusively below so a race cannot reopen the hole.
  for (const suffix of ['.context.json', '.measurement.json', '.request.json', '.wire.json', '.registry.json']) {
    try { lstatSync(path + suffix); } catch (err: any) {
      if (err?.code === 'ENOENT') continue;
      throw err;
    }
    throw new Error(`CONTEXT_DIET_CAPTURE output already exists: ${path + suffix}; choose a fresh prefix`);
  }
  const writePrivate = (suffix: string, data: string) =>
    writeFileSync(path + suffix, data, { mode: 0o600, flag: 'wx' });
  if (process.env.CONTEXT_DIET_CUTS === '1') await cuts.setup(ctx);
  const configPath = process.env.CONTEXT_DIET_CONFIG ?? `${homedir()}/.config/opencode/opencode.jsonc`;
  const sha256 = (text: string) => createHash('sha256').update(text).digest('hex');
  const config = { path: configPath, observedAt: Date.now(), observation: 'file bytes at plugin setup, not an engine-resolved config snapshot', sha256: sha256(readFileSync(configPath, 'utf8')),
    inlineConfigSha256: process.env.OPENCODE_CONFIG_CONTENT === undefined ? null : sha256(process.env.OPENCODE_CONFIG_CONTENT) };
  let captured = false;
  let contextCaptured = false;
  await ctx.session.hook('context', (event: any) => {
    // Claim the first context synchronously (#2828): a second
    // context event (failover/retry) must not overwrite the
    // first-request baseline before the http hook runs.
    if (contextCaptured) return;
    contextCaptured = true;
    writePrivate('.context.json', JSON.stringify({ sessionID: event.sessionID, model: event.model, system: event.system, tools: event.tools }));
    writePrivate('.measurement.json', JSON.stringify({ sessionID: event.sessionID, agent: event.agent,
      kind: 'primary', freshHistory: event.messages.length === 1 && event.messages[0]?.role === 'user',
      messageCount: event.messages.length, config, cuts: process.env.CONTEXT_DIET_CUTS === '1',
      live: process.env.CONTEXT_DIET_LIVE === '1' }));
  });
  await ctx.session.hook('title', (event: any) => { event.result = 'Context diet probe'; });
  await ctx.session.hook('http.request', async (event: any) => {
    if (event.kind !== 'primary') return;
    // Claim before any await (#2828): two concurrent primary
    // requests both used to pass the !captured check while the
    // first was cloning its body, and the later overwrote the
    // first-request baseline.
    const first = !captured;
    if (first) captured = true;
    if (first) {
      writePrivate('.request.json', await event.request.clone().text());
      const url = new URL(event.request.url);
      writePrivate('.wire.json', JSON.stringify({ sessionID: event.sessionID, model: event.model, kind: event.kind, endpoint: url.origin + url.pathname }));
      const registry = await ctx.tool.list();
      writePrivate('.registry.json', JSON.stringify(registry.map((tool: any) => ({ id: tool.id, options: tool.options }))));
    }
    if (process.env.CONTEXT_DIET_LIVE === '1') return;
    event.response = new Response(JSON.stringify({ error: { message: 'Context diet capture complete; deliberate offline stop', type: 'invalid_request_error' } }),
      { status: 400, headers: { 'content-type': 'application/json' } });
  });
} };
