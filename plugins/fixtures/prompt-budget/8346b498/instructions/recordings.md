# Record moments worth remembering

Explain discoveries, mistakes, wrong numbers, tool/review failures and instructive delegations to the user, then append:
`record '<json-or-loose-text>'`
It stamps time, cwd, repo/origin, HEAD and session; appends to `~/git/ai_recordings.jsonl` (`AI_RECORDINGS_FILE` overrides); malformed input is quarantined and failure is nonblocking. Never edit/rewrite existing lines; no pre-read needed. Include specific evidence, lesson, sentiment; for delegation include shape/models/time/what broke.
For installation, node fallback and examples read `~/.config/nix/instructions/reference/recordings.md`.
