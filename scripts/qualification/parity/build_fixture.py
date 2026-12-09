# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Create the explicitly synthetic boundary corpus; never relabel as history."""
import json
import base64
from pathlib import Path

root = Path(__file__).parent
before = {
    'package.json': json.dumps({'name':'parity-app','version':'0.0.0','scripts':{'build':'never executed'}}),
    '.gitignore': 'node_modules/\n/.env\n/.atomic-generation.log\n/.atomic-opencode/\n/dist/\n/.atomic/fence\n',
    '.atomic/schema.json': json.dumps({'format':1,'appId':'{{APP_ID}}','objectGroup':None,'resourceKinds':[]}),
    'src/App.tsx': 'export const baseline = true;\n',
}
def call(n, bad=False):
    return {'request_contains': 'Build' if n == 0 else 'Fix it.', 'reply': 'Built the app.' if n == 0 else 'Repaired the app.',
            'files': {'src/App.tsx': ('const token = import.meta.env.VITE_ATOM_TOKEN;\n' if bad else 'export const result = true;\n') + f'// round {n}\n'},
            'conversation_before': {} if n == 0 else {'opencode.db': base64.b64encode(b'recorded conversation').decode()},
            'conversation_after': {'opencode.db': base64.b64encode(b'recorded conversation').decode()},
            'session_id':'ses_recorded', 'resume_session_id': None if n == 0 else 'ses_recorded',
            'usage':{'input_tokens':10+n,'output_tokens':5}}
checks = [
    {'argv':['npm','run','build'],'status':0,'output':'built', 'files':{'dist/index.html':'<html>Recorded build</html>'}},
    {'argv':['node','check.mjs','/workspace/dist','20000','public_no_login','127.0.0.1'],'status':0,'output':'{"ok":true}', 'files':{}}
]
cases=[]
for name, rounds, observations, actions in [
    ('resumed', [call(0),dict(call(1), request_contains='Change the title')], checks * 2, []),
    ('unchanged', [dict(call(0), files={})], [], []),
    ('cancelled', [], [], []),
    ('verified', [call(0)], checks, []),
    ('repair', [call(0,True),call(1)], checks, []),
    ('exhausted', [call(n,True) for n in range(4)], [], []),
    ('restore', [call(0)], checks, ['restore','preview_cache']),
    ('publish', [call(0)], checks, ['publish','restore','publish','rollback']),
    ('reject', [call(0)], checks, ['reject_publication']),
]:
    tags={'resumed':['resumed_conversation'], 'unchanged':['no_changes'], 'cancelled':['cancelled'], 'verified':['verified_generation'], 'repair':['repair_success'], 'exhausted':['repair_exhaustion'], 'restore':['restore_success','preview_cache'], 'publish':['publication_success','rollback_success'], 'reject':['publication_rejected']}[name]
    after=dict(before)
    for r in rounds: after.update({k:v for k,v in r['files'].items() if not k.startswith('.atomic-opencode/')})
    extra = {'follow_up':'Change the title'} if name == 'resumed' else {'cancel_before_dispatch':True} if name == 'cancelled' else {}
    cases.append({'id':name, 'execution_profile':'atomic-boundary-v1','scenarios':tags,
        'provenance':{'kind':'synthetic','source_revision':'fixture-v1','capture_ref':'built-in-boundary-fixtures','sanitization_review_ref':'synthetic-no-private-data'},
        'data':{'input':{'mode':'build','prompt':'Build an app','actions':actions, **extra},'workspace_before':before,
                'workspace_after':after,'model_tool_history':rounds,'verification':observations + ([checks[0]] * actions.count('publish')),
                'conversation_before':{}, 'conversation_after': rounds[-1].get('conversation_after',{}) if rounds else {},
                'legacy_observation':{},'provider_usage':[r['usage'] for r in rounds]}})
(root/'capture.json').write_text(json.dumps({'cases':cases},indent=2)+'\n')
