# Reproduce against the locally built atomic:s7b-qualification image.
import os,secrets,subprocess,time,json,base64
from pathlib import Path
name='atomic-s7b-release-'+secrets.token_hex(4)
network=name+'-network'
pg=name+'-postgres'
image='postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae'
result={}
subprocess.run(['docker','network','create',network],check=True,stdout=subprocess.DEVNULL)
try:
 subprocess.run(['docker','run','-d','--rm','--name',pg,'--network',network,'-e','POSTGRES_PASSWORD=postgres','-e','POSTGRES_DB=atomic_release','--tmpfs','/var/lib/postgresql',image],check=True,stdout=subprocess.DEVNULL)
 for _ in range(100):
  if subprocess.run(['docker','exec',pg,'pg_isready','-U','postgres'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode==0: break
  time.sleep(.2)
 values={'DATABASE_URL':f'ecto://postgres:postgres@{pg}:5432/atomic_release',
 'SECRET_KEY_BASE':secrets.token_hex(64),'PLATFORM_ATOM_URL':'http://platform-unavailable.invalid',
 'PLATFORM_ATOM_ADMIN_ENTITY_ID':'11111111-1111-4111-8111-111111111111',
 'PLATFORM_ATOM_ADMIN_SECRET':secrets.token_hex(32),'PHX_HOST':'atomic.example.test',
 'PUBLISHED_APP_DOMAIN':'apps.example.net','PREVIEW_APP_DOMAIN':'preview.example.org',
 'ATOMIC_CREDENTIAL_KEYS':'1:'+base64.b64encode(secrets.token_bytes(32)).decode(),'ERL_FLAGS':'+S 4:4','ATOMIC_ROLE':'worker'}
 cmd=['docker','run','--rm','--name',name,'--network',network]
 for key in values:cmd+=['-e',key]
 cmd+=['--entrypoint','/app/bin/migrate','atomic:s7b-qualification']
 with open('/tmp/atomic-s7b-release-migrate.log','w') as log:
  check=subprocess.run(cmd,env=dict(os.environ,**values),stdout=log,stderr=subprocess.STDOUT,timeout=180)
 result['fresh_release_migrations']=check.returncode
 print(json.dumps(result),flush=True)
finally:
 subprocess.run(['docker','rm','-f',name,pg],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
 subprocess.run(['docker','network','rm',network],stdout=subprocess.DEVNULL,check=True)

raise SystemExit(result.get("fresh_release_migrations", 1))
