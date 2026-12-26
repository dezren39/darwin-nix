#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Count actual captured first requests with a named tokenizer (not provider billing).
Run: uv run --with tiktoken python3 -I scripts/context-diet-budget.py BEFORE_PREFIX AFTER_PREFIX
Prints counts only; capture files may contain private prompts, so never commit them.
"""
import argparse, json, pathlib, tiktoken
p=argparse.ArgumentParser();p.add_argument('before');p.add_argument('after');p.add_argument('--encoding',default='o200k_base');p.add_argument('--allow-moved',nargs='*',default=[]);a=p.parse_args()
enc=tiktoken.get_encoding(a.encoding)
def tokens(s):return len(enc.encode(s))
def compact(obj):return json.dumps(obj,ensure_ascii=False,separators=(',',':'))
def load(prefix):
    ctx=json.loads(pathlib.Path(prefix+'.context.json').read_text());req=json.loads(pathlib.Path(prefix+'.request.json').read_text())
    if not ctx.get('sessionID') or not ctx.get('tools') or not req.get('tools'): raise ValueError('Empty capture: no measurement')
    summary_labels={'serialized request excluding user messages','all system parts (includes instruction rows)','native descriptions','native input schemas','serialized provider tools (includes descriptions and schemas)','whole serialized request (includes preceding rows)'}
    instructions={}
    for s in ctx['system']:
        for entry in s.get('metadata',{}).get('experimental',{}).get('instructions',[]):
            key=entry['key']
            while key in summary_labels: key+=' (instruction)'
            instructions[key]=instructions.get(key,0)+tokens(entry['text'])
    auto=json.loads(json.dumps(req))
    fields=[field for field in ['input','messages'] if isinstance(auto.get(field),list)]
    if not fields:raise ValueError('Unsupported wire format: cannot partition user messages honestly')
    for field in fields:
        auto[field]=[message for message in auto[field] if message.get('role')!='user']
    counts={**instructions,'serialized request excluding user messages':tokens(compact(auto)),'all system parts (includes instruction rows)':sum(tokens(s['text']) for s in ctx['system']),
      'native descriptions':sum(tokens(t['description']) for t in ctx['tools'].values()),
      'native input schemas':sum(tokens(compact(t['input'])) for t in ctx['tools'].values()),
      'serialized provider tools (includes descriptions and schemas)':tokens(compact(req['tools'])),
      'whole serialized request (includes preceding rows)':tokens(compact(req))}
    return ctx,req,counts
b,br,bc=load(a.before);z,zr,zc=load(a.after)
assert set(bc)==set(zc), ('Incomparable instruction rows; before-only: '+', '.join(sorted(set(bc)-set(zc)))+'; after-only: '+', '.join(sorted(set(zc)-set(bc))))
moved=set(b['tools'])-set(z['tools'])
assert moved==set(a.allow_moved), 'Unexpected moved tools; explicitly enumerate the placement change'
assert not set(z['tools'])-set(b['tools']), 'Unexpected added native tools'
if moved:
    registry={tool['id']:tool for tool in json.loads(pathlib.Path(a.after+'.registry.json').read_text())}
    for name in moved:
        assert name in registry and registry[name]['options'].get('codemode'), 'Missing on-demand registration: '+name
assert br['model']==zr['model'], 'Changed wire model: incomparable'
for name in z['tools']:assert b['tools'][name]['input']==z['tools'][name]['input'], 'Schema changed: '+name
print('Tokenizer:',a.encoding,'; serialized-JSON proxy counts, NOT provider token receipts')
print('Requested capture sessions:',b['sessionID'],z['sessionID'],'; wire model:',br['model'],'; direct tools:',len(b['tools']))
for key in sorted(bc,key=bc.get,reverse=True): print(f'{key}: {bc[key]} -> {zc[key]}; saved {bc[key]-zc[key]}')
print('Largest native tools before, independent description/schema counts:')
for name,tool in sorted(b['tools'].items(),key=lambda item:tokens(compact(item[1])),reverse=True):
 print(name,'description',tokens(tool['description']),'schema',tokens(compact(tool['input'])))
