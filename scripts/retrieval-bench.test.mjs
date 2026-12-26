// SPDX-License-Identifier: MIT OR Apache-2.0
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, rm } from 'node:fs/promises';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { resolve, join } from 'node:path';
import { tmpdir } from 'node:os';
const exec = promisify(execFile);
test('document query needs no catalog capture or MCP daemon; returns local paths using cached vectors', async () => {
  const root = await mkdtemp(join(process.env.OPENCODE_TEST_TMP ?? tmpdir(), 'retrieval-query-test-'));
  const script = resolve('scripts/retrieval-bench.mjs');
  try {
    await mkdir(join(root, 'docs'));
    await mkdir(join(root, 'bin'));
    await writeFile(join(root, 'docs/idle.md'), 'Idle shutdown releases a worker and reuses the snapshot.');
    for (const file of ['mcpx.config.nix', 'pkgs/codedb/package.nix', 'pkgs/codedb/auto-mcp.mjs', 'opencode-global.jsonc']) {
      await mkdir(resolve(join(root, file), '..'), { recursive: true });
      await writeFile(join(root, file), 'unrelated configuration');
    }
    await exec('git', ['init', '-q', root]);
    await exec('git', ['-C', root, 'add', 'docs/idle.md']);
    // Independent deterministic embedding oracle, not the retrieval implementation.
    await writeFile(join(root, 'bin/opencode'), `#!${process.execPath}\nconst input=JSON.parse(process.argv[process.argv.indexOf('--data')+1]).input; console.log(JSON.stringify({data:input.map((text,index)=>({index,embedding:Array.from({length:256},(_,i)=>i===(text.toLowerCase().includes('idle')?0:1)?1:0)}))}));`, { mode: 0o755 });
    await writeFile(join(root, 'bin/mcpx'), `#!${process.execPath}\nthrow Error('document query must not call MCP');`, { mode: 0o755 });
    const env = { ...process.env, PATH: join(root, 'bin') + ':' + process.env.PATH };
    const run = async () => {
      const { stdout } = await exec(process.execPath, [script, 'query', 'idle shutdown'], { cwd: root, env, timeout: 15000 });
      const start = stdout.indexOf('{\n  "question"');
      assert.ok(start >= 0, 'query result must be emitted');
      return { text: stdout, result: JSON.parse(stdout.slice(start)) };
    };
    const first = await run();
    assert.equal(first.result.matches[0].path, 'docs/idle.md');
    assert.equal(first.result.matches.length, 3);
    const warm = await run();
    assert.equal(warm.result.matches[0].path, 'docs/idle.md');
    assert.doesNotMatch(warm.text, /"embedded"/, 'unchanged documents and query reuse their content-hash cache');
  } finally { await rm(root, { recursive: true, force: true }); }
});
