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
const DIR = process.env.TOOL_DEFINITIONS_DIR ?? join(homedir(), ".config", "nix", "tool-definitions")

const ALIASES: Record<string, string> = { bash: "shell", task: "subagent" }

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
    if (overrides.size === 0) return

    await ctx.tool.transform((editor: any) => {
      for (const [id, body] of overrides) {
        editor.update(id, (tool: any) => {
          tool.description = body
        })
      }
    })

    const reapply = (event: any) => {
      for (const [id, body] of overrides) {
        const tool = event.tools?.[id]
        if (tool && !tool.description.startsWith(body)) tool.description = body
      }
    }
    await ctx.session.hook("context", reapply)
    await ctx.session.hook("compaction", reapply)
    await ctx.session.hook("generate", reapply)
  },
}
