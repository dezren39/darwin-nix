# tool-definitions

Local description assets applied by `../plugins/tool-definitions.ts` through
OpenCode v2 registry transforms and session hooks. They override descriptions,
not schemas or permissions. Delete an asset to use the installed description.

`shell.txt` and `subagent.txt` are concise v2 guidance, rewritten 2026-12-10.
The loader accepts old filename aliases (`bash`, `task`) but rejects unexpanded
templates and legacy Task fields for these tools, leaving upstream text intact.
Subagent's dynamically appended available-agent list is preserved. Other assets
are older copies from 1.18.31; do not assume they match the installed runtime.
`todowrite` is a no-op if that tool is absent; missing files do not deny tools.

Run `node plugins/tool-definitions.test.mjs` for isolated loader/hook regressions.
No service starts, actual tool calls or live configuration edits occur. These
tests are not a captured provider-request schema or a live rollout check.
