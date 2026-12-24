#!/usr/bin/env node
// Dynamic single-server attach wrapper for the installed OpenCode CLI.
//
// OpenChamber owns the single managed `opencode serve --hostname 127.0.0.1 --port <port>`
// process on this machine and records its live generation in
// `~/.config/openchamber/managed-opencode/store.json` (schema_version 2).
//
// Bare OpenCode CLI commands (dbee52db7c3544ad5f54e4e4854ea8d36ea4bc34) have no
// server-URL env var and fall through to `Service.ensure()` -> `opencode serve --service`
// on the same forced OPENCODE_DB, which runs `SessionRestart.resumeSuspendedSessions`
// and resumes duplicate turns on OpenChamber's live busy sessions.
//
// This helper intercepts server-connecting CLI commands, dynamically resolves and
// validates the live OpenChamber-managed OpenCode endpoint and password, exports
// OPENCODE_PASSWORD in the child environment only (never argv/stdout/stderr),
// injects `--server <url>` at the parser-valid position for the matched command,
// and hands off in place via POSIX `process.execve`.

import { spawnSync } from "node:child_process";
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  fstatSync,
  lstatSync,
  openSync,
  readSync,
  realpathSync,
} from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const MANAGED_STORE_SCHEMA_VERSION = 2;
export const MANAGED_STORE_MAX_BYTES = 256 * 1024;
export const DEFAULT_PS_BIN = "/bin/ps";
export const PS_TIMEOUT_MS = 3_000;

// Exhaustive CLI command matrix verified against OpenCode commit
// dbee52db7c3544ad5f54e4e4854ea8d36ea4bc34 (packages/cli/src/commands/commands.ts).
//
// Note: `quota` and `msg <subcmd>` declare `--server` only in subcommand params
// (not globalFlags), and `run` treats all tokens after `--` as prompt text.
// Inserting `--server <url>` immediately after the matched command token(s)
// (and before `--`) is valid for every server-connecting command.
const ONE_TOKEN_ATTACH = new Set([
  "api",
  "login",
  "models",
  "stats",
  "quota",
  "mini",
  "run",
  "reload",
]);

const ONE_TOKEN_PASSTHROUGH = new Set([
  "serve",
  "upgrade",
  "update",
  "uninstall",
]);

const ONE_TOKEN_REFUSE = new Set(["pair", "acp"]);

const PARENT_GROUPS = {
  auth: {
    attach: new Set(["list", "login", "logout", "export", "import", "switch"]),
    passthrough: new Set(),
    refuse: new Set(),
  },
  debug: {
    attach: new Set(["agents", "config", "heap-dump"]),
    passthrough: new Set(["paths"]),
    refuse: new Set(),
  },
  mcp: {
    attach: new Set(["list", "auth", "logout"]),
    passthrough: new Set(["add"]),
    refuse: new Set(),
  },
  plugin: {
    attach: new Set(["list", "check", "update"]),
    passthrough: new Set(["add", "remove"]),
    refuse: new Set(),
  },
  session: {
    attach: new Set(["list", "delete", "export", "import", "chain", "log"]),
    passthrough: new Set(),
    refuse: new Set(),
  },
  msg: {
    attach: new Set(["send", "read", "search", "inbox", "topics", "model"]),
    passthrough: new Set(),
    refuse: new Set(),
  },
  machine: {
    attach: new Set(["add", "list", "remove", "update"]),
    passthrough: new Set(),
    refuse: new Set(),
  },
  service: {
    attach: new Set(),
    passthrough: new Set(["status", "stop", "get", "set", "unset"]),
    refuse: new Set(["start", "restart"]),
  },
};

const ROOT_VALUE_FLAGS = new Set([
  "--server",
  "-s",
  "--session",
  "-p",
  "--prompt",
  "--completions",
  "--log-level",
]);

const GROUP_VALUE_FLAGS = new Set(["--server", "--completions", "--log-level"]);

/**
 * Classify a CLI argv slice (without node/script) into:
 * - { action: "passthrough", reason }
 * - { action: "refuse", command, reason }
 * - { action: "attach", command, insertAt }
 *
 * Explicit `--server`, `--standalone`, `-h`/`--help`, `-v`/`--version`, and
 * `--completions` are matched ONLY before the first `--` separator so literal
 * flags inside prompt text (e.g. `opencode run -- --standalone`) never bypass.
 */
export function classifyCommand(argv) {
  const sepIndex = argv.indexOf("--");
  const beforeSep = sepIndex === -1 ? argv : argv.slice(0, sepIndex);

  for (let i = 0; i < beforeSep.length; i += 1) {
    const tok = beforeSep[i];
    if (
      tok === "-h" ||
      tok === "--help" ||
      tok === "-v" ||
      tok === "--version" ||
      tok === "--completions" ||
      tok.startsWith("--completions=")
    ) {
      return { action: "passthrough", reason: "meta-flag" };
    }
    if (tok === "--server" || tok.startsWith("--server=")) {
      return { action: "passthrough", reason: "explicit-server" };
    }
    if (tok === "--standalone") {
      return { action: "passthrough", reason: "explicit-standalone" };
    }
    // A flag-shaped value of a known value flag is data, not a flag
    // (#2782): `--prompt --standalone` must still attach, not pass
    // through as explicit-standalone and spawn an unmanaged server.
    // --server/--completions already classified above, so only the
    // remaining value flags need their value skipped here.
    if (ROOT_VALUE_FLAGS.has(tok) || GROUP_VALUE_FLAGS.has(tok)) {
      i += 1;
    }
  }

  let cmd1 = null;
  let i1 = -1;
  let cmd2 = null;
  let i2 = -1;

  for (let i = 0; i < beforeSep.length; i += 1) {
    const tok = beforeSep[i];
    if (cmd1 === null) {
      if (ROOT_VALUE_FLAGS.has(tok)) {
        i += 1;
        continue;
      }
      if (tok.startsWith("-")) continue;
      cmd1 = tok;
      i1 = i;
      if (!Object.prototype.hasOwnProperty.call(PARENT_GROUPS, cmd1)) break;
      continue;
    }
    if (GROUP_VALUE_FLAGS.has(tok)) {
      i += 1;
      continue;
    }
    if (tok.startsWith("-")) continue;
    cmd2 = tok;
    i2 = i;
    break;
  }

  if (cmd1 === null) {
    return { action: "attach", command: "root", insertAt: 0 };
  }
  if (ONE_TOKEN_PASSTHROUGH.has(cmd1)) {
    return { action: "passthrough", reason: cmd1 === "serve" ? "serve" : "local-only" };
  }
  if (ONE_TOKEN_REFUSE.has(cmd1)) {
    return { action: "refuse", command: cmd1, reason: "spawns-without-server-flag" };
  }
  if (ONE_TOKEN_ATTACH.has(cmd1)) {
    return { action: "attach", command: cmd1, insertAt: i1 + 1 };
  }
  if (Object.prototype.hasOwnProperty.call(PARENT_GROUPS, cmd1)) {
    const group = PARENT_GROUPS[cmd1];
    if (cmd2 === null) {
      return { action: "passthrough", reason: "parent-help" };
    }
    if (group.attach.has(cmd2)) {
      return { action: "attach", command: `${cmd1} ${cmd2}`, insertAt: i2 + 1 };
    }
    if (group.passthrough.has(cmd2)) {
      return { action: "passthrough", reason: "local-or-safe-service" };
    }
    if (group.refuse.has(cmd2)) {
      return { action: "refuse", command: `${cmd1} ${cmd2}`, reason: "spawns-shared-service" };
    }
    return { action: "passthrough", reason: "unknown-subcommand" };
  }

  // Unrecognized first positional is Root TUI's optional `<directory>` argument.
  return { action: "attach", command: "root", insertAt: 0 };
}

export function resolveManagedStorePath(env = process.env) {
  if (env.OPENCODE_MANAGED_STORE && env.OPENCODE_MANAGED_STORE.trim() !== "") {
    return env.OPENCODE_MANAGED_STORE.trim();
  }
  const home = env.HOME || homedir();
  const dataDir =
    env.OPENCHAMBER_DATA_DIR && env.OPENCHAMBER_DATA_DIR.trim() !== ""
      ? env.OPENCHAMBER_DATA_DIR.trim()
      : join(home, ".config", "openchamber");
  return join(dataDir, "managed-opencode", "store.json");
}

function readRegularBoundedFile(filePath, maxBytes) {
  let lstat;
  try {
    lstat = lstatSync(filePath);
  } catch (error) {
    if (error && typeof error === "object" && error.code === "ENOENT") {
      throw new Error(`Managed OpenCode state not found at ${filePath}`);
    }
    throw new Error(`Unable to stat managed OpenCode state at ${filePath}: ${error?.message ?? error}`);
  }
  if (lstat.isSymbolicLink() || !lstat.isFile()) {
    throw new Error(`Managed OpenCode state at ${filePath} is not a regular file (refusing symlink or special file)`);
  }
  if (lstat.size <= 0 || lstat.size > maxBytes) {
    throw new Error(`Managed OpenCode state at ${filePath} has invalid size (${lstat.size} bytes)`);
  }

  const flags =
    fsConstants.O_RDONLY | (typeof fsConstants.O_NOFOLLOW === "number" ? fsConstants.O_NOFOLLOW : 0);
  let fd;
  try {
    fd = openSync(filePath, flags);
  } catch (error) {
    throw new Error(`Unable to open managed OpenCode state at ${filePath}: ${error?.message ?? error}`);
  }
  try {
    const fstat = fstatSync(fd);
    if (!fstat.isFile() || fstat.size <= 0 || fstat.size > maxBytes) {
      throw new Error(`Managed OpenCode state at ${filePath} failed open-file validation`);
    }
    const buf = Buffer.allocUnsafe(fstat.size);
    let offset = 0;
    while (offset < fstat.size) {
      const n = readSync(fd, buf, offset, fstat.size - offset, null);
      if (n === 0) break;
      offset += n;
    }
    return buf.subarray(0, offset).toString("utf8");
  } finally {
    closeSync(fd);
  }
}

export function deriveManagedUrl(args, port) {
  if (!Number.isSafeInteger(port) || port < 1 || port > 65_535) {
    throw new Error(`Invalid managed OpenCode port: ${String(port)}`);
  }
  let host = "127.0.0.1";
  if (Array.isArray(args)) {
    for (let i = 0; i < args.length; i += 1) {
      const tok = args[i];
      if (tok === "--hostname" && typeof args[i + 1] === "string" && args[i + 1].length > 0) {
        host = args[i + 1];
        i += 1;
      } else if (tok.startsWith("--hostname=") && tok.length > "--hostname=".length) {
        host = tok.slice("--hostname=".length);
      }
    }
  }
  if (/[\s/@?#\x00-\x1f]/.test(host) || host.length === 0) {
    throw new Error(`Invalid managed OpenCode hostname in store args: ${JSON.stringify(host)}`);
  }
  if (host === "0.0.0.0") host = "127.0.0.1";
  else if (host === "::" || host === "[::]") host = "[::1]";
  else if (host.includes(":") && !(host.startsWith("[") && host.endsWith("]"))) {
    host = `[${host}]`;
  }
  const url = `http://${host}:${port}`;
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error(`Could not construct valid managed OpenCode URL from host ${JSON.stringify(host)} and port ${port}`);
  }
  if (parsed.protocol !== "http:" || parsed.username !== "" || parsed.password !== "") {
    throw new Error(`Refusing malformed managed OpenCode URL: ${url}`);
  }
  return url;
}

export function parseManagedStore(rawJson, storePath) {
  let parsed;
  try {
    parsed = JSON.parse(rawJson);
  } catch {
    throw new Error(`Managed OpenCode state at ${storePath} is not valid JSON`);
  }
  if (
    parsed === null ||
    typeof parsed !== "object" ||
    Array.isArray(parsed) ||
    parsed.schema_version !== MANAGED_STORE_SCHEMA_VERSION ||
    !Array.isArray(parsed.generations)
  ) {
    throw new Error(
      `Managed OpenCode state at ${storePath} must have schema_version=${MANAGED_STORE_SCHEMA_VERSION} and a generations array`,
    );
  }

  const liveCandidates = parsed.generations.filter(
    (entry) =>
      entry !== null &&
      typeof entry === "object" &&
      (entry.state === "active" || entry.state === "starting"),
  );

  if (liveCandidates.length === 0) {
    throw new Error(`No active or starting managed OpenCode generation in ${storePath}`);
  }
  if (liveCandidates.length > 1) {
    const summary = liveCandidates
      .map((entry) => `gen=${String(entry.generation_id ?? "?")} state=${String(entry.state)} pid=${String(entry.pid ?? "?")}`)
      .join(", ");
    throw new Error(
      `Ambiguous managed OpenCode state in ${storePath}: ${liveCandidates.length} active/starting generations (${summary}); refusing to guess`,
    );
  }

  const gen = liveCandidates[0];
  if (!Number.isSafeInteger(gen.pid) || gen.pid <= 0) {
    throw new Error(`Invalid PID in managed OpenCode generation ${String(gen.generation_id ?? "?")} (${storePath})`);
  }
  if (!Number.isSafeInteger(gen.port) || gen.port < 1 || gen.port > 65_535) {
    throw new Error(`Invalid port in managed OpenCode generation ${String(gen.generation_id ?? "?")} (${storePath})`);
  }
  if (
    typeof gen.password !== "string" ||
    gen.password.length === 0 ||
    /[\x00\r\n]/.test(gen.password)
  ) {
    throw new Error(
      `Missing or invalid password in managed OpenCode generation ${String(gen.generation_id ?? "?")} (${storePath})`,
    );
  }
  if (
    gen.args !== undefined &&
    (!Array.isArray(gen.args) || !gen.args.every((item) => typeof item === "string"))
  ) {
    throw new Error(`Invalid args in managed OpenCode generation ${String(gen.generation_id ?? "?")} (${storePath})`);
  }

  const url = deriveManagedUrl(gen.args ?? [], gen.port);
  return {
    generationId: gen.generation_id ?? null,
    state: gen.state,
    pid: gen.pid,
    port: gen.port,
    url,
    password: gen.password,
  };
}

export function verifyManagedProcess(pid, port, { psBin = DEFAULT_PS_BIN } = {}) {
  const result = spawnSync(psBin, ["-p", String(pid), "-o", "args="], {
    encoding: "utf8",
    timeout: PS_TIMEOUT_MS,
  });
  if (result.error) {
    throw new Error(`Failed to verify managed OpenCode PID ${pid} via ${psBin}: ${result.error.message}`);
  }
  if (result.status !== 0) {
    throw new Error(`Managed OpenCode PID ${pid} is not running (stale store.json entry)`);
  }
  const cmdline = (result.stdout || "").trim();
  if (cmdline.length === 0) {
    throw new Error(`Managed OpenCode PID ${pid} returned empty command line from ${psBin}`);
  }
  const hasOpenCode = /opencode/i.test(cmdline);
  const hasServe = /(?:^|\s)serve(?:\s|$)/.test(cmdline);
  const hasPort = new RegExp(`(?:^|\\s)--port(?:=|\\s+)${port}(?:\\s|$)`).test(cmdline);
  const isSharedService = /(?:^|\s)--service(?:\s|$)/.test(cmdline);
  if (!hasOpenCode || !hasServe || !hasPort || isSharedService) {
    throw new Error(
      `Managed OpenCode PID ${pid} does not match an active managed 'opencode serve --port ${port}' process`,
    );
  }
  return cmdline;
}

export function resolveDefaultPsBin() {
  return existsSync(DEFAULT_PS_BIN) ? DEFAULT_PS_BIN : "ps";
}

export function resolveManagedEndpoint({ env = process.env, psBin } = {}) {
  const storePath = resolveManagedStorePath(env);
  const raw = readRegularBoundedFile(storePath, MANAGED_STORE_MAX_BYTES);
  const record = parseManagedStore(raw, storePath);
  const configuredPs = typeof env.OPENCODE_MANAGED_PS_BIN === "string" ? env.OPENCODE_MANAGED_PS_BIN.trim() : "";
  const effectivePsBin = psBin || configuredPs || resolveDefaultPsBin();
  verifyManagedProcess(record.pid, record.port, { psBin: effectivePsBin });
  return { ...record, storePath };
}

export function buildExecPlan(argv, { env = process.env, targetBin, scriptPath, psBin } = {}) {
  const resolvedTarget = targetBin || env.OPENCODE_MANAGED_CLI_TARGET;
  if (!resolvedTarget || resolvedTarget.trim() === "") {
    throw new Error("OPENCODE_MANAGED_CLI_TARGET is not set; refusing to search PATH to avoid recursion");
  }
  const selfPath = scriptPath || fileURLToPath(import.meta.url);
  try {
    if (realpathSync(resolvedTarget) === realpathSync(selfPath)) {
      throw new Error(`Refusing recursive exec: target ${resolvedTarget} resolves to this wrapper`);
    }
  } catch (error) {
    if (error instanceof Error && error.message.startsWith("Refusing recursive exec:")) throw error;
    throw new Error(`Managed CLI target binary is not accessible at ${resolvedTarget}: ${error?.message ?? error}`);
  }

  const childEnv = { ...env };
  delete childEnv.OPENCODE_MANAGED_CLI_TARGET;
  delete childEnv.OPENCODE_MANAGED_PS_BIN;
  delete childEnv.OPENCODE_MANAGED_STORE;

  const classification = classifyCommand(argv);

  if (classification.action === "passthrough") {
    return { targetBin: resolvedTarget, args: [...argv], env: childEnv, classification };
  }

  if (classification.action === "refuse") {
    if (env.OPENCODE_ALLOW_SHARED_SERVICE === "1") {
      return {
        targetBin: resolvedTarget,
        args: [...argv],
        env: childEnv,
        classification: { action: "passthrough", reason: "allow-shared-service" },
      };
    }
    const err = new Error(
      `Refusing 'opencode ${classification.command}': OpenChamber manages the single OpenCode server on this host, and '${classification.command}' starts an unmanaged server on the shared database. Set OPENCODE_ALLOW_SHARED_SERVICE=1 only if you intentionally want a separate server.`,
    );
    err.exitCode = 2;
    throw err;
  }

  const endpoint = resolveManagedEndpoint({ env, psBin });
  const finalArgs = [
    ...argv.slice(0, classification.insertAt),
    "--server",
    endpoint.url,
    ...argv.slice(classification.insertAt),
  ];

  // Export credential ONLY in child env; clear legacy name so no stale value interferes.
  childEnv.OPENCODE_PASSWORD = endpoint.password;
  delete childEnv.OPENCODE_SERVER_PASSWORD;

  return {
    targetBin: resolvedTarget,
    args: finalArgs,
    env: childEnv,
    classification,
    endpoint: { url: endpoint.url, pid: endpoint.pid, port: endpoint.port, storePath: endpoint.storePath },
  };
}

export function main(argv = process.argv.slice(2), env = process.env) {
  try {
    const plan = buildExecPlan(argv, { env });
    if (typeof process.execve !== "function") {
      throw new Error("Node process.execve is unavailable (requires Node 24+ on POSIX)");
    }
    process.execve(plan.targetBin, [plan.targetBin, ...plan.args], plan.env);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    process.stderr.write(`opencode (managed wrapper): ${message}\n`);
    const code =
      error && typeof error === "object" && typeof error.exitCode === "number" ? error.exitCode : 1;
    process.exit(code);
  }
}

const isEntrypoint = (() => {
  if (!process.argv[1]) return false;
  try {
    return realpathSync(resolve(process.argv[1])) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
})();

if (isEntrypoint) {
  main();
}
