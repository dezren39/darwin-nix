import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const runner = fileURLToPath(
  new URL("./skill-trigger-eval.mjs", import.meta.url),
);
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "skill-eval-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const executable = join(dir, "opencode");
  const log = join(dir, "launches.txt");
  // Oracle: hand-authored CLI events, independent of the grader. This stub
  // never runs a model or a tool. Actual permission enforcement was also
  // probed against the real CLI (touch was denied and created no file).
  writeFileSync(
    executable,
    `#!${process.execPath}
import { appendFileSync, statSync } from 'node:fs';
appendFileSync(process.env.EVAL_LAUNCH_LOG, 'launch\\n');
if (process.env.EVAL_CWD_LOG) appendFileSync(process.env.EVAL_CWD_LOG, process.cwd() + ' ' + (statSync(process.cwd()).mode & 0o777).toString(8) + '\\n');
const request = process.argv.at(-1);
if (request === 'transport-error') { process.stderr.write('fixture transport failed'); process.exit(7); }
const sessionID = 'ses_fixture_' + process.pid;
console.log(JSON.stringify({type:'step_start',sessionID}));
if (request === 'load') console.log(JSON.stringify({type:'tool_use',sessionID,part:{tool:'skill',state:{status:'completed',input:{id:'delegate'}}}}));
if (request === 'helper-load') console.log(JSON.stringify({type:'tool_use',sessionID,part:{tool:'skill',state:{status:'completed',input:{id:'helper'}}}}));
if (request === 'load-error') console.log(JSON.stringify({type:'tool_use',sessionID,part:{tool:'skill',state:{status:'error',input:{id:'delegate'},error:'Skill delegate not found'}}}));
if (request === 'other-error') console.log(JSON.stringify({type:'tool_use',sessionID,part:{tool:'skill',state:{status:'error',input:{id:'helper'},error:'Skill helper not found'}}}));
if (request === 'skip') console.log(JSON.stringify({type:'tool_use',sessionID,part:{tool:'read',state:{status:'error',input:{path:'nothing'},error:'Permission denied: read'}}}));
console.log(JSON.stringify({type:'step_finish',sessionID}));
`,
  );
  chmodSync(executable, 0o755);
  const source = join(dir, "triggers.json");
  writeFileSync(
    source,
    JSON.stringify({
      skill: "delegate",
      should_load: ["load"],
      should_not_load: [{ request: "skip" }],
    }),
  );
  const run = (...args) =>
    spawnSync(process.execPath, [runner, ...args], {
      cwd: dir,
      env: {
        ...process.env,
        PATH: dir + ":" + process.env.PATH,
        EVAL_LAUNCH_LOG: log,
      },
      encoding: "utf8",
      timeout: 15_000,
    });
  return { dir, log, source, run };
}

test("strict argument validation rejects unsafe counts and unknown flags before a launch", (t) => {
  const { source, log, run } = fixture(t);
  for (const flags of [
    ["--trials", "Infinity"],
    ["--trials", "0.5"],
    ["--trials", "-1"],
    ["--concurrency", "999"],
    ["--unknown"],
    ["--model"],
  ]) {
    const r = run(source, ...flags);
    assert.equal(r.status, 2, JSON.stringify(flags) + r.stderr);
    assert.match(r.stderr, /usage:/);
  }
  assert.equal(existsSync(log), false, "invalid CLI must not invoke opencode");
});

test("known events yield four independently launched trials and the literal expected score", (t) => {
  const { dir, source, log, run } = fixture(t);
  const out = join(dir, "result.json");
  const r = run(source, "--trials", "2", "--concurrency", "2", "--out", out);
  assert.equal(r.status, 0, r.stderr);
  const result = JSON.parse(readFileSync(out, "utf8"));
  assert.deepEqual(result.expectedOf, { hits: 4, total: 4 });
  assert.deepEqual(
    result.rows.map((row) => row.loaded),
    ["2/2", "0/2"],
  );
  assert.deepEqual(result.rows[1].toolsTried, { read: 2 });
  assert.equal(new Set(result.rows.flatMap((row) => row.sessions)).size, 4);
  assert.equal(readFileSync(log, "utf8").trim().split("\n").length, 4);
});

test("failed CLI requests are failures, never a successful zero-trial eval", (t) => {
  const { dir, source, run } = fixture(t);
  writeFileSync(
    source,
    JSON.stringify({
      skill: "delegate",
      should_load: ["transport-error"],
      should_not_load: [{ request: "skip" }],
    }),
  );
  const out = join(dir, "result.json");
  const r = run(source, "--trials", "1", "--out", out);
  assert.equal(r.status, 1, r.stderr);
  const result = JSON.parse(readFileSync(out, "utf8"));
  assert.equal(result.rows[0].failedTrials, 1);
  assert.deepEqual(result.rows[0].errors, ["fixture transport failed"]);
  assert.deepEqual(result.expectedOf, { hits: 1, total: 1 });
});

test("errored skill calls are attempted selections, not loads, and fail the eval", (t) => {
  // Oracle: the fixture events above are hand-authored; an errored skill
  // call with CLI exit 0 must surface as a failed load (id + diagnostic
  // preserved), never as loaded/otherSkillsLoaded, and must not pass clean.
  const { dir, source, run } = fixture(t);
  writeFileSync(
    source,
    JSON.stringify({
      skill: "delegate",
      should_load: ["load-error"],
      should_not_load: [{ request: "other-error" }],
    }),
  );
  const out = join(dir, "result.json");
  const r = run(source, "--trials", "1", "--out", out);
  assert.equal(r.status, 1, r.stderr);
  assert.match(r.stdout, /failed skill calls: delegate: Skill delegate not found/);
  const result = JSON.parse(readFileSync(out, "utf8"));
  assert.deepEqual(
    result.rows.map((row) => row.loaded),
    ["0/1", "0/1"],
  );
  assert.deepEqual(
    result.rows.map((row) => row.attempted),
    ["1/1", "0/1"],
  );
  assert.deepEqual(result.rows[0].failedSkillCalls, [
    { skill: "delegate", error: "Skill delegate not found" },
  ]);
  assert.deepEqual(result.rows[0].otherSkillsLoaded, []);
  assert.deepEqual(result.rows[1].failedSkillCalls, [
    { skill: "helper", error: "Skill helper not found" },
  ]);
  assert.deepEqual(result.rows[1].otherSkillsLoaded, []);
  assert.deepEqual(result.rows[1].otherSkillsAttempted, ["helper"]);
  assert.equal(result.rows[0].flagged, true);
  assert.equal(result.rows[1].flagged, true);
  // Grading policy: the positive row scores 0 (no load happened); the
  // negative row scores 1 (the target was not loaded) -- but the failed
  // skill calls still flag both rows and fail the run above.
  assert.deepEqual(result.expectedOf, { hits: 1, total: 2 });
});

test("trial sandbox is a private mkdtemp directory under TMPDIR (#2748)", (t) => {
  const { dir, source, run } = fixture(t);
  const tmp = join(dir, "tmp");
  mkdirSync(tmp);
  const cwdLog = join(dir, "cwd.txt");
  process.env.TMPDIR = tmp;
  process.env.EVAL_CWD_LOG = cwdLog;
  let r;
  try {
    r = run(source, "--trials", "1");
  } finally {
    delete process.env.TMPDIR;
    delete process.env.EVAL_CWD_LOG;
  }
  assert.equal(r.status, 0, r.stderr);
  const rows = readFileSync(cwdLog, "utf8").trim().split("\n");
  assert.equal(rows.length, 2);
  for (const row of rows) {
    const [cwd, mode] = row.split(" ");
    assert.ok(
      cwd.startsWith(join(tmp, "skill-trigger-eval-delegate-")),
      cwd,
    );
    assert.equal(mode, "700", cwd);
    assert.equal(existsSync(cwd), false, "sandbox is removed after the eval");
  }
});

test("malformed triggers shapes are usage exit 2 before a launch, never a stack trace (#2794)", (t) => {
  const { source, log, run } = fixture(t);
  for (const body of [
    "null",
    "42",
    '"delegate"',
    "[]",
    JSON.stringify({ skill: "delegate", should_load: ["load"], should_not_load: [null] }),
    JSON.stringify({ skill: "delegate", should_load: ["load"], should_not_load: ["skip"] }),
    JSON.stringify({ skill: "delegate", should_load: ["load"], should_not_load: [{ request: "skip", load_instead: 7 }] }),
  ]) {
    writeFileSync(source, body);
    const r = run(source, "--trials", "1");
    assert.equal(r.status, 2, body + r.stderr);
    assert.match(r.stderr, /usage:/, body);
    assert.doesNotMatch(r.stderr, /TypeError/, body);
  }
  assert.equal(existsSync(log), false, "malformed triggers must not invoke opencode");
});

test("load_instead near miss counts correct only when that skill loads (#2853)", (t) => {
  const { dir, source, run } = fixture(t);
  writeFileSync(
    source,
    JSON.stringify({
      skill: "delegate",
      should_load: ["load"],
      should_not_load: [
        // Loads neither delegate nor helper: not a correct trial.
        { request: "skip", load_instead: "helper" },
        // Loads helper instead of delegate: correct.
        { request: "helper-load", load_instead: "helper" },
      ],
    }),
  );
  const out = join(dir, "result.json");
  const r = run(source, "--trials", "1", "--out", out);
  assert.equal(r.status, 0, r.stderr);
  const result = JSON.parse(readFileSync(out, "utf8"));
  assert.deepEqual(result.expectedOf, { hits: 2, total: 3 });
  assert.equal(result.rows[1].flagged, true);
  assert.equal(result.rows[2].flagged, false);
});
