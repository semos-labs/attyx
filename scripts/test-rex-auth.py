#!/usr/bin/env python3
"""SSH matrix against an owned fixture; see scripts/rex-ssh-fixture.py."""
import json,os,subprocess,tempfile,time,sys,shlex
from pathlib import Path
base=Path(sys.argv[2]).resolve() if len(sys.argv)>2 else Path('/private/tmp/attyx-rex-auth')
binary=str(Path(sys.argv[1]).resolve()) if len(sys.argv)>1 else os.environ['ATTYX_TEST_BINARY']
ssh_config=os.environ.get('ATTYX_TEST_SSH_CONFIG',str(base/'ssh_config'))
env=os.environ.copy();env.update(PATH=str(base/'bin')+':'+env['PATH'],ATTYX_TEST_SSH_CONFIG=ssh_config)
for key in ['ATTYX_PID','SSH_ASKPASS','SSH_ASKPASS_REQUIRE','ATTYX_REX_ASKPASS_SOCKET']:env.pop(key,None)
password=(base/'password').read_text().strip()
passphrase=(base/'passphrase').read_text().strip()
(base/'unknown_hosts').write_text('')
cases=[('rex-auth-key',None,True),('rex-auth-passphrase',passphrase,True),('rex-auth-passphrase',None,False),('rex-auth-bad-key',None,False),('rex-auth-wrong-host',None,False),('rex-auth-unknown-host',None,False),('rex-auth-unknown-host','yes',True),('rex-auth-password',password,True),('rex-auth-password','deliberately-wrong-password',False),('rex-auth-password',None,False)]
for alias,answer,expected in cases:
 with tempfile.TemporaryDirectory(prefix='attyx-auth-new-',dir='/tmp') as tmp:
  appenv=env|{'XDG_STATE_HOME':tmp,'ATTYX_STATE_SUFFIX':'-auth-new'}
  config=Path(tmp)/'config.toml';config.write_text('[sessions]\nenabled=true\n[mcp]\nenabled=false\n')
  with (Path(tmp)/'app.log').open('w+') as log:
   app=subprocess.Popen([binary,'--headless','--config',str(config)],env=appenv,stdout=log,stderr=log,start_new_session=True)
   def cli(*args,input=None):return subprocess.run([binary,'--target',str(app.pid),*args],env=appenv,input=input,capture_output=True,text=True,timeout=25)
   try:
    for _ in range(100):
     if cli('rex','status').returncode==0:break
     time.sleep(.05)
    result=cli('rex','connect','ssh://'+alias+'/tmp/rex.sock')
    deadline=time.monotonic()+20;prompts=[]
    while time.monotonic()<deadline:
     status=json.loads(cli('rex','status').stdout)
     if status['connected'] or status['err']:break
     prompt=status.get('authentication')
     if prompt and prompt['id'] not in prompts:
      prompts.append(prompt['id'])
      if 'unknown' in alias:assert 'SHA256:' in prompt['prompt'],prompt
      response=cli('rex','auth','-',input=json.dumps({'id':prompt['id'],'answer':answer}))
      assert response.returncode==0,response.stderr
     time.sleep(.05)
    assert status['connected']==expected,(alias,expected,status)
    print(alias, 'connected' if expected else 'rejected', 'prompts',len(prompts),flush=True)
    if expected and answer is not None:assert prompts
    log.flush();log.seek(0);contents=log.read();assert password not in contents and passphrase not in contents
   finally:
    app.terminate();app.wait(timeout=15)
    subprocess.run([binary,'kill-daemon'],env=appenv,capture_output=True,timeout=15)
