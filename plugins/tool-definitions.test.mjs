// SPDX-License-Identifier: MIT OR Apache-2.0
// Harness for plugins/tool-definitions.ts. Run: node plugins/tool-definitions.test.mjs
// Uses only fixture definition files in a temp dir (via the plugin's own
// TOOL_DEFINITIONS_DIR isolation hook) and a mock ctx. It never touches the
// real ~/.config/nix/tool-definitions and never spawns the CLI.

import assert from "node:assert/strict"
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { fileURLToPath } from "node:url"

const ROOT = await mkdtemp(join(tmpdir(), "tool-definitions-test-"))

let passed = 0
const test = async (name, fn) => {
  try {
    await fn()
    passed++
    console.log(`  ok  ${name}`)
  } catch (err) {
    console.error(`FAIL  ${name}\n      ${err.message}`)
    process.exitCode = 1
  }
}

// The plugin resolves its definitions dir from the environment at import
// time, so each scenario sets TOOL_DEFINITIONS_DIR and imports a fresh copy
// of the module (query string busts the ESM cache).
let importSeq = 0
const loadPlugin = async (dir) => {
  if (dir === null) delete process.env.TOOL_DEFINITIONS_DIR
  else process.env.TOOL_DEFINITIONS_DIR = dir
  const mod = await import(`./tool-definitions.ts?case=${++importSeq}`)
  return mod.default
}

// A mock v2 ctx recording exactly what setup() registers: the tool.transform
// callback (applied to a recording editor) and the session hooks.
const makeCtx = () => {
  const rec = { updates: new Map(), hooks: new Map(), transforms: 0 }
  const ctx = {
    tool: {
      transform: async (fn) => {
        rec.transforms++
        const editor = {
          update: (id, mutate) => {
            const tool = { description: "<original>" }
            mutate(tool)
            rec.updates.set(id, tool.description)
          },
        }
        await fn(editor)
      },
    },
    session: {
      hook: async (name, fn) => rec.hooks.set(name, fn),
    },
  }
  return { ctx, rec }
}

// Capture console.warn calls made during a plugin setup() (load() runs
// inside setup), returning the list of messages.
const captureWarns = async (fn) => {
  const warns = []
  const orig = console.warn
  console.warn = (...args) => warns.push(args.join(" "))
  try {
    await fn()
  } finally {
    console.warn = orig
  }
  return warns
}

const fixtureDir = async (name, files) => {
  const dir = join(ROOT, name)
  await mkdir(dir, { recursive: true })
  for (const [file, body] of files) await writeFile(join(dir, file), body)
  return dir
}

console.log("\n# tool-definitions: loading and aliases")

await test("shipped search and file descriptions are concise, current v2 guidance", async () => {
  const { readFile } = await import("node:fs/promises")
  for (const name of ["edit", "write", "glob", "grep", "skill", "webfetch", "websearch"]) {
    const body = await readFile(new URL(`../tool-definitions/${name}.txt`, import.meta.url), "utf8")
    assert.ok(body.trim().length > 40, `${name}: positive control`)
    const budget = name === "edit" ? 650 : 300
    assert.ok(body.length <= budget, `${name}: description budget exceeded (${body.length} > ${budget})`)
    assert.doesNotMatch(body, /\b(?:Bash tool|Task tool)\b|\{\{year\}\}|Domain filtering|live crawling|Search types/, `${name}: no unavailable fields/tools`)
  }
})

await test("Nix wrapper roots the shipped plugin and immutable definition directory", async () => {
  const { readFile, readdir } = await import("node:fs/promises")
  const source = await readFile(new URL("../flake.nix", import.meta.url), "utf8")
  const start = source.indexOf("        opencode =\n")
  const end = source.indexOf("        # Not built here:", start)
  assert.ok(start >= 0 && end > start, "nonempty real wrapper declaration is the premise")
  const wrapper = source.slice(start, end)
  // Oracle: the activation contract requires these Nix source paths, not a
  // mutable HOME checkout. The full deploy then checks the realized artifacts.
  assert.match(wrapper, /--set TOOL_DEFINITIONS_DIR "\$\{\.\/tool-definitions\}"/)
  assert.match(wrapper, /ln -s "\$\{\.\/plugins\/tool-definitions\.ts\}" "\$out\/libexec\/opencode-tool-definitions\.ts"/)
  assert.doesNotMatch(wrapper, /TOOL_DEFINITIONS_DIR[^\n]*(?:HOME|\.config)/)
  const expected = ["edit", "glob", "grep", "mcpx_discover", "mcpx_exec", "mcpx_project", "mcpx_retract", "question", "shell", "skill", "subagent", "todowrite", "webfetch", "websearch", "write"]
  const directory = new URL("../tool-definitions/", import.meta.url)
  const files = (await readdir(directory)).filter(name => name.endsWith(".txt")).sort()
  assert.deepEqual(files, expected.map(name => `${name}.txt`), "exact approved 15-file description set")
  for (const name of files) assert.ok((await readFile(new URL(name, directory), "utf8")).trim().length > 0, `${name}: nonempty`)
  const plugin = await readFile(new URL("./tool-definitions.ts", import.meta.url), "utf8")
  assert.match(plugin, /process\.env\.TOOL_DEFINITIONS_DIR/)
})

await test("stale v1 shell/subagent descriptions never replace upstream v2 tools", async () => {
  const dir = await fixtureDir("stale-v1", [
    ["bash.txt", "${intro}\nOS: ${os}"],
    ["task.txt", "Use the Task tool with subagent_type and task_id"],
    ["grep.txt", "VALID GREP BODY"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.equal(rec.updates.has("shell"), false)
  assert.equal(rec.updates.has("subagent"), false)
  assert.equal(rec.updates.get("grep"), "VALID GREP BODY", "positive control")
  assert.equal(warns.length, 2)
  for (const hook of rec.hooks.values()) {
    const event = { tools: { shell: { description: "V2 shell" }, subagent: { description: "V2 child\nAvailable subagents: general" } } }
    hook(event)
    assert.equal(event.tools.shell.description, "V2 shell")
    assert.equal(event.tools.subagent.description, "V2 child\nAvailable subagents: general")
  }
})

await test("v2-named files also reject stale templates and legacy task fields", async () => {
  const dir = await fixtureDir("stale-v2", [
    ["shell.txt", "${commandSection}"],
    ["subagent.txt", "subagent_type task_id"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.equal(rec.transforms, 1)
  assert.equal(rec.hooks.size, 0)
  assert.equal(warns.length, 2)
})

await test("v1 alias files map to v2 ids; plain files keep their id; bodies untrimmed", async () => {
  const dir = await fixtureDir("basic", [
    ["bash.txt", "SHELL BODY\n"],
    ["task.txt", "SUBAGENT BODY"],
    ["edit.txt", "EDIT BODY\n\n"],
  ])
  const plugin = await loadPlugin(dir)
  assert.equal(plugin.id, "tool-definitions")
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.deepEqual(warns, [], "all-valid case produces no spurious signal")
  assert.equal(rec.updates.get("shell"), "SHELL BODY\n")
  assert.equal(rec.updates.get("subagent"), "SUBAGENT BODY")
  assert.equal(rec.updates.get("edit"), "EDIT BODY\n\n") // deliberately NOT trimmed
  assert.equal(rec.updates.has("bash"), false)
  assert.equal(rec.updates.has("task"), false)
  assert.deepEqual([...rec.hooks.keys()].sort(), ["compaction", "context", "generate"])
})

await test("reapply restores the body when a tool entry has no string description (#2795)", async () => {
  const dir = await fixtureDir("reapply-nodesc", [["edit.txt", "EDIT BODY"]])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  for (const hook of rec.hooks.values()) {
    for (const description of [undefined, null, 42]) {
      const event = { tools: { edit: { description } } }
      hook(event)
      assert.equal(event.tools.edit.description, "EDIT BODY")
    }
    // Positive control: an already-applied body with appended text is left alone.
    const applied = { tools: { edit: { description: "EDIT BODY plus appended list" } } }
    hook(applied)
    assert.equal(applied.tools.edit.description, "EDIT BODY plus appended list")
  }
})

await test("v2 file beats its v1 alias — alias written first", async () => {
  const dir = await fixtureDir("v2wins-a", [
    ["bash.txt", "V1 ALIAS BODY"],
    ["shell.txt", "V2 BODY"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  assert.equal(rec.updates.get("shell"), "V2 BODY")
  assert.equal(rec.updates.size, 1)
})

await test("v2 file beats its v1 alias — v2 written first", async () => {
  const dir = await fixtureDir("v2wins-b", [
    ["shell.txt", "V2 BODY"],
    ["bash.txt", "V1 ALIAS BODY"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  assert.equal(rec.updates.get("shell"), "V2 BODY")
  assert.equal(rec.updates.size, 1)
})

await test("whitespace-only files and non-.txt files are skipped", async () => {
  const dir = await fixtureDir("skips", [
    ["shell.txt", "  \n\t\n"],
    ["notes.md", "NOT A DEFINITION"],
    ["edit.txt", "EDIT BODY"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  assert.deepEqual([...rec.updates.keys()], ["edit"])
})

await test("a dir with no usable definitions still registers the unpinning transform and does not throw", async () => {
  const dir = await fixtureDir("empty", [["shell.txt", "\n"]])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  assert.equal(rec.transforms, 1)
  assert.equal(rec.hooks.size, 0)
  assert.equal(rec.updates.size, 0)
})

await test("missing definitions dir still registers the unpinning transform and does not throw", async () => {
  const plugin = await loadPlugin(join(ROOT, "does-not-exist"))
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.deepEqual(warns, [], "missing-directory case stays silent")
  assert.equal(rec.transforms, 1)
  assert.equal(rec.hooks.size, 0)
  assert.equal(rec.updates.size, 0)
})

await test("a dangling-symlink .txt entry is skipped; its valid neighbours still load (#1622)", async () => {
  const dir = await fixtureDir("dangling", [
    ["aaa.txt", "AAA BODY"],
    ["zzz.txt", "ZZZ BODY"],
  ])
  await symlink(join(dir, "no-such-target.txt"), join(dir, "broken.txt"))
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.equal(warns.length, 1, `expected one warn naming the skipped file, got: ${JSON.stringify(warns)}`)
  assert.ok(warns[0].includes("broken.txt"), `warn names the skipped file: ${warns[0]}`)
  assert.equal(rec.updates.get("aaa"), "AAA BODY")
  assert.equal(rec.updates.get("zzz"), "ZZZ BODY")
  assert.equal(rec.updates.has("broken"), false)
  assert.equal(rec.updates.size, 2)
})

await test("a directory named *.txt is skipped; its valid neighbours still load (#1622)", async () => {
  const dir = await fixtureDir("dir-entry", [
    ["aaa.txt", "AAA BODY"],
    ["zzz.txt", "ZZZ BODY"],
  ])
  await mkdir(join(dir, "mid.txt"))
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.equal(warns.length, 1, `expected one warn naming the skipped file, got: ${JSON.stringify(warns)}`)
  assert.ok(warns[0].includes("mid.txt"), `warn names the skipped file: ${warns[0]}`)
  assert.equal(rec.updates.get("aaa"), "AAA BODY")
  assert.equal(rec.updates.get("zzz"), "ZZZ BODY")
  assert.equal(rec.updates.has("mid"), false)
  assert.equal(rec.updates.size, 2)
})

await test("messaging and web lookup schemas are loaded on demand, not removed", async () => {
  const { SEARCH_ONLY, NATIVE_TO_SEARCH } = await import("./tool-definitions.ts")
  assert.ok(SEARCH_ONLY.includes("comms_msg"), "messaging lookup replaces unconditional full-signature preload")
  for (const id of ["webfetch", "websearch"]) assert.ok(NATIVE_TO_SEARCH.includes(id), `${id}: searchable Code Mode entry`)
  for (const id of ["shell", "read", "edit", "write", "patch", "openchamber_render", "openchamber_secret"]) {
    assert.equal(NATIVE_TO_SEARCH.includes(id), false, `${id}: retain model file/UI tool policy`)
  }
})

await test("search-only tools retain schemas, executors, namespace, idempotence and permission", async () => {
  const { SEARCH_ONLY, NATIVE_TO_SEARCH } = await import("./tool-definitions.ts")
  const all = [...SEARCH_ONLY, ...NATIVE_TO_SEARCH]
  const dir = await fixtureDir("visibility", [["skill.txt", "LOAD SKILL BODY"]])
  const plugin = await loadPlugin(dir)
  const execute = () => "oracle"
  const tools = new Map(all.map(id => [id, { description: "original", input: { type: "object" }, execute,
    options: { namespace: "comms", codemode: { pinned: true, idempotent: true }, permission: "edit" } }]))
  tools.set("shell", { options: { codemode: false } })
  const original = new Map([...tools].map(([id, tool]) => [id, { ...tool, options: structuredClone(tool.options) }]))
  await plugin.setup({ tool: { transform: async fn => fn({ get: id => tools.get(id), update: (id, fn) => {
    if (tools.has(id)) fn(tools.get(id))
  } }) }, session: { hook: async () => {} } })
  for (const id of all) {
    const tool = tools.get(id), old = original.get(id)
    assert.equal(tool.options.codemode.pinned, false)
    assert.equal(tool.options.pinned, false)
    assert.equal(tool.input, old.input)
    assert.equal(tool.execute, old.execute)
    for (const field of ["namespace", "permission"]) assert.equal(tool.options[field], old.options[field])
    assert.equal(tool.options.codemode.idempotent, true)
  }
  assert.deepEqual(tools.get("shell"), original.get("shell"), "core terminal tool remains native")
})

await test("search-only tools stay unpinned with an empty overrides directory (#2564)", async () => {
  const { SEARCH_ONLY, NATIVE_TO_SEARCH } = await import("./tool-definitions.ts")
  const all = [...SEARCH_ONLY, ...NATIVE_TO_SEARCH]
  const dir = await fixtureDir("visibility-empty", [])
  const plugin = await loadPlugin(dir)
  const execute = () => "oracle"
  const tools = new Map(all.map(id => [id, { description: "original", input: { type: "object" }, execute,
    options: { namespace: "comms", codemode: { pinned: true, idempotent: true }, permission: "edit" } }]))
  tools.set("shell", { options: { codemode: false } })
  const original = new Map([...tools].map(([id, tool]) => [id, { ...tool, options: structuredClone(tool.options) }]))
  await plugin.setup({ tool: { transform: async fn => fn({ get: id => tools.get(id), update: (id, fn) => {
    if (tools.has(id)) fn(tools.get(id))
  } }) }, session: { hook: async () => {} } })
  for (const id of all) {
    const tool = tools.get(id), old = original.get(id)
    assert.equal(tool.options.codemode.pinned, false, `${id} codemode unpinned`)
    assert.equal(tool.options.pinned, false, `${id} unpinned`)
    assert.equal(tool.description, "original", `${id} description untouched`)
    assert.equal(tool.input, old.input)
    assert.equal(tool.execute, old.execute)
  }
  assert.deepEqual(tools.get("shell"), original.get("shell"), "core terminal tool remains native")
})

await test("missing or empty skill descriptions are not promoted into default triggers", async () => {
  for (const description of [undefined, "", "  "]) {
    const skill = { id: "plan-tracking", description, content: "complete workflow", path: "/skills/plan-tracking/SKILL.md", autoinvoke: true }
    const original = structuredClone(skill)
    const dir = await fixtureDir(`hidden-skill-${importSeq}`, [["skill.txt", "LOAD SKILL BODY"]])
    const plugin = await loadPlugin(dir)
    const { ctx } = makeCtx()
    ctx.skill = { transform: async fn => fn({ get: id => id === skill.id ? skill : undefined, update: (id, fn) => fn(skill) }) }
    await plugin.setup(ctx)
    assert.deepEqual(skill, original, "a trigger rewrite must not advertise a previously empty/missing description")
  }
})

await test("compact skill triggers preserve bodies, paths and explicit invocation", async () => {
  const { SKILL_DESCRIPTIONS } = await import("./tool-definitions.ts")
  assert.ok(Object.keys(SKILL_DESCRIPTIONS).length >= 15, "positive control: shipped inventory")
  const skills = new Map(Object.keys(SKILL_DESCRIPTIONS).map(id => [id, { id, description: "long trigger",
    content: "complete unchanged workflow", path: `/skills/${id}/SKILL.md`, autoinvoke: true }]))
  const original = structuredClone(skills)
  const dir = await fixtureDir("skills", [["skill.txt", "LOAD SKILL BODY"]])
  const plugin = await loadPlugin(dir)
  const { ctx } = makeCtx()
  ctx.skill = { transform: async fn => fn({ get: id => skills.get(id), update: (id, fn) => fn(skills.get(id)) }) }
  await plugin.setup(ctx)
  for (const [id, skill] of skills) {
    assert.ok(skill.description.length <= 160, `${id}: compact trigger budget`)
    assert.deepEqual({ ...skill, description: "long trigger" }, original.get(id), `${id}: only description changes`)
  }
  for (const [id, terms] of Object.entries({ opencode: ["V1-to-V2", "SDK/API"], "voice-transform-design": ["Wispr", "dictionary"],
    "routing-config": ["weights", "budgets"], "stage-goals": ["design", "implementation"], "skill-writer": ["Codex", "trigger"] })) {
    for (const term of terms) assert.ok(skills.get(id).description.includes(term), `${id}: trigger ${term}`)
  }
})

console.log("\n# tool-definitions: session reapply hooks")

await test("shipped assets deliver v2 fields and preserve dynamic child lists", async () => {
  const plugin = await loadPlugin(fileURLToPath(new URL("../tool-definitions/", import.meta.url)))
  const { ctx, rec } = makeCtx()
  const warns = await captureWarns(async () => plugin.setup(ctx))
  assert.deepEqual(warns, [])
  assert.ok(rec.updates.get("shell").startsWith("Run terminal commands"))
  assert.ok(rec.updates.get("subagent").includes("Use sessionID"))
  assert.ok(rec.updates.get("subagent").includes("verify its claims/tests yourself"))
  for (const id of ["shell", "subagent"]) {
    assert.doesNotMatch(rec.updates.get(id), /\$\{|\bsubagent_type\b|\btask_id\b|\bTask tool\b/)
  }
  for (const hook of rec.hooks.values()) {
    const description = rec.updates.get("subagent") + "\nAvailable subagents: general, explore"
    const event = { tools: { shell: { description: "zsh" }, subagent: { description } } }
    hook(event)
    assert.ok(event.tools.shell.description.startsWith("Run terminal commands"))
    assert.equal(event.tools.subagent.description, description)
  }
})

await test("reapply restores a clobbered description and leaves an appended list intact", async () => {
  const dir = await fixtureDir("reapply", [
    ["shell.txt", "SHELL BODY\n"],
    ["task.txt", "SUBAGENT BODY"],
  ])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  for (const name of ["context", "compaction", "generate"]) {
    const hook = rec.hooks.get(name)
    assert.equal(typeof hook, "function", `${name} hook registered`)
    const event = {
      tools: {
        // shell's built-in rebuilds its description wholesale per request.
        shell: { description: "zsh" },
        // subagent's built-in appends its agent list after the base text.
        subagent: { description: "SUBAGENT BODYAvailable subagents: a, b" },
      },
    }
    hook(event)
    assert.equal(event.tools.shell.description, "SHELL BODY\n", `${name}: shell restored`)
    assert.equal(
      event.tools.subagent.description,
      "SUBAGENT BODYAvailable subagents: a, b",
      `${name}: subagent's appended list kept`,
    )
  }
})

await test("reapply ignores tools that are absent from the event", async () => {
  const dir = await fixtureDir("reapply-absent", [["shell.txt", "SHELL BODY"]])
  const plugin = await loadPlugin(dir)
  const { ctx, rec } = makeCtx()
  await plugin.setup(ctx)
  const hook = rec.hooks.get("context")
  hook({ tools: {} })
  hook({})
  hook({ tools: { other: { description: "untouched" } } })
})

await test("empty TOOL_DEFINITIONS_DIR falls back to the default dir (#2833)", async () => {
  const home = join(ROOT, "empty-env-home")
  const defs = join(home, ".config", "nix", "tool-definitions")
  await mkdir(defs, { recursive: true })
  await writeFile(join(defs, "shell.txt"), "DEFAULT DIR SHELL BODY")
  const prevHome = process.env.HOME
  process.env.HOME = home
  try {
    const plugin = await loadPlugin("")
    const { ctx, rec } = makeCtx()
    await plugin.setup(ctx)
    assert.equal(rec.updates.get("shell"), "DEFAULT DIR SHELL BODY")
  } finally {
    if (prevHome === undefined) delete process.env.HOME
    else process.env.HOME = prevHome
  }
})

await rm(ROOT, { recursive: true, force: true })
console.log(`\ntool-definitions: ${passed} tests passed`)
if (process.exitCode) console.error("tool-definitions: FAILURES above")
