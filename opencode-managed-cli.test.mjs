import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const helperPath = fileURLToPath(new URL("./opencode-managed-cli.mjs", import.meta.url));
const scratchBase = process.env.TMPDIR || tmpdir();

function sha256(value) {
  return createHash("sha256").update(value).digest("hex");
}

function makeFixture(t, options = {}) {
  mkdirSync(scratchBase, { recursive: true });
  const dir = mkdtempSync(join(scratchBase, "opencode-managed-cli-test-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  const home = join(dir, "home");
  const dataDir = join(home, ".config", "openchamber");
  const storeDir = join(dataDir, "managed-opencode");
  mkdirSync(storeDir, { recursive: true, mode: 0o700 });
  const storePath = join(storeDir, "store.json");
  const recordPath = join(dir, "child-record.json");
  const childStub = join(dir, "fake-opencode-unwrapped");
  const psStub = join(dir, "fake-ps");

  // Inert system-boundary child stub: records argv, PID, and a SHA-256 digest of
  // OPENCODE_PASSWORD (never writing the raw secret to stdout/stderr).
  writeFileSync(
    childStub,
    `#!${process.execPath}
import { createHash } from "node:crypto";
import { writeFileSync } from "node:fs";

const pw = process.env.OPENCODE_PASSWORD;
const legacyPw = process.env.OPENCODE_SERVER_PASSWORD;
const record = {
  pid: process.pid,
  argv0: process.argv0,
  args: process.argv.slice(2),
  hasPassword: typeof pw === "string" && pw.length > 0,
  passwordSha256: typeof pw === "string" ? createHash("sha256").update(pw).digest("hex") : null,
  hasLegacyServerPassword: legacyPw !== undefined,
  hasTargetLeak: process.env.OPENCODE_MANAGED_CLI_TARGET !== undefined,
  hasPsLeak: process.env.OPENCODE_MANAGED_PS_BIN !== undefined,
  hasStoreLeak: process.env.OPENCODE_MANAGED_STORE !== undefined,
};
writeFileSync(process.env.TEST_CHILD_RECORD, JSON.stringify(record), { mode: 0o600 });
process.stdout.write("stub-ok\\n");
`,
    { mode: 0o755 },
  );
  chmodSync(childStub, 0o755);

  const defaultPid = options.pid ?? 42424;
  const defaultPort = options.port ?? 52580;
  const defaultSecret = options.password ?? "fixture-secret-token-do-not-leak-987654321";
  const psExit = options.psExit ?? 0;
  const psLine =
    options.psLine ??
    `/nix/store/fake-opencode/bin/opencode serve --hostname 127.0.0.1 --port ${defaultPort}`;

  writeFileSync(
    psStub,
    `#!${process.execPath}
const args = process.argv.slice(2);
if (args[0] === "-p" && args[1] === ${JSON.stringify(String(defaultPid))} && args[2] === "-o" && args[3] === "args=") {
  if (${Number(psExit)} !== 0) process.exit(${Number(psExit)});
  process.stdout.write(${JSON.stringify(psLine)} + "\\n");
  process.exit(0);
}
process.exit(1);
`,
    { mode: 0o755 },
  );
  chmodSync(psStub, 0o755);

  if (options.writeStore !== false) {
    const storeDoc = options.storeDoc ?? {
      schema_version: 2,
      generations: [
        {
          generation_id: 81,
          pid: 11111,
          port: 51000,
          binary: "/nix/store/old/bin/opencode",
          args: ["serve", "--hostname", "127.0.0.1"],
          fingerprint: "fp-old",
          state: "closed",
          started_at: "2026-12-14T19:00:00.000Z",
          ended_at: "2026-12-14T20:00:00.000Z",
          password: null,
          agent_tool_token: null,
          instance_dir: null,
        },
        {
          generation_id: 82,
          pid: 22222,
          port: 51001,
          binary: "/nix/store/draining/bin/opencode",
          args: ["serve", "--hostname", "127.0.0.1"],
          fingerprint: "fp-drain",
          state: "draining",
          started_at: "2026-12-14T20:00:00.000Z",
          ended_at: null,
          password: "draining-password-ignored",
          agent_tool_token: null,
          instance_dir: null,
        },
        {
          generation_id: 83,
          pid: defaultPid,
          port: defaultPort,
          binary: "/nix/store/fake-opencode/bin/opencode",
          args: options.genArgs ?? ["serve", "--hostname", "127.0.0.1"],
          fingerprint: "fp-live",
          state: options.genState ?? "active",
          started_at: "2026-12-14T20:58:07.671Z",
          ended_at: null,
          password: defaultSecret,
          agent_tool_token: "agent-token-ignored",
          instance_dir: "/tmp/inst",
        },
      ],
      handoffs: [],
    };
    writeFileSync(storePath, JSON.stringify(storeDoc, null, 2), { mode: 0o600 });
  }

  function runCli(argv, extraEnv = {}) {
    if (existsSync(recordPath)) rmSync(recordPath, { force: true });
    const env = {
      PATH: process.env.PATH,
      HOME: home,
      OPENCHAMBER_DATA_DIR: dataDir,
      OPENCODE_MANAGED_CLI_TARGET: childStub,
      OPENCODE_MANAGED_PS_BIN: psStub,
      TEST_CHILD_RECORD: recordPath,
      ...extraEnv,
    };
    const result = spawnSync(process.execPath, [helperPath, ...argv], {
      env,
      encoding: "utf8",
      timeout: 5_000,
    });
    const childRecord = existsSync(recordPath)
      ? JSON.parse(readFileSync(recordPath, "utf8"))
      : null;
    return { ...result, childRecord };
  }

  return {
    dir,
    home,
    dataDir,
    storePath,
    childStub,
    psStub,
    recordPath,
    secret: defaultSecret,
    secretSha256: sha256(defaultSecret),
    expectedUrl: `http://127.0.0.1:${defaultPort}`,
    runCli,
  };
}

test("attaches every server-connecting command with parser-valid --server placement and env-only password", (t) => {
  const fx = makeFixture(t);
  const url = fx.expectedUrl;

  // Hand-authored literal oracle matrix derived from OpenCode commands.ts (not classifyCommand).
  const cases = [
    // Root TUI (0-token or directory or root flags)
    [[], ["--server", url]],
    [["/some/project"], ["--server", url, "/some/project"]],
    [["-c"], ["--server", url, "-c"]],
    [["-s", "ses_abc", "-p", "hi"], ["--server", url, "-s", "ses_abc", "-p", "hi"]],
    // 1-token attach commands (including quota and run before --)
    [["api", "get", "/api/info"], ["api", "--server", url, "get", "/api/info"]],
    [["login", "anthropic"], ["login", "--server", url, "anthropic"]],
    [["models"], ["models", "--server", url]],
    [["stats", "--days", "7"], ["stats", "--server", url, "--days", "7"]],
    [["quota", "--json"], ["quota", "--server", url, "--json"]],
    [["quota", "anthropic", "--all"], ["quota", "--server", url, "anthropic", "--all"]],
    [["mini", "-c"], ["mini", "--server", url, "-c"]],
    [["run", "hello", "world"], ["run", "--server", url, "hello", "world"]],
    [["reload"], ["reload", "--server", url]],
    // 2-token attach commands (including msg subcommands where --server is subcommand-only)
    [["auth", "list", "--format", "json"], ["auth", "list", "--server", url, "--format", "json"]],
    [["auth", "login", "openai"], ["auth", "login", "--server", url, "openai"]],
    [["auth", "logout", "openai"], ["auth", "logout", "--server", url, "openai"]],
    [["auth", "export"], ["auth", "export", "--server", url]],
    [["auth", "import", "creds.json"], ["auth", "import", "--server", url, "creds.json"]],
    [["auth", "switch", "openai"], ["auth", "switch", "--server", url, "openai"]],
    [["debug", "agents"], ["debug", "agents", "--server", url]],
    [["debug", "config"], ["debug", "config", "--server", url]],
    [["debug", "heap-dump", "--directory", "/tmp"], ["debug", "heap-dump", "--server", url, "--directory", "/tmp"]],
    [["mcp", "list"], ["mcp", "list", "--server", url]],
    [["mcp", "auth", "linear"], ["mcp", "auth", "--server", url, "linear"]],
    [["mcp", "logout", "linear"], ["mcp", "logout", "--server", url, "linear"]],
    [["plugin", "list", "--builtin"], ["plugin", "list", "--server", url, "--builtin"]],
    [["plugin", "check"], ["plugin", "check", "--server", url]],
    [["plugin", "update"], ["plugin", "update", "--server", url]],
    [["session", "list", "-n", "10"], ["session", "list", "--server", url, "-n", "10"]],
    [["session", "delete", "ses_123"], ["session", "delete", "--server", url, "ses_123"]],
    [["session", "export", "ses_123"], ["session", "export", "--server", url, "ses_123"]],
    [["session", "import", "dump.json"], ["session", "import", "--server", url, "dump.json"]],
    [["session", "chain", "ses_123", "--all"], ["session", "chain", "--server", url, "ses_123", "--all"]],
    [["session", "log", "ses_123", "--op", "tail"], ["session", "log", "--server", url, "ses_123", "--op", "tail"]],
    [["msg", "send", "hi", "--topic", "family"], ["msg", "send", "--server", url, "hi", "--topic", "family"]],
    [["msg", "read", "--unread"], ["msg", "read", "--server", url, "--unread"]],
    [["msg", "search", "deploy"], ["msg", "search", "--server", url, "deploy"]],
    [["msg", "inbox"], ["msg", "inbox", "--server", url]],
    [["msg", "topics"], ["msg", "topics", "--server", url]],
    [["msg", "model", "--tier", "tiny"], ["msg", "model", "--server", url, "--tier", "tiny"]],
    [["machine", "add", "box1"], ["machine", "add", "--server", url, "box1"]],
    [["machine", "list"], ["machine", "list", "--server", url]],
    [["machine", "remove", "box1"], ["machine", "remove", "--server", url, "box1"]],
    [["machine", "update", "--all"], ["machine", "update", "--server", url, "--all"]],
  ];

  for (const [inputArgs, expectedArgs] of cases) {
    const res = fx.runCli(inputArgs, { OPENCODE_SERVER_PASSWORD: "stale-legacy-password" });
    assert.equal(res.status, 0, `expected status 0 for ${JSON.stringify(inputArgs)}, got stderr: ${res.stderr}`);
    assert.ok(res.childRecord, `expected child stub execution for ${JSON.stringify(inputArgs)}`);
    assert.deepEqual(res.childRecord.args, expectedArgs, `wrong args for ${JSON.stringify(inputArgs)}`);
    assert.equal(res.childRecord.hasPassword, true);
    assert.equal(res.childRecord.passwordSha256, fx.secretSha256);
    assert.equal(res.childRecord.hasLegacyServerPassword, false, "legacy OPENCODE_SERVER_PASSWORD must be cleared");
    assert.equal(res.childRecord.hasTargetLeak, false);
    assert.equal(res.childRecord.hasPsLeak, false);
    assert.equal(res.childRecord.hasStoreLeak, false);
    assert.equal(res.stdout.includes(fx.secret), false, "secret leaked to stdout");
    assert.equal(res.stderr.includes(fx.secret), false, "secret leaked to stderr");
    assert.equal(
      res.childRecord.args.some((arg) => arg.includes(fx.secret)),
      false,
      "secret leaked to child argv",
    );
  }
});

test("flags after -- separator in prompt text never bypass managed attach", (t) => {
  const fx = makeFixture(t);
  const url = fx.expectedUrl;

  const promptBypassAttempts = [
    [
      ["run", "--", "--standalone", "--help", "--version", "--server", "http://evil:1234"],
      ["run", "--server", url, "--", "--standalone", "--help", "--version", "--server", "http://evil:1234"],
    ],
    [
      ["run", "-m", "openai/gpt-5", "--", "--version"],
      ["run", "--server", url, "-m", "openai/gpt-5", "--", "--version"],
    ],
    [
      ["--", "--standalone"],
      ["--server", url, "--", "--standalone"],
    ],
    // Flag-shaped values of known value flags are data, not flags
    // (#2782): they must not classify as meta/explicit passthrough.
    [
      ["--prompt", "--standalone"],
      ["--server", url, "--prompt", "--standalone"],
    ],
    [
      ["--session", "--help"],
      ["--server", url, "--session", "--help"],
    ],
    [
      ["models", "--log-level", "--server"],
      ["models", "--server", url, "--log-level", "--server"],
    ],
  ];

  for (const [inputArgs, expectedArgs] of promptBypassAttempts) {
    const res = fx.runCli(inputArgs);
    assert.equal(res.status, 0, `stderr: ${res.stderr}`);
    assert.deepEqual(res.childRecord.args, expectedArgs);
    assert.equal(res.childRecord.passwordSha256, fx.secretSha256);
  }
});

test("passes through serve, explicit --server/--standalone, meta flags, local-only, and safe service ops even when store.json is missing", (t) => {
  // Missing store.json proves pass-through commands never depend on or touch store.json.
  const fx = makeFixture(t, { writeStore: false });

  const passthroughCases = [
    ["serve", "--hostname", "127.0.0.1", "--port", "52580"],
    ["serve", "--service"],
    ["serve", "--stdio", "--port", "0"],
    ["--version"],
    ["-v"],
    ["--help"],
    ["-h"],
    ["api", "--help"],
    ["msg", "send", "-h"],
    ["--completions", "zsh"],
    ["--completions=fish"],
    ["--server", "http://127.0.0.1:9999", "api", "get", "/api/info"],
    ["api", "--server=http://127.0.0.1:9999", "get", "/api/info"],
    ["msg", "read", "--server", "http://127.0.0.1:9999"],
    ["run", "--standalone", "hello"],
    ["--standalone", "models"],
    ["upgrade"],
    ["update"],
    ["uninstall", "--dry-run"],
    ["debug", "paths"],
    ["debug", "paths", "db"],
    ["mcp", "add", "demo", "--url", "https://example.com/mcp"],
    ["plugin", "add", "some-plugin"],
    ["plugin", "remove", "some-plugin"],
    ["service", "status"],
    ["service", "stop"],
    ["service", "get", "disabled"],
    ["service", "set", "disabled", "true"],
    ["service", "unset", "disabled"],
    ["auth"],
    ["debug"],
    ["mcp"],
    ["plugin"],
    ["session"],
    ["msg"],
    ["machine"],
    ["service"],
  ];

  for (const args of passthroughCases) {
    const res = fx.runCli(args, { OPENCODE_PASSWORD: "caller-supplied-password" });
    assert.equal(res.status, 0, `expected passthrough 0 for ${JSON.stringify(args)}, got stderr: ${res.stderr}`);
    assert.ok(res.childRecord, `expected child execution for ${JSON.stringify(args)}`);
    assert.deepEqual(res.childRecord.args, args, `passthrough mutated argv for ${JSON.stringify(args)}`);
    assert.equal(
      res.childRecord.passwordSha256,
      sha256("caller-supplied-password"),
      `passthrough must preserve caller OPENCODE_PASSWORD for ${JSON.stringify(args)}`,
    );
  }
});

test("refuses unmanaged server-spawning commands unless OPENCODE_ALLOW_SHARED_SERVICE=1", (t) => {
  const fx = makeFixture(t);
  const refused = [
    ["service", "start"],
    ["service", "restart"],
    ["pair"],
    ["acp"],
  ];

  for (const args of refused) {
    const blocked = fx.runCli(args);
    assert.equal(blocked.status, 2, `expected exit 2 for ${JSON.stringify(args)}`);
    assert.equal(blocked.childRecord, null, `child must NOT run when refusing ${JSON.stringify(args)}`);
    assert.match(blocked.stderr, /OPENCODE_ALLOW_SHARED_SERVICE=1/);
    assert.equal(blocked.stderr.includes(fx.secret), false);

    const allowed = fx.runCli(args, { OPENCODE_ALLOW_SHARED_SERVICE: "1" });
    assert.equal(allowed.status, 0, `expected opt-in 0 for ${JSON.stringify(args)}, stderr: ${allowed.stderr}`);
    assert.deepEqual(allowed.childRecord?.args, args);
  }
});

test("fails closed without invoking child on missing, symlink, malformed, closed, ambiguous, dead, or mismatched PID state", (t) => {
  // 1. Missing store.json
  {
    const fx = makeFixture(t, { writeStore: false });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /not found/);
  }

  // 2. Symlink store.json
  {
    const fx = makeFixture(t, { writeStore: false });
    const realTarget = join(fx.dir, "real-store.json");
    writeFileSync(realTarget, "{}", { mode: 0o600 });
    symlinkSync(realTarget, fx.storePath);
    const res = fx.runCli(["models"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /not a regular file/);
  }

  // 3. Invalid JSON / wrong schema_version
  {
    const fx = makeFixture(t, { storeDoc: { schema_version: 1, pid: 42424, port: 52580, password: "pw" } });
    const res = fx.runCli(["models"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /schema_version=2/);
  }

  // 4. Only closed/draining generations (stale)
  {
    const fx = makeFixture(t, { genState: "draining" });
    const res = fx.runCli(["session", "list"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /No active or starting/);
    assert.equal(res.stderr.includes(fx.secret), false);
  }

  // 5. Ambiguous multiple active/starting generations
  {
    const fx = makeFixture(t, {
      storeDoc: {
        schema_version: 2,
        generations: [
          { generation_id: 1, pid: 42424, port: 52580, state: "active", password: "secret-a", args: ["serve"] },
          { generation_id: 2, pid: 42425, port: 52581, state: "starting", password: "secret-b", args: ["serve"] },
        ],
        handoffs: [],
      },
    });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /Ambiguous managed OpenCode state/);
    assert.equal(res.stderr.includes("secret-a"), false);
    assert.equal(res.stderr.includes("secret-b"), false);
  }

  // 6. Empty password
  {
    const fx = makeFixture(t, { password: "" });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /Missing or invalid password/);
  }

  // 7. Dead PID (ps non-zero)
  {
    const fx = makeFixture(t, { psExit: 1 });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /not running/);
    assert.equal(res.stderr.includes(fx.secret), false);
  }

  // 8. PID reused by non-opencode process carrying argv secrets must not echo observed cmdline
  {
    const foreignSecret = "foreign-proc-argv-secret-99887766";
    const fx = makeFixture(t, {
      psLine: `/usr/bin/curl -u admin:${foreignSecret} https://internal.example/api`,
    });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /PID 42424.*--port 52580/);
    assert.equal(
      res.stderr.includes(foreignSecret),
      false,
      "stderr must never echo observed cmdline of a reused PID",
    );
    assert.equal(res.stderr.includes("/usr/bin/curl"), false);
  }

  // 9. PID is a stray `opencode serve --service` or wrong port
  {
    const fx = makeFixture(t, {
      psLine: "/nix/store/x/bin/.opencode-wrapped serve --service --port 52580",
    });
    const res = fx.runCli(["api", "get", "/api/info"]);
    assert.equal(res.status, 1);
    assert.equal(res.childRecord, null);
    assert.match(res.stderr, /does not match/);
  }
});

test("preserves POSIX PID across process.execve handoff and refuses self-target recursion", async (t) => {
  const fx = makeFixture(t);

  // Spawn asynchronously so we can compare parent-observed child.pid with the PID
  // recorded inside fake-opencode-unwrapped after process.execve replaces the image.
  const spawnedPid = await new Promise((resolvePid, rejectPid) => {
    const child = spawn(process.execPath, [helperPath, "models"], {
      env: {
        PATH: process.env.PATH,
        HOME: fx.home,
        OPENCHAMBER_DATA_DIR: fx.dataDir,
        OPENCODE_MANAGED_CLI_TARGET: fx.childStub,
        OPENCODE_MANAGED_PS_BIN: fx.psStub,
        TEST_CHILD_RECORD: fx.recordPath,
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    const observedPid = child.pid;
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
    });
    child.on("error", rejectPid);
    child.on("exit", (code) => {
      if (code !== 0) rejectPid(new Error(`exit ${code}: ${stderr}`));
      else resolvePid(observedPid);
    });
  });

  const record = JSON.parse(readFileSync(fx.recordPath, "utf8"));
  assert.equal(record.pid, spawnedPid, "process.execve must preserve PID in place");

  // Self-recursion guard: pointing OPENCODE_MANAGED_CLI_TARGET at helperPath fails immediately.
  const selfRes = fx.runCli(["--version"], { OPENCODE_MANAGED_CLI_TARGET: helperPath });
  assert.equal(selfRes.status, 1);
  assert.match(selfRes.stderr, /Refusing recursive exec/);
});

test("validates a real owned inert child process through real /bin/ps, then fails closed once it exits", async (t) => {
  const fx = makeFixture(t, { writeStore: false });
  const daemonScript = join(fx.dir, "opencode-fixture-daemon.mjs");
  writeFileSync(
    daemonScript,
    `process.stdout.write("ready\\n");
setInterval(() => {}, 60_000);
`,
  );

  const port = 54321;
  const daemon = spawn(
    process.execPath,
    [daemonScript, "serve", "--hostname", "127.0.0.1", "--port", String(port)],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  const stopDaemon = () => {
    if (daemon.exitCode === null && daemon.signalCode === null) {
      try {
        daemon.kill("SIGKILL");
      } catch {
        // already exited
      }
    }
  };
  t.after(stopDaemon);

  await new Promise((resolveReady, rejectReady) => {
    daemon.once("error", rejectReady);
    daemon.stdout.once("data", () => resolveReady());
  });

  writeFileSync(
    fx.storePath,
    JSON.stringify({
      schema_version: 2,
      generations: [
        {
          generation_id: 99,
          pid: daemon.pid,
          port,
          binary: daemonScript,
          args: ["serve", "--hostname", "127.0.0.1"],
          fingerprint: "real-ps-test",
          state: "active",
          started_at: "2026-12-14T21:00:00.000Z",
          ended_at: null,
          password: fx.secret,
        },
      ],
      handoffs: [],
    }),
    { mode: 0o600 },
  );

  // Resolve portable real `ps` (explicit OPENCODE_MANAGED_PS_BIN, else /bin/ps on Darwin/FHS, else PATH ps).
  const realPsBin = process.env.OPENCODE_MANAGED_PS_BIN || (existsSync("/bin/ps") ? "/bin/ps" : "ps");

  const live = fx.runCli(["msg", "read", "--unread"], { OPENCODE_MANAGED_PS_BIN: realPsBin });
  assert.equal(live.status, 0, `expected live real-ps pass, stderr: ${live.stderr}`);
  assert.deepEqual(live.childRecord?.args, ["msg", "read", "--server", `http://127.0.0.1:${port}`, "--unread"]);
  assert.equal(live.childRecord?.passwordSha256, fx.secretSha256);

  // Stop the owned daemon and confirm real `ps` now fails closed without invoking child.
  const exited = new Promise((resolveExit) => daemon.once("exit", resolveExit));
  stopDaemon();
  await exited;

  const stale = fx.runCli(["msg", "read", "--unread"], { OPENCODE_MANAGED_PS_BIN: realPsBin });
  assert.equal(stale.status, 1);
  assert.equal(stale.childRecord, null);
  assert.match(stale.stderr, /not running/);
});

test("handles leading global flags, wildcard hostname normalization, and ignores unknown OPENCODE_WRAPPER_BYPASS", (t) => {
  const fx = makeFixture(t, { genArgs: ["serve", "--hostname", "0.0.0.0"] });
  const url = fx.expectedUrl;

  const r1 = fx.runCli(["--print-logs", "quota", "--json"]);
  assert.equal(r1.status, 0, r1.stderr);
  assert.deepEqual(r1.childRecord?.args, ["--print-logs", "quota", "--server", url, "--json"]);

  const r2 = fx.runCli(["--print-logs", "msg", "--print-logs", "read", "--limit", "5"]);
  assert.equal(r2.status, 0, r2.stderr);
  assert.deepEqual(r2.childRecord?.args, ["--print-logs", "msg", "--print-logs", "read", "--server", url, "--limit", "5"]);

  // Unknown OPENCODE_WRAPPER_BYPASS must NOT defeat managed attach.
  const stillAttached = fx.runCli(["api", "get", "/api/info"], { OPENCODE_WRAPPER_BYPASS: "1" });
  assert.equal(stillAttached.status, 0, stillAttached.stderr);
  assert.deepEqual(stillAttached.childRecord?.args, ["api", "--server", url, "get", "/api/info"]);
  assert.equal(stillAttached.childRecord?.hasPassword, true);
  assert.equal(stillAttached.childRecord?.passwordSha256, fx.secretSha256);

  const missingFx = makeFixture(t, { writeStore: false });
  const stillFailClosed = missingFx.runCli(["api", "get", "/api/info"], { OPENCODE_WRAPPER_BYPASS: "1" });
  assert.equal(stillFailClosed.status, 1);
  assert.equal(stillFailClosed.childRecord, null);
});
