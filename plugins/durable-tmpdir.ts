import { chmodSync, lstatSync, mkdirSync } from "node:fs"

/**
 * Move the shell's temp directory off the macOS per-user temp path.
 *
 * On macOS `TMPDIR` is `/var/folders/<...>/T/`, which the OS sweeps
 * periodically. opencode advertises `$TMPDIR/opencode` to agents as the
 * pre-approved scratch location, and agents reasonably read that as "a place to
 * put things" — including git worktrees. A sweep then deletes tracked files out
 * from under active work: ~3000 files across several worktrees in one session,
 * silently, while `git status` still reported clean from a stale fsmonitor
 * index.
 *
 * This hook repoints `TMPDIR` (and the `TMP`/`TEMP` aliases some tools read) at
 * a durable path under the opencode data directory. Ordinary scratch files keep
 * working exactly as before; they just survive.
 *
 * OpenCode v2: the v1 `shell.env` hook is now `ctx.shell.hook("create.before")`,
 * which receives the command, cwd, timeout, shell and a mutable `env` for every
 * shell process the shell tool spawns. v2 plugins no longer get Bun's `$`, so the
 * directory is created with mkdirSync.
 *
 * Note this changes what `$TMPDIR` resolves to inside shell commands. The
 * literal path printed in the shell tool description is computed by opencode
 * from the parent process environment, so to change that text as well, export
 * TMPDIR before launching opencode.
 */

export default {
  id: "durable-tmpdir",
  async setup(ctx: any) {
    // Resolve HOME here, not at import (#2793): an unset HOME used to
    // interpolate as the relative path "undefined/.local/...", which
    // setup then created under the process cwd and exported as
    // TMPDIR — a different temp dir per cwd, possibly inside a repo.
    // Empty HOME yielded "/.local/..." at the filesystem root, and a
    // relative HOME a relative export. Fail closed like the mkdir
    // path below: warn, register no hook, keep the inherited temp dir.
    const home = process.env.HOME
    if (!home || !home.startsWith("/")) {
      console.warn(
        `durable-tmpdir: HOME is ${home === undefined ? "unset" : JSON.stringify(home)}, not an absolute path; leaving inherited temp directory in place`,
      )
      return
    }
    const DURABLE_TMP = `${home}/.local/share/opencode/tmp`
    try {
      // Private by construction (#2827): the path is predictable and
      // advertised for worktrees, so create it 0700 rather than at
      // the umask default. A pre-existing directory from an older
      // install (typically 0755) is tightened to 0700 before it is
      // exported; a symlink (lstat is not a directory) is refused
      // instead of followed, failing closed like the mkdir path.
      mkdirSync(DURABLE_TMP, { recursive: true, mode: 0o700 })
      let st = lstatSync(DURABLE_TMP)
      if (!st.isDirectory()) {
        console.warn(
          `durable-tmpdir: ${DURABLE_TMP} is not a directory, leaving inherited temp directory in place`,
        )
        return
      }
      if ((st.mode & 0o777) !== 0o700) {
        chmodSync(DURABLE_TMP, 0o700)
        st = lstatSync(DURABLE_TMP)
      }
      if ((st.mode & 0o777) !== 0o700) {
        console.warn(
          `durable-tmpdir: ${DURABLE_TMP} is not a private directory (mode ${(st.mode & 0o777).toString(8)}), leaving inherited temp directory in place`,
        )
        return
      }
    } catch (err) {
      // Fail closed (#2033): a swallowed mkdir error used to leave the
      // hook registered anyway, exporting a temp path that was never
      // created — every shell temp file then errored against a
      // nonexistent directory, with the inherited temp path discarded
      // and no warning. Warn and skip the hook instead (#1660 pattern),
      // so the inherited temp directory stays usable and the failure
      // is visible.
      console.warn(
        `durable-tmpdir: cannot create ${DURABLE_TMP}, leaving inherited temp directory in place: ${err instanceof Error ? err.message : String(err)}`,
      )
      return
    }

    await ctx.shell.hook("create.before", (input: any) => {
      input.env.TMPDIR = DURABLE_TMP
      input.env.TMP = DURABLE_TMP
      input.env.TEMP = DURABLE_TMP
    })
  },
}
