// Local description assets for OpenCode v2; these are not verbatim upstream.
// Registry transform sets the base. Session hooks restore shell's rebuilt text
// but leave subagent's appended agent list intact when our base is still there.
// Keep compatibility aliases, but reject v1 templates/fields rather than emit
// broken instructions. See tool-definitions/README.md and the paired tests.

import { readdirSync, readFileSync } from "node:fs"
import { homedir } from "node:os"
import { join } from "node:path"

// Resolved from $HOME rather than import.meta.dir: this file is symlinked into
// ~/.config/opencode/plugin/, and symlink resolution differs by runtime.
// TOOL_DEFINITIONS_DIR exists only so the port can be tested in isolation.
// An empty value is unset, not a directory (#2833): ?? kept "", so
// readdirSync("") threw into load()'s outer catch and every override
// silently disappeared.
const DIR = process.env.TOOL_DEFINITIONS_DIR || join(homedir(), ".config", "nix", "tool-definitions")

const ALIASES: Record<string, string> = { bash: "shell", task: "subagent" }

// Keep every skill explicitly loadable and preserve its body. Compact triggers
// are safer than hiding rarely-used workflows before measuring their recall.
export const SKILL_DESCRIPTIONS: Record<string, string> = {
  "agent-practices": "Plan safe AI-agent work: privacy, delegation, verification, permissions, secrets, dependencies, context, evaluation and approval; route specialized work.",
  "agents-md-writer": "Write/audit/slim AGENTS.md and CLAUDE.md: routing, evidence, done/git rules; grade rulebooks and de-identify company rules or templates.",
  "ai-army": "Launch named Claude Code sessions in chosen repos/folders with the configured launcher. Not delegation planning or existing-session coordination.",
  "opencode": "Use for OpenCode usage, configuration, troubleshooting, plugins, SDK/API, clients, tools, providers and V1-to-V2 migration.",
  "plan-tracking": "Record or check subscriptions, quotas, credits and plan limits; capture usage experiences and expectations with plan_info.",
  "prompt-writer": "Write, compress or debug agent prompts, task briefs, handoffs and reusable goals. For prompts/goals stages, load stage-goals first.",
  "report": "Report an OpenCode bug: collect diagnostics and reproduction context, then publish a GitHub issue with gh.",
  "research-capture": "Research submitted questions, notes, text or links; save a dated cited journal entry and INDEX.md line. Also owns SPEC_GOAL.txt.",
  "routing-config": "Change OpenCode models/providers or routing pools: visibility, targets, efforts, weights, schedules, budgets, autonomy and tuning.",
  "routing-review": "Audit or explain model pools, failover, weights, OpenChamber categories and quota longevity; recommend changes, require approval to apply.",
  "routing-usage": "Explain actual requests, tokens, cost and quota by session, provider, model, pool or day using route_usage; distinguish gaps from zero usage.",
  "skill-writer": "Create or fix Agent Skills folders and subagent definitions for Claude Code, Codex and OpenCode, including trigger and workflow tests.",
  "stage-goals": "Choose, run or edit prompts/goals stages: design, feature plan, implementation PR stacks and zero-context handoff issue.",
  "voice-transform-design": "Design or review Wispr Flow/dictation transforms, cleanup prompts, dictionary corrections or import snippets. Preserves identifiers and meaning.",
  "wispr-history-miner": "Mine Wispr Flow transcripts, flow.sqlite, backups or exports for mistranscriptions and missing dictionary entries; audit the dictionary.",
  "nix-config": "Orient work in the nix-darwin laptop flake: modules, packages, Homebrew, launchd, OpenCode/OpenChamber inputs and just build/switch workflow.",
  "update-opencode": "Update or repair this nix-darwin OpenCode/OpenChamber stack: fix the owned forks, refresh pins upward and build-test before activation.",
}

// These capabilities stay in Code Mode search; only their always-printed full
// signatures go away. Coordination tools remain executable after one search;
// do not preload the full messaging administration schema into non-comms tasks.
export const SEARCH_ONLY = [
  "comms_msg", "comms_topics", "comms_sessions", "opencode_session_move",
  "opencode_worktree_create", "opencode_worktree_list", "opencode_worktree_remove",
]

// execute already supplies on-demand discovery and execution. Routing/plan
// administration and MCP catalog management are not needed on every turn.
// UI/secret tools remain native: they cannot run in Code Mode's sandbox.
export const NATIVE_TO_SEARCH = [
  "plan_info", "route_adjust", "route_stats", "route_usage",
  "mcpx_discover", "mcpx_project", "mcpx_retract", "webfetch", "websearch",
]

function load() {
  const overrides = new Map<string, string>()
  try {
    for (const file of readdirSync(DIR)) {
      if (!file.endsWith(".txt")) continue
      // Deliberately NOT trimmed. Upstream imports these files verbatim, so they
      // carry a trailing newline. Trimming here would silently reformat.
      // One entry that cannot be read as a file (a dangling symlink, a
      // directory named *.txt, a permission error) is skipped on its own
      // (#1622): the outer catch is for the directory itself being
      // missing/unreadable, and letting a per-file throw escape the loop
      // silently dropped every definition after the bad entry.
      let body
      try {
        body = readFileSync(join(DIR, file), "utf8")
      } catch (err) {
        // Signal the skip (#1660): a present-but-unreadable override that
        // fails silently is indistinguishable from a missing file.
        console.warn(`tool-definitions: skipping unreadable ${file}: ${err instanceof Error ? err.message : String(err)}`)
        continue
      }
      if (!body.trim()) continue
      const name = file.slice(0, -4)
      const id = ALIASES[name] ?? name
      // Old 1.18.31 assets were injected verbatim into v2 requests (#audit,
      // 2026-12-10). Invalid assets must leave the upstream description intact.
      if ((id === "shell" || id === "subagent") &&
          (/\$\{[^}]+\}/.test(body) || /\b(?:subagent_type|task_id)\b|\bTask tool\b/.test(body))) {
        console.warn(`tool-definitions: skipping stale v1 ${file}; using upstream v2 description`)
        continue
      }
      // A file named for the v2 ID beats one named for its v1 alias.
      if (id !== name && overrides.has(id)) continue
      overrides.set(id, body)
    }
  } catch {
    // No directory, no overrides. Never break startup over a prompt asset.
  }
  return overrides
}

export default {
  id: "tool-definitions",
  async setup(ctx: any) {
    const overrides = load()
    if (ctx.skill?.transform) {
      await ctx.skill.transform((editor: any) => {
        for (const [id, description] of Object.entries(SKILL_DESCRIPTIONS)) {
          if (editor.get(id)?.description?.trim()) editor.update(id, (skill: any) => { skill.description = description })
        }
      })
    }
    // The tool transform is registered unconditionally: the context-diet
    // unpinning inside it must apply even when no description overrides
    // remain (#2564). Only the override-driven description writes and the
    // reapply hooks below are gated on a non-empty override set.
    await ctx.tool.transform((editor: any) => {
      // Clone options: never change the registration's namespace, executor,
      // schema, idempotence or permissions while changing catalog visibility.
      for (const id of [...SEARCH_ONLY, ...NATIVE_TO_SEARCH]) {
        if (!editor.get?.(id)) continue
        editor.update(id, (tool: any) => {
          const options = tool.options ?? {}
          const codemode = typeof options.codemode === "object" ? options.codemode : {}
          tool.options = { ...options, pinned: false, codemode: { ...codemode, pinned: false } }
        })
      }
      for (const [id, body] of overrides) {
        editor.update(id, (tool: any) => {
          tool.description = body
        })
      }
    })

    if (overrides.size === 0) return

    const reapply = (event: any) => {
      for (const [id, body] of overrides) {
        const tool = event.tools?.[id]
        // A missing/non-string description is not-yet-applied, not a
        // crash (#2795): startsWith on it threw inside the session
        // hook, breaking context generation instead of restoring the
        // override body.
        if (tool && !(typeof tool.description === "string" && tool.description.startsWith(body))) tool.description = body
      }
    }
    await ctx.session.hook("context", reapply)
    await ctx.session.hook("compaction", reapply)
    await ctx.session.hook("generate", reapply)
  },
}
