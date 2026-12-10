# Durable, isolated worktrees

Never create git worktrees under `/var/`, `/var/folders/.../T/`, `/tmp` or scratch paths: permission is not durability, even behind a symlink. Use `~/.local/share/opencode/worktree/<unique-name>`:
`git -C <clone> worktree add <durable-path> -b <branch> origin/main`
One writing agent/task per tree; never edit another agent's or the session's shared default tree. Readers may share. Move your session with `tools.opencode.session.move` after creating its tree.

Stage only owned explicit paths; never `git add .`. Immediately before every push run `git remote get-url origin`: all trees share it; if wrong, stop and report, don't repoint casually.
Never discard others' changes. `git reset --hard`, `git restore`, `git checkout -- <path>` and `git push --force` are forbidden unless explicitly requested by name; no broad recursive deletion without clear scope/approval. Recover damaged trees non-destructively (`git checkout-index -a`/`git archive`). Read `~/.config/nix/instructions/reference/worktrees.md` before recovery, cleanup or launcher changes.
