# tool-definitions

Local description assets applied by `../plugins/tool-definitions.ts` through
OpenCode v2 registry transforms and session hooks. They override descriptions,
not schemas or permissions. Delete an asset to use the installed description.

`shell.txt` and `subagent.txt` are concise v2 guidance, rewritten 2026-12-10.
The loader accepts old filename aliases (`bash`, `task`) but rejects unexpanded
templates and legacy Task fields for these tools, leaving upstream text intact.
Subagent's dynamically appended available-agent list is preserved. File/search
and mcpx descriptions are concise v2 guidance; query-only websearch does not
advertise unsupported modes or filters. `question` and `todowrite` remain older
copies; do not assume they match the installed runtime. Missing assets do not
deny tools.

The plugin also shortens selected skill triggers without changing bodies, paths
or invocation flags. Messaging, session and worktree signatures are found with
Code Mode search rather than always printed in full. Plan administration, web
fetch/search and mcpx catalog/project/retract tools move from native schemas to
unpinned Code Mode; mcpx_exec remains native. Discover the exact callable paths
with `execute` search before calling them; no tool is removed. A task that needs
one of these tools pays a lookup, so this is not a claim that lookup is free. Routing can register later and override this local
placement, so the fork's routing registrations must also allow Code Mode.
UI and secret-card tools remain native: their host UI cannot run in Code Mode.
Find more with `execute`'s `search`, or `mcpx search <task>` in the shell.

Run `node plugins/tool-definitions.test.mjs` for isolated loader/hook regressions.
No service starts, actual tool calls or live configuration edits occur. These
tests are not a captured provider-request schema or a live rollout check.

`scripts/context-diet-measurement-2026-12-14.json` records sanitized receipt and
capture provenance, including the missing historical config-hash limitation.
The old-runtime measurement moved four native tools, not all seven targeted;
the three routing tools require the fork change. Future captures record config
hashes, agent, request kind and fresh-history evidence in `.measurement.json`.
The warming checker resolves model > provider > global config policy; pass
project layers with repeated `--config`, or `--all-off` for an explicitly
historical all-off window. An allowed Opus warm is not a failure.
