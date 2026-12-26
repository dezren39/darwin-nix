#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Check warming against declared per-model policy, not an all-model zero rule.
Read-only logs/SQLite. Repeated --config paths are lowest to highest precedence;
include a session's project config when it overrides the user file. No secrets,
prompts or full configuration are printed. Empty/unmatched premises fail.
"""
import argparse
import datetime
import hashlib
import json
import pathlib
import re
import sqlite3
import subprocess
import urllib.parse
import time
from bisect import bisect_left
from collections import defaultdict


def load_policy(paths):
    parser = pathlib.Path(__file__).resolve().parents[1] / '.agents/skills/delegate/scripts/jsonc.mjs'
    # Reuse the repository's tested JSONC parser; emit only warming fields.
    source = '''import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
const {parseJsonc}=await import(pathToFileURL(process.argv[1]).href);
const out={global:false,providers:{},models:{}};
for(const file of process.argv.slice(2)){
 const c=parseJsonc(readFileSync(file,"utf8"));
 if(c.warming!==undefined)out.global=c.warming;
 for(const [id,p] of Object.entries(c.providers??{})){
  if(p.settings?.cache?.warming!==undefined)out.providers[id]=p.settings.cache.warming;
  for(const [model,m] of Object.entries(p.models??{})){
   if(m.settings?.cache?.warming!==undefined)out.models[id+"/"+model]=m.settings.cache.warming;
  }
 }
}
console.log(JSON.stringify(out));'''
    result = subprocess.run(['node', '--input-type=module', '-e', source, str(parser), *paths],
                            capture_output=True, text=True)
    if result.returncode:
        raise ValueError(f'Cannot resolve warming config (node exit {result.returncode}); not a zero policy')
    return json.loads(result.stdout)


def readonly_db_uri(path):
    # Percent-encode (#2723): interpolating the raw path let a '?mode=rwc'
    # or '#' in --db change URI parsing and break the read-only open.
    return 'file:' + urllib.parse.quote(path) + '?mode=ro'


def warming_allowed(policy, provider, model):
    value = policy.get('models', {}).get(provider + '/' + model,
            policy.get('providers', {}).get(provider, policy.get('global', False)))
    # An empty timing object still opts in, as JavaScript/Config.Warming do.
    if isinstance(value, dict):
        return True
    if not isinstance(value, bool):
        raise ValueError('Invalid warming policy value; cannot infer permission')
    return value


def evaluate_warming(markers, generations, first_completed, policy):
    # Index once instead of scanning every generation for each warm marker.
    # Stable sorting preserves the original first-event tie break at equal times.
    by_run = defaultdict(list)
    for event in generations:
        by_run[event['session'], event['run']].append(event)
    for key, events in by_run.items():
        events.sort(key=lambda event: event['at'])
        by_run[key] = ([event['at'] for event in events], events)
    checked = []
    unmatched = 0
    # Each generation request answers exactly one warm marker (#2788):
    # without consumption, two markers in one session/run both matched
    # the single generation between them and double-counted as allowed
    # instead of one reporting unmatched.
    consumed = defaultdict(int)
    for marker in markers:
        session, at, run = marker
        if session not in first_completed or at < first_completed[session]:
            continue
        times, events = by_run.get((session, run), ((), ()))
        index = max(bisect_left(times, at), consumed[(session, run)])
        if index == len(events) or times[index] > at + 3000:
            unmatched += 1
            continue
        consumed[(session, run)] = index + 1
        event = events[index]
        allowed = warming_allowed(policy, event['provider'], event['model'])
        checked.append({'sessionID': session, 'at': at, 'provider': event['provider'],
                        'model': event['model'], 'allowed': allowed})
    return {'allowed_warm_requests': sum(event['allowed'] for event in checked),
            'forbidden_warm_requests': [event for event in checked if not event['allowed']],
            'unmatched_warm_markers': unmatched,
            'checked_warm_requests': len(checked),
            'pass': not unmatched and all(event['allowed'] for event in checked)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--since-ms', type=int, required=True)
    parser.add_argument('--minutes', type=int, default=15)
    parser.add_argument('--config', action='append', help='JSONC policy layers, lowest precedence first')
    parser.add_argument('--all-off', action='store_true', help='Explicit historical all-off oracle; not the current default')
    parser.add_argument('--db', default=str(pathlib.Path.home() / '.local/share/opencode/opencode.db'))
    parser.add_argument('--log', default=str(pathlib.Path.home() / '.local/share/opencode/log/opencode.log'))
    args = parser.parse_args()
    end = args.since_ms + args.minutes * 60000
    if args.minutes <= 0 or int(time.time() * 1000) < end:
        raise SystemExit('Require a finished nonempty window; use a wake, not polling')
    if args.all_off and args.config:
        raise SystemExit('--all-off and --config are alternatives')
    paths = args.config or [str(pathlib.Path.home() / '.config/opencode/opencode.jsonc')]
    policy = {'global': False} if args.all_off else load_policy(paths)
    database = sqlite3.connect(readonly_db_uri(args.db), uri=True)
    first = {}
    requests = 0
    for session, text in database.execute(
            "SELECT session_id,data FROM session_message WHERE type='assistant' AND time_created>=? AND time_created<?",
            (args.since_ms, end)):
        data = json.loads(text)
        completed = data.get('time', {}).get('completed')
        tokens = data.get('tokens', {})
        context = tokens.get('input', 0) + tokens.get('cache', {}).get('read', 0) + tokens.get('cache', {}).get('write', 0)
        if not completed or completed >= end or data.get('error') or context <= 0:
            continue
        requests += 1
        first[session] = min(first.get(session, completed), completed)
    if not first:
        raise SystemExit('No post-change completed requests: empty premise')
    markers, generations = [], []
    oldest = newest = None
    with open(args.log, encoding='utf-8') as log:
        for line in log:
            match = re.search(r'^timestamp=(\S+)', line)
            if not match:
                continue
            try:
                at = int(datetime.datetime.fromisoformat(match[1].replace('Z', '+00:00')).timestamp() * 1000)
            except ValueError:
                continue
            oldest = at if oldest is None else min(oldest, at)
            newest = at if newest is None else max(newest, at)
            if not args.since_ms <= at < end:
                continue
            event = re.search(r'message="(warming session|sending session generation request)" sessionID=(\S+)', line)
            run = re.search(r'\brun=(\S+)', line)
            if not event or not run:
                continue
            if event[1] == 'warming session':
                markers.append((event[2], at, run[1]))
            else:
                provider = re.search(r'\bproviderID=(\S+)', line)
                model = re.search(r'\bmodelID=(\S+)', line)
                if provider and model:
                    generations.append({'session': event[2], 'at': at, 'run': run[1],
                                        'provider': provider[1], 'model': model[1]})
    if oldest is None or oldest > args.since_ms or newest < end:
        raise SystemExit('Log does not cover observation window')
    result = evaluate_warming(markers, generations, first, policy)
    result.update(window_ms=[args.since_ms, end], log_coverage_ms=[oldest, newest],
                  post_change_completed_primary_requests=requests, sessions=len(first),
                  all_warm_markers_in_window=len(markers),
                  policy_source='explicit all-off' if args.all_off else 'model > provider > global from supplied config layers',
                  config_sha256=[] if args.all_off else [{'path': path, 'sha256': hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest()} for path in paths],
                  note='Zero observed warms is negative evidence only, not proof that allowed Opus warming occurs. Project/catalog overrides not supplied here are not inferred.')
    print(json.dumps(result, indent=2))
    raise SystemExit(0 if result['pass'] else 1)


if __name__ == '__main__':
    main()
