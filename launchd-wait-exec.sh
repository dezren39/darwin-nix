# SPDX-License-Identifier: MIT OR Apache-2.0
#
# Shared login bootstrap for LaunchAgents whose program lives in the Nix store
# (or behind a link into it). Read verbatim with builtins.readFile and run as
#
#   ProgramArguments = [ "/bin/sh" "-c" <this file> PROGRAM ARG... ];
#
# so launchd execs stock /bin/sh, which receives PROGRAM as $0 and the
# original arguments as "$@". When launchd itself execs a store path that is
# not reachable yet -- the /nix volume still mounting at login, or a deploy
# link missing -- it fails with EX_CONFIG (78) before any code runs and parks
# the job (observed for org.nixos.openchamber at 2026-12-14T19:26:26Z). This
# waits until PROGRAM is an executable file and, when it starts with "#!",
# until the interpreter it names is executable too, then execs PROGRAM with
# the original argv unchanged. It checks only PROGRAM and its interpreter,
# not libraries or programs they load later; those live on the same /nix
# volume, so the interpreter becoming reachable is the readiness signal.
#
# Bounds: up to 120 checks 0.5 s apart (each check is a stat, and for a
# script /usr/bin/head -c 2 plus one line read), about 60 s. Then it exits 1,
# never 78, so KeepAlive retries the job instead of parking it.
# Stock tools only: /bin/sh, /usr/bin/head, /usr/bin/readlink, /bin/sleep.
prog=$0
tab=$(printf '\t')
tries=0
while :; do
  ready=0
  if [ -f "$prog" ] && [ -x "$prog" ]; then
    ready=1
    # Two bytes first: never line-read a Mach-O binary.
    if [ "$(/usr/bin/head -c 2 "$prog" 2>/dev/null)" = '#!' ]; then
      first_line=
      IFS= read -r first_line < "$prog" || true
      rest=${first_line#??}
      while :; do
        case $rest in
          " "*|"$tab"*) rest=${rest#?} ;;
          *) break ;;
        esac
      done
      interp=${rest%%[ $tab]*}
      if [ -z "$interp" ] || [ ! -x "$interp" ]; then
        ready=0
      elif [ "${interp##*/}" = env ]; then
        # #2747: env itself is a stock tool and always executable, so
        # judging readiness on it declares an env-shebang script ready
        # while its real interpreter (often a store path) is still
        # unreachable. Parse past env's options and VAR=value
        # assignments to the command env would exec, and judge that.
        rest=${rest#"$interp"}
        interp=
        end_opts=0
        while :; do
          while :; do
            case $rest in
              " "*|"$tab"*) rest=${rest#?} ;;
              *) break ;;
            esac
          done
          [ -n "$rest" ] || break
          token=${rest%%[ $tab]*}
          rest=${rest#"$token"}
          if [ "$end_opts" = 1 ]; then
            interp=$token
            break
          fi
          case $token in
            --) end_opts=1 ;;
            -u|-C|--unset|--chdir)
              # These take the next token as their argument.
              while :; do
                case $rest in
                  " "*|"$tab"*) rest=${rest#?} ;;
                  *) break ;;
                esac
              done
              skip=${rest%%[ $tab]*}
              rest=${rest#"$skip"}
              ;;
            -S?*) interp=${token#-S}; break ;;
            --split-string=?*) interp=${token#--split-string=}; break ;;
            -*) ;;
            *=*) ;;
            *) interp=$token; break ;;
          esac
        done
        if [ -z "$interp" ]; then
          ready=0
        else
          case $interp in
            */*) [ -x "$interp" ] || ready=0 ;;
            *)
              found=$(command -v "$interp" 2>/dev/null)
              case $found in
                */*) [ -x "$found" ] || ready=0 ;;
                *) ready=0 ;;
              esac
              ;;
          esac
        fi
      fi
    fi
  fi
  if [ "$ready" = 1 ]; then
    if [ "$tries" -gt 0 ]; then
      echo "launchd-wait-exec: $prog ready after $tries checks" >&2
    fi
    exec "$prog" "$@"
  fi
  if [ "$tries" -eq 0 ]; then
    echo "launchd-wait-exec: waiting for $prog and its interpreter to become executable" >&2
  fi
  if [ "$tries" -ge 120 ]; then
    target=$(/usr/bin/readlink "$prog" 2>/dev/null || echo none)
    echo "launchd-wait-exec: $prog (link target: $target) or its interpreter is not executable after $tries checks; exiting 1 so launchd retries" >&2
    exit 1
  fi
  /bin/sleep 0.5
  tries=$((tries + 1))
done
