import json, subprocess, time, os
H=os.path.expanduser('~/DiaLab2/bin/h'); C=os.path.expanduser('~/DiaLab2/bin/cli')
def h(req): return json.loads(subprocess.run([H, json.dumps(req)], capture_output=True, text=True).stdout)['res']
def cli(*a):
    r=subprocess.run([C,*a],capture_output=True,text=True)
    try: return json.loads(r.stdout)
    except Exception: return r.stdout+r.stderr
spaces=h({'cmd':'spacetabs','all':True})
shown=[s for s in spaces if s['shown']][0]; other=[s for s in spaces if not s['shown']][0]
cwid=h({'cmd':'shownwindow','window':shown['window']})['chromeWindowId']
idx=None
for i in range(6):
    ws=cli('debug_call_on','--index',str(i),'--path','windows.getAll','--args','[{}]')
    if isinstance(ws,list) and any(w['id']==cwid for w in ws): idx=i; break
print('ext index',idx,'cwid',cwid)
mk=lambda u,act: cli('debug_call_on','--index',str(idx),'--path','tabs.create','--args',json.dumps([{'url':u,'active':act,'windowId':cwid}]))
for u in ['https://news.ycombinator.com/','http://127.0.0.1:4310/console/release','http://127.0.0.1:4310/ideas/new']: mk(u,False)
time.sleep(4)
for t in h({'cmd':'spacetabs','all':True,'space':shown['space']})[0]['tabs']:
    if 'ycombinator' in t['url']:
        print('move',t['id'],h({'cmd':'labdo','op':'move','tab':t['id'],'space':other['space']}))
mk('http://127.0.0.1:4310/notes',True)
time.sleep(3)
# Close the empty start tabs in every space and profile, so the sidebar shows only the demo tabs.
for i in range(4):
    r = cli('debug_call_on','--index',str(i),'--path','tabs.query','--args','[{}]')
    for t in (r if isinstance(r, list) else []):
        if t['url'].startswith('chrome://start-page'): cli('debug_call_on','--index',str(i),'--path','tabs.remove','--args',json.dumps([t['id']]))
time.sleep(1)
for s in h({'cmd':'spacetabs','all':True}): print(s['space'],'shown' if s['shown'] else 'hidden',[(t['id'][:8],t['url'][:50]) for t in s['tabs']])
