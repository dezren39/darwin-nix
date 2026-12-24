// SPDX-License-Identifier: MIT OR Apache-2.0
// Oracle: first-request identity and config hashes are evidence, not reconstructed defaults.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const dir = mkdtempSync(join(tmpdir(), 'context-diet-capture-'));
const keys = ['CONTEXT_DIET_CAPTURE', 'CONTEXT_DIET_CONFIG', 'CONTEXT_DIET_CUTS', 'CONTEXT_DIET_LIVE', 'OPENCODE_CONFIG_CONTENT'];
const original = Object.fromEntries(keys.map(key => [key, process.env[key]]));
try {
  const config = '{"warming":false}\n';
  const configPath = join(dir, 'config.jsonc');
  writeFileSync(configPath, config);
  process.env.CONTEXT_DIET_CAPTURE = join(dir, 'first');
  process.env.CONTEXT_DIET_CONFIG = configPath;
  process.env.CONTEXT_DIET_CUTS = '0';
  process.env.CONTEXT_DIET_LIVE = '0';
  process.env.OPENCODE_CONFIG_CONTENT = '{"plugins":["probe"]}';
  const hooks = new Map();
  const { default: plugin } = await import('./context-diet-capture/index.ts');
  await plugin.setup({ session: { hook: async (name, callback) => hooks.set(name, callback) }, tool: { list: async () => [] } });
  const model = { providerID: 'github-copilot', id: 'gpt-6.1-sol' };
  hooks.get('context')({ sessionID: 'ses_probe', agent: 'build', model, system: [{ text: 'inert fixture' }],
    messages: [{ role: 'user' }], tools: {} });
  const first = { kind: 'primary', sessionID: 'ses_probe', model,
    request: new Request('https://api.githubcopilot.com/responses', { method: 'POST', body: '{"model":"gpt-6.1-sol"}' }) };
  await hooks.get('http.request')(first);
  assert.equal(first.response.status, 400, 'offline capture deliberately prevents a paid request');
  const measurement = JSON.parse(readFileSync(join(dir, 'first.measurement.json')));
  assert.equal(measurement.agent, 'build');
  assert.equal(measurement.kind, 'primary');
  assert.equal(measurement.freshHistory, true);
  assert.equal(measurement.config.sha256, createHash('sha256').update(config).digest('hex'));
  assert.equal(measurement.config.inlineConfigSha256, createHash('sha256').update(process.env.OPENCODE_CONFIG_CONTENT).digest('hex'));
  assert.equal(JSON.stringify(measurement).includes('"plugins"'), false, 'configuration values are not copied into the manifest');
  await hooks.get('http.request')({ ...first, model: { ...model, id: 'claude-sonnet-5.5' },
    request: new Request('https://api.githubcopilot.com/v1/messages', { method: 'POST', body: '{"model":"claude-sonnet-5.5"}' }) });
  assert.equal(JSON.parse(readFileSync(join(dir, 'first.request.json'))).model, 'gpt-6.1-sol', 'fallback cannot overwrite first wire model');
  assert.equal(JSON.parse(readFileSync(join(dir, 'first.wire.json'))).endpoint, 'https://api.githubcopilot.com/responses');
  // #2828: a second context event cannot overwrite the first baseline.
  hooks.get('context')({ sessionID: 'ses_other', agent: 'other', model,
    system: [{ text: 'later fixture' }], messages: [{ role: 'user' }], tools: {} });
  assert.equal(JSON.parse(readFileSync(join(dir, 'first.context.json'))).sessionID, 'ses_probe');
  assert.equal(JSON.parse(readFileSync(join(dir, 'first.measurement.json'))).agent, 'build');
  // #2828: reusing a prefix with existing outputs is refused at
  // setup, before hooks, and the existing capture is untouched.
  await assert.rejects(
    plugin.setup({ session: { hook: async () => {} }, tool: { list: async () => [] } }),
    /output already exists/);
  assert.equal(JSON.parse(readFileSync(join(dir, 'first.request.json'))).model, 'gpt-6.1-sol');
  // #2828: a symlinked output is refused and its target untouched.
  const victim = join(dir, 'victim.json');
  writeFileSync(victim, 'victim\n');
  symlinkSync(victim, join(dir, 'linked.request.json'));
  process.env.CONTEXT_DIET_CAPTURE = join(dir, 'linked');
  await assert.rejects(
    plugin.setup({ session: { hook: async () => {} }, tool: { list: async () => [] } }),
    /output already exists/);
  assert.equal(readFileSync(victim, 'utf8'), 'victim\n');
  console.log('PASS: sanitized config hashes, agent/kind/fresh-history evidence and first-request capture');
} finally {
  for (const [key, value] of Object.entries(original)) {
    if (value === undefined) delete process.env[key]; else process.env[key] = value;
  }
  rmSync(dir, { recursive: true, force: true });
}
