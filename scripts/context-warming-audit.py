#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Regenerate bounded warming evidence; never print log lines, prompts or credentials.
Oracle: explicit `warming session` log markers, not null assistant ids alone.
"""
import argparse, bisect, collections, datetime, json, pathlib, re, sqlite3, time, urllib.parse
p = argparse.ArgumentParser()
p.add_argument('--db', default=str(pathlib.Path.home()/'.local/share/opencode/opencode.db'))
p.add_argument('--log', action='append')
p.add_argument('--days', type=int, default=7)
p.add_argument('--to-ms', type=int, default=int(time.time()*1000))
a = p.parse_args(); end = a.to_ms; start = end-a.days*86400000
logs = a.log or [str(pathlib.Path.home()/'.local/share/opencode/log/opencode.log')]
markers = {}; generations = {}; oldest = None; newest = None
pattern = re.compile(r'timestamp=(\S+).*message="(warming session|sending session generation request)" sessionID=(\S+)')
for name in logs:
    with open(name, encoding='utf-8') as f:
        for line in f:
            tm = re.search(r'^timestamp=(\S+)', line)
            if not tm: continue
            try: at = int(datetime.datetime.fromisoformat(tm[1].replace('Z','+00:00')).timestamp()*1000)
            except ValueError: continue
            oldest = at if oldest is None else min(oldest,at); newest = at if newest is None else max(newest,at)
            if not start <= at < end: continue
            m = pattern.search(line)
            if m: (markers if m[2]=='warming session' else generations)[(m[3],at)] = True
if not markers: raise SystemExit('No explicit warming markers: refuse an empty-premise measurement')
# Percent-encode (#2847, cf. #2723): a '?mode=rwc' or '#' in --db must
# not change URI parsing or break the read-only open.
c=sqlite3.connect('file:'+urllib.parse.quote(a.db)+'?mode=ro',uri=True); c.row_factory=sqlite3.Row
rows=[dict(r) for r in c.execute('SELECT id,time_started,time_ended,session_id,assistant_message_id,provider_id,model_id,outcome,tokens_input,tokens_output,tokens_reasoning,tokens_cache_read,tokens_cache_write,cost_usd FROM route_attempt WHERE time_started>=? AND time_started<? ORDER BY time_started',(start,end))]
by_session=collections.defaultdict(list)
for r in rows: by_session[r['session_id']].append(r)
matched={}; missing=0; ambiguous=0
for session,at in markers:
    # A logged warm request precedes model resolution and the route attempt.
    candidates=[r for r in by_session[session] if r['assistant_message_id'] is None and 0 <= r['time_started']-at <= 3000]
    if not candidates: missing+=1; continue
    if len(candidates)>1: ambiguous+=1; continue
    matched[candidates[0]['id']]=candidates[0]

def total(rs):
    rs=list(rs); sums={k:sum(r[k] or 0 for r in rs) for k in ['tokens_input','tokens_output','tokens_reasoning','tokens_cache_read','tokens_cache_write','cost_usd']}
    sums.update(requests=len(rs),sessions=len({r['session_id'] for r in rs}),outcomes=dict(collections.Counter(r['outcome'] for r in rs)),providers=dict(collections.Counter(r['provider_id'] for r in rs)),unknown_token_rows=sum(r['tokens_input'] is None for r in rs))
    return sums
warm_times=collections.defaultdict(list)
for session,at in markers: warm_times[session].append(at)
for ts in warm_times.values(): ts.sort()
followups=[]; beyond_natural=[]
for session,rs in by_session.items():
    previous=None
    for r in rs:
        if r['assistant_message_id'] is None: continue
        ts=warm_times[session]; ix=bisect.bisect_left(ts,r['time_started'])-1
        if ix>=0 and r['time_started']-ts[ix] <= 300000 and (r['tokens_cache_read'] or 0)>0:
            followups.append(r)
            # Candidate only, assuming five minutes: other sessions or a longer TTL can explain the hit.
            if previous is not None and previous['time_ended'] is not None and r['time_started']-previous['time_ended']>300000: beyond_natural.append(r)
        previous=r
nullable=[r for r in rows if r['assistant_message_id'] is None]
usage_rows=c.execute("SELECT count(*) FROM event WHERE type LIKE 'session.usage.recorded%' AND created>=? AND created<?",(start,end)).fetchone()[0]
report={'window_ms':[start,end],'log_coverage_ms':[oldest,newest],'complete_7_day_log_coverage':oldest is not None and oldest<=start,'usage_recorded_rows':usage_rows,'source_generate_exact':'unavailable: source not persisted in route_attempt; title and other generation share null ids',
'logged_generate_requests':len(generations),'explicit_warm_markers':len(markers),'matched_warm_routes':total(matched.values()),'unmatched_markers':missing,'ambiguous_markers':ambiguous,'all_null_assistant_routes_not_all_warming':total(nullable),'cached_primary_with_warm_in_previous_5m':total(followups),'cached_primary_with_warm_and_gap_over_5m_candidates':total(beyond_natural),'cache_ttl_assumption_ms':300000,
'copilot_premium_units':'not measured: route_attempt lacks billed request multipliers; matched Copilot attempts are request counts, not premium-unit receipts',
'benefit_causality':'Candidates under a five-minute TTL assumption, not proven saved hits or a global benefit bound: no un-warmed counterfactual; shared prefixes and longer model/provider TTL may explain the hits.'}
print(json.dumps(report,indent=2))
