// Checks the shell force-push deny rules in opencode-global.jsonc against
// OpenCode's own shell scanner (ShellParse.scan) and permission matcher
// (Wildcard.match), the code that decides real shell calls. Run from an
// OpenCode checkout's packages/core with its dependencies installed:
//
//   OPENCODE_CORE_SRC=<opencode>/packages/core/src bun run <this file> [path/to/opencode-global.jsonc]
//
// Exits 1 if a force-push form is allowed or an ordinary command is refused.
// The heredoc case is the 2026-12-15 13:14Z refusal of a Teams message that
// mentioned "unpushed commits"; leading-"*" rules matched its heredoc text.
import { readFileSync } from "node:fs"
import path from "node:path"

const src = process.env.OPENCODE_CORE_SRC
if (!src) throw new Error("Set OPENCODE_CORE_SRC to an OpenCode checkout's packages/core/src")
// Use the checkout's own effect so ShellParse and this script share one runtime.
const { Effect, Result } = await import(Bun.resolveSync("effect", src))
const { ShellParse } = await import(path.join(src, "shell/parse.ts"))
const { Wildcard } = await import(path.join(src, "util/wildcard.ts"))

const configPath = process.argv[2] ?? path.join(import.meta.dir, "..", "opencode-global.jsonc")
const text = readFileSync(configPath, "utf8")
const block = /"permissions":\s*(\[[\s\S]*?\n\s*\])/.exec(text)?.[1]
if (!block) throw new Error(`no permissions array in ${configPath}`)
type Rule = { action: string; resource: string; effect: "allow" | "deny" | "ask" }
const rules: Rule[] = JSON.parse(block.replace(/,(\s*\])/, "$1"))

// Last matching rule wins, as in OpenCode's PermissionPolicy.
const effectOf = (resource: string) =>
  rules.findLast((rule) => Wildcard.match("shell", rule.action) && Wildcard.match(resource, rule.resource))?.effect

const mustDeny: Record<string, string> = {
  force: "git push --force origin main",
  force_with_lease: "git push --force-with-lease origin main",
  f_last: "git push origin main -f",
  f_first: "git push -f origin main",
  plus_refspec: "git push origin +main",
  plus_src_dst: "git push origin +a:b",
  dash_C: "git -C repo push --force",
  dash_c: "git -c push.default=current push -f",
  two_spaces: "git  push --force",
  and_chain: "cd repo && git push -f",
  semicolon: "true; git push --force",
  subshell: "(cd repo && git push -f)",
  env_assignment: "GIT_TRACE=1 git push -f",
  env_command: "env GIT_TRACE=1 git push --force",
  command_builtin: "command git push --force",
  absolute_path: "/usr/bin/git push --force",
  bash_c: "bash -c 'git push --force'",
  combined_fu: "git push -fu origin main",
  combined_uf: "git push -uf origin main",
  combined_dash_C: "git -C repo push -fu origin main",
  combined_qf: "git push -qf origin main",
  combined_vf: "git push -vf origin main",
}
const mustAllow: Record<string, string> = {
  heredoc_message: "~/lead/teams-chat/send --bot sre --conv C1 <<'EOF'\nCheck ~/git repos for unpushed commits + make a git bundle -f first\nEOF",
  quoted_argument: 'echo "git repos have unpushed commits + more"',
  gh_body: 'gh pr comment 1 --body "unpushed + done -f"',
  push_upstream: "git push -u origin feature",
  push_upstream_fix_branch: "git push -u origin fix-flaky",
  push_verbose: "git push -v origin main",
  push_follow_tags: "git push --follow-tags origin main",
  push_upstream_fork: "git push -u fork main",
  push_plain: "git push origin main",
  bundle: "git bundle create x.bundle --all",
}

const resourcesOf = async (command: string) => {
  const scanned = await Effect.runPromise(
    Effect.result(ShellParse.scan(command, "bash", "/tmp", { home: "/home/check", path: "/usr/bin:/bin" })),
  )
  if (Result.isFailure(scanned)) return null
  return scanned.success.commands.map((entry: { resource: string }) => entry.resource)
}

let failures = 0
for (const [want, cases] of [["deny", mustDeny], ["allow", mustAllow]] as const) {
  for (const [name, command] of Object.entries(cases)) {
    const resources = await resourcesOf(command)
    // An unscannable command is refused outright whenever any shell deny exists.
    const got = resources === null ? "deny" : resources.some((r) => effectOf(r) === "deny") ? "deny" : "allow"
    const ok = got === want
    if (!ok) failures++
    console.log(`${ok ? "ok  " : "FAIL"} ${want.padEnd(5)} ${name}: ${got}`)
  }
}
console.log(failures ? `${failures} failure(s)` : "all force-push deny cases pass")
process.exit(failures ? 1 : 0)
