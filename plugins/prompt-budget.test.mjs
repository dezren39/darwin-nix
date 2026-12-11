// SPDX-License-Identifier: MIT OR Apache-2.0
// Run: node plugins/prompt-budget.test.mjs
// Oracle: approved 4,500-char kernel / 150-char triggers; audited branch base.
// No live service/config edits. Output is a regenerated report, not a status file.
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { execFileSync } from "node:child_process"

const read = (path) => readFileSync(path, "utf8")
// Immutable comparison point, not a hand-maintained current-status claim.
const BASE = "81550a29"
const before = (path) => execFileSync("git", ["show", `${BASE}:${path}`], { encoding: "utf8" })
const chars = (text) => [...text].length
const row = (name, oldText, newText) => {
  const old = chars(oldText), now = chars(newText)
  console.log(`${name}: ${old} -> ${now} chars; ${old / 4} -> ${now / 4} estimated tokens; saved ${old - now} chars / ${(old - now) / 4} tokens`)
  return [old, now]
}
let oldInstructions = 0, newInstructions = 0
for (const name of ["work-strategies", "recordings", "worktrees"]) {
  const path = `instructions/${name}.md`
  const original = before(path), kernel = read(path)
  // Every byte after the original provenance line survives, including rules.
  assert.ok(read(`instructions/reference/${name}.md`).endsWith(original.slice(original.indexOf("\n") + 1)), `${name}: full original content preserved`)
  assert.ok(kernel.includes(`instructions/reference/${name}.md`), `${name}: accessible reference pointer`)
  const [old, now] = row(path, original, kernel)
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
  const original = before(path), current = read(path)
  assert.equal(current.replace(/^description: .+$/m, "description: <trigger>"), original.replace(/^description: .+$/m, "description: <trigger>"), `${name}: all non-description bytes intact`)
  assert.ok(chars(description(current)) <= 150, `${name}: trigger cap`)
  const [old, now] = row(`CUT 3 ${name}`, description(original), description(current))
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
  const original = before(`tool-definitions/${oldName}.txt`), current = read(`tool-definitions/${newName}.txt`)
  assert.doesNotMatch(current, /\$\{|\bsubagent_type\b|\btask_id\b|\bTask tool\b|generally be trusted/)
  const [old, now] = row(`CUT 4 ${newName} source`, original, current)
  oldTools += old; newTools += now
}
assert.ok(read("tool-definitions/subagent.txt").includes("sessionID"))
assert.ok(read("tool-definitions/subagent.txt").includes("verify its claims/tests yourself"))
row("CUT 4 source total (not captured request schemas)", "x".repeat(oldTools), "x".repeat(newTools))
console.log(`PASS: preserved references, kernel safety/budget, unchanged skill bodies, trigger caps and v2 sources; baseline ${BASE}`)
