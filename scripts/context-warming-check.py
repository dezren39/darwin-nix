#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Check explicit warm markers after sessions complete a real post-change request.
Reads only local logs and SQLite in read-only mode; prints counts, never prompts.
"""
import argparse,datetime,json,pathlib,re,sqlite3,time
p=argparse.ArgumentParser();p.add_argument('--since-ms',type=int,required=True);p.add_argument('--minutes',type=int,default=15);a=p.parse_args()
end=a.since_ms+a.minutes*60000
if int(time.time()*1000)<end:raise SystemExit('Observation window not finished: use a wake, not polling')
c=sqlite3.connect('file:'+str(pathlib.Path.home()/'.local/share/opencode/opencode.db')+'?mode=ro',uri=True)
first={};requests=0
for session,text in c.execute("SELECT session_id,data FROM session_message WHERE type='assistant' AND time_created>=? AND time_created<?",(a.since_ms,end)):
    data=json.loads(text);completed=data.get('time',{}).get('completed');tokens=data.get('tokens',{})
    context=tokens.get('input',0)+tokens.get('cache',{}).get('read',0)+tokens.get('cache',{}).get('write',0)
    if not completed or completed>=end or data.get('error') or context<=0:continue
    requests+=1;first[session]=min(first.get(session,completed),completed)
markers=0;generation=0;all_markers=0;oldest=None;newest=None
with open(pathlib.Path.home()/'.local/share/opencode/log/opencode.log',encoding='utf-8') as f:
    for line in f:
        m=re.search(r'^timestamp=(\S+)',line)
        if not m:continue
        try:at=int(datetime.datetime.fromisoformat(m[1].replace('Z','+00:00')).timestamp()*1000)
        except ValueError:continue
        oldest=at if oldest is None else min(oldest,at);newest=at if newest is None else max(newest,at)
        if not a.since_ms<=at<end:continue
        kind=re.search(r'message="(warming session|sending session generation request)" sessionID=(\S+)',line)
        if not kind:continue
        if kind[1]=='warming session':all_markers+=1
        if kind[2] not in first or at<first[kind[2]]:continue
        if kind[1]=='warming session':markers+=1
        else:generation+=1
if not first:raise SystemExit('No post-change completed requests: empty premise')
if oldest is None or oldest>a.since_ms or newest<end:raise SystemExit('Log does not cover observation window')
print(json.dumps({'window_ms':[a.since_ms,end],'log_coverage_ms':[oldest,newest],'post_change_completed_primary_requests':requests,'sessions':len(first),'warm_markers_after_those_requests':markers,'generation_markers_after_those_requests':generation,'all_warm_markers_in_window_including_pre_change_sessions':all_markers,'pass':markers==0},indent=2))
if markers:raise SystemExit(1)
