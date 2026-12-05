#!/usr/bin/env python3
"""Fault-injection test; restarts only the owned container from fixture.json."""
import os,json,subprocess,tempfile,time,sys
from pathlib import Path
base=Path(sys.argv[2]).resolve();binary=str(Path(sys.argv[1]).resolve())
container=json.loads((base/'fixture.json').read_text())['container']
env=os.environ.copy();env.update(PATH=str(base/'bin')+':'+env['PATH'],ATTYX_TEST_SSH_CONFIG=os.environ.get('ATTYX_TEST_SSH_CONFIG',str(base/'ssh_config')));env.pop('ATTYX_PID',None)
rpc=['docker','exec','-u','dev',container,'rex','--server','unix:///tmp/rex.sock','--autostart=false','api','call']
created=json.loads(subprocess.check_output(rpc+['session.create',json.dumps({'label':'recovery-check','initial_windows':[{'layout':{'block':{'flavor':'com.superlogical.terminal.shell'}}}]})],text=True));sid=created['session_id']
with tempfile.TemporaryDirectory(prefix='attyx-recovery-',dir='/tmp') as tmp:
 env.update(XDG_STATE_HOME=tmp,ATTYX_STATE_SUFFIX='-recovery')
 config=Path(tmp)/'config.toml';config.write_text('[sessions]\nenabled=true\n[mcp]\nenabled=false\n')
 with (Path(tmp)/'app.log').open('w+') as log:
  app=subprocess.Popen([binary,'--headless','--config',str(config)],env=env,stdout=log,stderr=log,start_new_session=True)
  def cli(*args):return subprocess.run([binary,'--target',str(app.pid),*args],env=env,text=True,capture_output=True,timeout=30)
  try:
   for _ in range(100):
    if cli('rex','status').returncode==0:break
    time.sleep(.05)
   result=cli('rex','connect','ssh://rex-auth-key/tmp/rex.sock');assert result.returncode==0,result.stderr
   result=cli('rex','attach',sid);assert result.returncode==0,result.stderr
   subprocess.run(['docker','stop','-t','3',container],check=True,capture_output=True)
   for _ in range(100):
    status=json.loads(cli('rex','status').stdout)
    if status.get('reconnecting'):break
    time.sleep(.1)
   assert status['reconnecting'],status
   rejected=cli('send-keys','DO_NOT_REPLAY');assert rejected.returncode!=0,rejected.stdout
   subprocess.run(['docker','start',container],check=True,capture_output=True)
   for _ in range(600):
    status=json.loads(cli('rex','status').stdout)
    if status['connected'] and status['active'] and not status['loading']:break
    time.sleep(.1)
   assert status['connected'] and not status['reconnecting'] and status['session_id']==sid,status
   assert 'DO_NOT_REPLAY' not in cli('get-text').stdout
   print('SSH/server restart recovered the selected session; disconnected input was rejected')
  except:
   log.flush();log.seek(0);print(log.read()[-5000:]);raise
  finally:
   app.terminate();app.wait(timeout=15)
   subprocess.run([binary,'kill-daemon'],env=env,capture_output=True,timeout=15)
   subprocess.run(['docker','start',container],capture_output=True)
   subprocess.run(rpc+['session.destroy',json.dumps({'session_id':sid})],capture_output=True)
