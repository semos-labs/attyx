#!/usr/bin/env python3
"""Create an isolated Ubuntu Rex + SSH fixture with fresh, throwaway credentials.

Usage: python3 scripts/rex-ssh-fixture.py /tmp/unique-fixture-directory
Cleanup: docker rm -f <container from fixture.json>, then remove the directory.
"""
import json, os, secrets, subprocess, time, socket, shutil, sys, hashlib
from pathlib import Path
base=Path(sys.argv[1]).resolve()
name='attyx-rex-auth-'+hashlib.sha256(str(base).encode()).hexdigest()[:10]
root=Path(__file__).resolve().parent
if base.exists() and any(base.iterdir()):
 raise RuntimeError('Fixture directory must be empty')
base.mkdir(mode=0o700,exist_ok=True)
def run(args,**kw):return subprocess.run(args,check=True,text=True,capture_output=True,**kw)
for key_name in ['client','wrong-client']:
 run(['ssh-keygen','-q','-t','ed25519','-N','','-f',str(base/key_name)])
config=(root/'rex-ssh'/'sshd_config').read_text().replace('PasswordAuthentication no','PasswordAuthentication yes')+'\nLogLevel VERBOSE\nMaxAuthTries 3\n'
(base/'sshd_config').write_text(config)
with socket.socket() as probe:
 probe.bind(('127.0.0.1',0));fixed_port=probe.getsockname()[1]
context=base/'build';context.mkdir()
for file in ['Dockerfile','start.sh']:
 shutil.copyfile(root/'rex-ssh'/file,context/file)
shutil.copyfile(root/'fetch-rex-test.py',context/'fetch-rex.py')
shutil.copyfile(base/'sshd_config',context/'sshd_config')
run(['docker','build','-t','attyx-rex-auth-fixture:local',str(context)])
run(['docker','network','create',name+'-network'])
result=run(['docker','run','-d','--name',name,'--network',name+'-network','-p','127.0.0.1:'+str(fixed_port)+':22','-v',str(base/'client.pub')+':/setup/client.pub:ro','-v',str(base/'sshd_config')+':/etc/ssh/sshd_config:ro','attyx-rex-auth-fixture:local'])
password=secrets.token_urlsafe(24)
run(['docker','exec','-i',name,'chpasswd'],input='dev:'+password+'\n')
(base/'password').write_text(password+'\n');(base/'password').chmod(0o600)
for _ in range(100):
 result=subprocess.run(['docker','exec',name,'test','-S','/tmp/rex.sock'],capture_output=True)
 if result.returncode==0:break
 time.sleep(.1)
else:raise RuntimeError('Rex did not start')
port=json.loads(run(['docker','inspect',name]).stdout)[0]['NetworkSettings']['Ports']['22/tcp'][0]['HostPort']
key=run(['docker','exec',name,'cat','/etc/ssh/hostkeys/ssh_host_ed25519_key.pub']).stdout.split()
(base/'known_hosts').write_text('rex-auth-test '+' '.join(key[:2])+'\n')
(base/'unknown_hosts').write_text('')
wrong=(base/'wrong-client.pub').read_text().split()
(base/'wrong_hosts').write_text('rex-auth-test '+' '.join(wrong[:2])+'\n')
passphrase=secrets.token_urlsafe(24)
shutil.copyfile(base/'client',base/'encrypted-client');(base/'encrypted-client').chmod(0o600)
run(['ssh-keygen','-p','-P','','-N',passphrase,'-f',str(base/'encrypted-client')])
(base/'passphrase').write_text(passphrase);(base/'passphrase').chmod(0o600)
def write_config(name,host,port):
 text=f'''Host rex-auth-passphrase
    IdentityFile {base}/encrypted-client
    PreferredAuthentications publickey
Host rex-auth-key
    IdentityFile {base}/client
    PreferredAuthentications publickey
Host rex-auth-bad-key
    IdentityFile {base}/wrong-client
    PreferredAuthentications publickey
Host rex-auth-password
    PubkeyAuthentication no
    PreferredAuthentications password
Host rex-auth-wrong-host
    IdentityFile {base}/client
    UserKnownHostsFile {base}/wrong_hosts
Host rex-auth-unknown-host
    IdentityFile {base}/client
    UserKnownHostsFile {base}/unknown_hosts
Host *
    HostName {host}
    Port {port}
    User dev
    IdentityAgent none
    IdentitiesOnly yes
    GlobalKnownHostsFile /dev/null
    UserKnownHostsFile {base}/known_hosts
    HostKeyAlias rex-auth-test
    StrictHostKeyChecking yes
    ConnectTimeout 5
    NumberOfPasswordPrompts 1
    ControlMaster no
    ControlPath none
    ProxyCommand none
    ProxyJump none
'''
 (base/name).write_text(text)
write_config('ssh_config','127.0.0.1',port)
write_config('ssh_config_docker',name,'22')
(base/'bin').mkdir(exist_ok=True)
(base/'bin'/'ssh').write_text('#!/bin/sh\nexec /usr/bin/ssh -F "$ATTYX_TEST_SSH_CONFIG" "$@"\n');(base/'bin'/'ssh').chmod(0o700)
(base/'askpass').write_text('#!/bin/sh\nprintf "prompt\\n" >> "$ATTYX_TEST_ASKPASS_LOG"\ncat "$ATTYX_TEST_PASSWORD_FILE"\n');(base/'askpass').chmod(0o700)
(base/'fixture.json').write_text(json.dumps({'container':name,'port':port,'network':name+'-network'}))
print('SSH fixture:',base,'container:',name,'localhost port:',port)
