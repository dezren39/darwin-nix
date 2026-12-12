// SPDX-License-Identifier: MIT OR Apache-2.0
// Run: node plugins/prompt-budget.test.mjs
// Oracle: approved 4,500-char kernel / 150-char triggers; immutable measurements
// and normalized-source digests from audited branch base 81550a29.
// No live service/config edits. Output is a regenerated report, not a status file.
import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { readFileSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const BASE = "81550a29"
const BASELINE = {
  instructions: {
    "work-strategies": {
      originalChars: 22487,
      originalBodySha256: "be542003bd416fecf26b907c736c0bbea709d04f008dcab809d9f9766d70da86",
      referenceSha256: "cdc71e66939b5e1da50d159c5f8e794719e8a85dba7213866af7013341bf766c",
    },
    recordings: {
      originalChars: 4353,
      originalBodySha256: "a54d7c4754661ea9e6ffd32c14568bb74a7c62fd0164e626949e98207819e18f",
      referenceSha256: "d813d5dc7d2f19493f8befd5c318a7c6a930bcedcf82ad68068725d28c33d9c7",
    },
    worktrees: {
      originalChars: 3040,
      originalBodySha256: "f469593156f6c85433c2485567b2fa9e21c84fd762d034fb30a9ed62e04eece0",
      referenceSha256: "1d72ae426261154614c008beba2328190145c6029c720d563d5b5650ac126f51",
    },
  },
  skills: {
    delegate: {
      originalDescriptionChars: 973,
      normalizedSha256: "e255623d761247fd35d3c98bedca5bcec6734546f82c1530aeca796fb8cb8926",
    },
    "mcpx-scripts": {
      originalDescriptionChars: 802,
      normalizedSha256: "debc62b496c1274a9030dc17ec9a77bce97d0647303640b78e2d515aa999b0ed",
    },
    "merge-first": {
      originalDescriptionChars: 408,
      normalizedSha256: "58944cca825a7bfaa24d4667b8d03cdc43f726c0324e23ed00d6f7a8ed3a99cb",
    },
  },
  tools: {
    bash: { originalChars: 1269 },
    task: { originalChars: 2305 },
  },
}

// The test runs both from the repository and in the hermetic plugins check,
// which supplies PROMPT_BUDGET_SOURCE_ROOT with only these source inputs.
const SOURCE_ROOT = resolve(
  process.env.PROMPT_BUDGET_SOURCE_ROOT ?? resolve(dirname(fileURLToPath(import.meta.url)), ".."),
)
const read = (path) => readFileSync(resolve(SOURCE_ROOT, path), "utf8")
const sha256 = (text) => createHash("sha256").update(text).digest("hex")
const chars = (text) => [...text].length
const row = (name, oldText, newText) => {
  const old = chars(oldText), now = chars(newText)
  console.log(`${name}: ${old} -> ${now} chars; ${old / 4} -> ${now / 4} estimated tokens; saved ${old - now} chars / ${(old - now) / 4} tokens`)
  return [old, now]
}

let oldInstructions = 0, newInstructions = 0
for (const name of ["work-strategies", "recordings", "worktrees"]) {
  const path = `instructions/${name}.md`
  const kernel = read(path)
  const referencePath = `instructions/reference/${name}.md`
  const reference = read(referencePath)
  const provenance = reference.indexOf("Upstream provenance:")
  assert.notEqual(provenance, -1, `${name}: original-source provenance is present`)
  const provenanceSeparator = reference.indexOf("\n\n", provenance)
  assert.notEqual(provenanceSeparator, -1, `${name}: original body follows provenance`)
  const originalBodyStart = provenanceSeparator + 1
  assert.equal(
    sha256(reference.slice(originalBodyStart)),
    BASELINE.instructions[name].originalBodySha256,
    `${name}: original body after its provenance line matches the audited source digest`,
  )
  assert.equal(
    sha256(reference),
    BASELINE.instructions[name].referenceSha256,
    `${name}: preserved reference snapshot is unchanged`,
  )
  assert.ok(kernel.includes(referencePath), `${name}: accessible reference pointer`)
  const [old, now] = row(path, "x".repeat(BASELINE.instructions[name].originalChars), kernel)
  oldInstructions += old; newInstructions += now
}
assert.ok(newInstructions <= 4500, `kernel budget: ${newInstructions} > 4500`)
row("CUT 1 total", "x".repeat(oldInstructions), "x".repeat(newInstructions))

const strategies = read("instructions/work-strategies.md")
const trees = read("instructions/worktrees.md")
const recording = read("instructions/recordings.md")
for (const rule of ["Verify, never relay", "original command's exit code", "independent oracle", "Never alter tests", "Never turn errors", "**delegate**", "**mcpx-scripts**", "never chat", "don't poll/sleep", "Negative"]) {
  if (rule === "Negative") assert.ok(strategies.includes("negative claims need search scope"))
  else assert.ok(strategies.includes(rule), `required kernel rule: ${rule}`)
}
for (const rule of ["`/var/`", "`/tmp`", "origin/main", "tools.opencode.session.move", "never `git add .`", "git remote get-url origin", "git reset --hard", "git restore", "git checkout --", "git push --force", "Never discard others'"]) {
  assert.ok(trees.includes(rule), `required worktree rule: ${rule}`)
}
for (const rule of ["record '<json-or-loose-text>'", "Never edit/rewrite", "nonblocking", "AI_RECORDINGS_FILE", "delegation include"]) {
  assert.ok(recording.includes(rule), `required recording rule: ${rule}`)
}

const description = (text) => {
  const match = text.match(/^description: (.+)$/m)
  assert.ok(match, "positive control: description exists")
  return match[1].startsWith('"') ? JSON.parse(match[1]) : match[1]
}
let oldDescriptions = 0, newDescriptions = 0
for (const name of ["delegate", "mcpx-scripts", "merge-first"]) {
  const path = `.agents/skills/${name}/SKILL.md`
  const current = read(path)
  assert.equal(
    sha256(current.replace(/^description: .+$/m, "description: <trigger>")),
    BASELINE.skills[name].normalizedSha256,
    `${name}: all non-description bytes match the audited source`,
  )
  assert.ok(chars(description(current)) <= 150, `${name}: trigger cap`)
  const [old, now] = row(`CUT 3 ${name}`, "x".repeat(BASELINE.skills[name].originalDescriptionChars), description(current))
  oldDescriptions += old; newDescriptions += now
}
row("CUT 3 branch global total", "x".repeat(oldDescriptions), "x".repeat(newDescriptions))
if (process.argv.includes("--personal")) {
  const personal = read(`${process.env.HOME}/.agents/skills/fix-opencode-patches/SKILL.md`)
  assert.ok(chars(description(personal)) <= 150, "personal trigger cap")
  row("CUT 3 personal (before = audited 595 chars)", "x".repeat(595), description(personal))
}

let oldTools = 0, newTools = 0
for (const [oldName, newName] of [["bash", "shell"], ["task", "subagent"]]) {
  const current = read(`tool-definitions/${newName}.txt`)
  assert.doesNotMatch(current, /\$\{|\bsubagent_type\b|\btask_id\b|\bTask tool\b|generally be trusted/)
  const [old, now] = row(`CUT 4 ${newName} source`, "x".repeat(BASELINE.tools[oldName].originalChars), current)
  oldTools += old; newTools += now
}
assert.ok(read("tool-definitions/subagent.txt").includes("sessionID"))
assert.ok(read("tool-definitions/subagent.txt").includes("verify its claims/tests yourself"))
row("CUT 4 source total (not captured request schemas)", "x".repeat(oldTools), "x".repeat(newTools))
console.log(`PASS: preserved references, kernel safety/budget, unchanged skill bodies, trigger caps and v2 sources; baseline ${BASE}`)
