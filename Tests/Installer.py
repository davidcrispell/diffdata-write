"""Exercise the packaged launcher in a disposable home. Never change system permissions."""
from pathlib import Path
import os
import plistlib
import subprocess
import tempfile
import shutil
import zipfile

base = Path(__file__).resolve().parents[1]
source = (base / "start").read_text()
# Instrument a temporary copy only. The distributed installer has no test hooks.
assert source.count("/usr/bin/tccutil") == 1 and source.count("/usr/bin/open") == 2
assert source.count('"$source_app/Contents/MacOS/DiffDataWrite" --prepare-update') == 1
mock = source.replace("/usr/bin/tccutil", "mock_tcc").replace("/usr/bin/open", "mock_open")
mock = mock.replace('"$source_app/Contents/MacOS/DiffDataWrite" --prepare-update', 'mock_prepare')
mock = mock.replace('"$source_app/Contents/MacOS/DiffDataWrite" "$1"', 'echo "inspect $1" >> "$log"')
assert 'tccutil' not in mock and '/usr/bin/open' not in mock and '--prepare-update' not in mock
mock = mock.replace('set -euo pipefail', '''set -euo pipefail
mock_tcc() { echo "reset-call $*" >> "$log"; [[ "${fail_service:-}" != "$2" ]]; }
mock_open() { echo "launch $*" >> "$log"; }
mock_prepare() { echo check-stopped >> "$log"; [[ "${busy:-}" != yes ]]; }''')
with tempfile.TemporaryDirectory(dir=base/'build',prefix='tmp-install-') as tmp:
    folder=Path(tmp)
    home=folder/'Test User'
    home.mkdir()
    log=folder/'calls'
    test=folder/'test copy'
    (test/'build').mkdir(parents=True)
    shutil.copy2(base/'build/DiffDataWrite.zip',test/'build/DiffDataWrite.zip')
    installer=test/'start'
    installer.write_text(mock)
    app=home/'Applications/DiffData Write.app'
    launch='launch '+str(app)+' --args --show'
    def run(*args, code=0, **kwargs):
        log.write_text("")
        result=subprocess.run(['/bin/bash',str(installer),*args],env=dict(
            PATH='/usr/bin:/bin:/usr/sbin:/sbin',HOME=str(home),TMPDIR=str(folder),log=str(log),**kwargs),
            capture_output=True,text=True)
        assert result.returncode==code, result
        assert not list(folder.glob('diffdata-write.*'))
        return log.read_text().splitlines()
    for flag in ('--diagnose','--report','--replay'):
        assert run(flag,'--record',code=2)==[]
        assert run('--prompts-only',flag,code=2)==[]
    assert run('--report')==['inspect --report']
    assert run('--replay')==['inspect --replay']
    assert not app.exists()
    assert run()==[launch+' --installed']
    subprocess.run(['/usr/bin/codesign','--verify','--strict',str(app)],check=True)
    assert plistlib.loads((app/'Contents/Info.plist').read_bytes())==plistlib.loads((base/'Info.plist').read_bytes())
    before=app.stat().st_ino
    helper=app/'Contents/Helpers/whisper-cli'
    resources=app/'Contents/Resources'
    assert os.access(helper,os.X_OK) and (resources/'ggml-base.en.bin').stat().st_size>100_000_000
    assert all((resources/name).stat().st_size for name in ('jfk.wav','Whisper-LICENSE.txt'))
    assert (resources/'wespeaker.mlmodelc/weights/weight.bin').stat().st_size==13264960
    assert (resources/'WeSpeaker-LICENSE.txt').stat().st_size > 0
    # Use a tiny incomplete package first. The existing copy must survive.
    cache=test/'build/DiffDataWrite.zip'
    good=test/'verified.zip'
    cache.rename(good)
    bundle='DiffData Write.app/Contents/'
    with zipfile.ZipFile(cache,'w') as broken:
        broken.writestr(bundle+'Info.plist',(base/'Info.plist').read_bytes())
        for name in ['Helpers/whisper-cli','Resources/jfk.wav','Resources/Whisper-LICENSE.txt']:
            broken.writestr(bundle+name,'placeholder')
    assert run('--install-only',code=1)==[] and app.stat().st_ino==before
    # A source checkout can repair the cache. Only the rebuild invocation is
    # stubbed here. The staged application and its signed helper are real.
    shutil.copy2(base/'Info.plist',test/'Info.plist')
    builder=test/'build.sh'
    builder.write_text('#!/bin/bash\nset -eu\necho rebuild >> "$log"\ncp verified.zip build/DiffDataWrite.zip\n')
    builder.chmod(0o700)
    assert run('--install-only')==['rebuild'] and app.stat().st_ino==before
    assert run('--install-only')==[] and app.stat().st_ino==before
    manifest=plistlib.loads((base/'Info.plist').read_bytes())
    manifest['CFBundleVersion']=str(int(manifest['CFBundleVersion'])+1)
    (test/'Info.plist').write_bytes(plistlib.dumps(manifest))
    assert run('--install-only')==['rebuild'] and app.stat().st_ino==before
    shutil.copy2(base/'Info.plist',test/'Info.plist')
    print("PASS · bundled Whisper, incomplete package rejection, missing-model and stale-build repair, cache reuse")
    assert run()==['check-stopped',launch+' --reinstall']
    invitation=folder/'Research setup.json'
    invitation.write_text((base/'Examples/Research-Focus.json').read_text())
    assert run('--config',str(invitation))==['check-stopped',launch+' --reinstall --config '+str(invitation)]
    assert run('--config',os.path.relpath(invitation))==['check-stopped',launch+' --reinstall --config '+str(Path.cwd()/os.path.relpath(invitation))]
    assert run('--config',str(invitation),'--record',code=2)==[]
    assert run('--config',str(folder/'missing.json'),code=2)==[]
    assert run('--config',code=2)==[]
    assert run('--record','--config',str(invitation),code=2)==[]
    print("PASS · setup paths resolve from the caller, including spaces, and cannot include recording flags")
    assert run('--diagnose')==['check-stopped',launch+' --reinstall --diagnose']
    assert run('--diagnose',busy='yes',code=1)==['check-stopped']
    assert run('--report',busy='yes')==['inspect --report']
    assert run('--replay',busy='yes')==['inspect --replay']
    print("PASS · test mode rejects mixed launches and offline commands bypass install, launch and permission checks")
    assert run(busy='yes',code=1)==['check-stopped']
    assert run('--install-only')==[]
    assert run('--prompts-only')==[launch+' --prompts-only']
    assert run('--docs-and-codex')==['check-stopped',launch+' --reinstall --docs-and-codex']
    assert run('--no-vision')==['check-stopped',launch+' --reinstall --no-vision']
    assert run('--repair-permissions','--prompts-only',code=2)==[]
    assert run('--repair-permissions','--install-only',code=2)==[]
    assert run('--docs-and-codex','--repair-permissions',code=2)==[]
    assert run('--repair-permissions',busy='yes',code=1)==['check-stopped']
    expected=['check-stopped','reset-call reset Accessibility org.diffdata.write',
              'reset-call reset ScreenCapture org.diffdata.write',launch+' --permission-setup']
    assert run('--repair-permissions')==expected
    assert run('--repair-permissions',fail_service='ScreenCapture')==expected
    expected[-1]+=' --docs-and-codex'
    assert run('--repair-permissions','--docs-and-codex')==expected
    assert before==app.stat().st_ino and list(folder.rglob('*.app'))==[app]
    print("PASS · clean install, repeat install, CLI, wrong options, busy app, two app-specific resets, partial failure and explicit relaunch (mock OS commands)")
    # Use real ad hoc signatures for the comparison, never real TCC or launch calls.
    def older_local_build():
        info = app/'Contents/Info.plist'
        manifest = plistlib.loads(info.read_bytes())
        manifest['CFBundleVersion'] = str(int(manifest['CFBundleVersion'])-1)
        info.write_bytes(plistlib.dumps(manifest))
        subprocess.run(['/usr/bin/codesign','--force','--sign','-','--timestamp=none',
                        '--identifier','org.diffdata.write',str(app)],check=True,capture_output=True)
        subprocess.run(['/usr/bin/codesign','--verify','--strict',str(app)],check=True)
    older_local_build()
    assert run(code=1,busy='yes')==['check-stopped']
    assert run()==['check-stopped',launch+' --reinstall --identity-changed']
    assert run()==['check-stopped',launch+' --reinstall']
    older_local_build()
    assert run('--prompts-only')==['check-stopped',launch+' --installed --prompts-only']
    older_local_build()
    assert run('--repair-permissions')==['check-stopped','reset-call reset Accessibility org.diffdata.write',
        'reset-call reset ScreenCapture org.diffdata.write',launch+' --installed --permission-setup']
    shutil.rmtree(app)
    previous = home/'Library/Application Support/DiffData Write'
    previous.mkdir(parents=True)
    (previous/'Current.json').write_text('{}')
    assert run()==[launch+' --reinstall']
    print("PASS · repeat install, changed signature and restored app request one in-app refresh. CLI skips it and explicit reset runs once")

# Exercise the packaged offline commands, with a real local JSONL fixture in
# a disposable macOS application support directory. No UI or real session.
import json
with tempfile.TemporaryDirectory(dir=base/'build',prefix='offline-') as tmp:
    home=Path(tmp)/'Blank Home'
    trace=home/'Library/Application Support/DiffData Write/Diagnostics/Latest.jsonl'
    trace.parent.mkdir(parents=True,mode=0o700)
    env=dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin',HOME=str(home),CFFIXED_USER_HOME=str(home),TMPDIR=tmp)
    def inspect(flag,code=0):
        result=subprocess.run([base/'start',flag],env=env,capture_output=True,text=True)
        assert result.returncode==code, (result.returncode,result.stderr[:200])
        return result.stdout
    assert 'No usable capture test' in inspect('--report',1)
    def sample(n,us,action,recent):
        return dict(event='field',us=us,fixture=dict(prefix=n,suffix=0),length=n,
                    newField=us==0,caret=n,selection=0,trigger='poll',recent=recent,outcome=action)
    rows=[dict(event='start',us=0,source='Codex chats',build=11),
          sample(0,0,'baseline',False),sample(5,130000,'accepted',True),
          sample(29,370000,'accepted',True),
          dict(event='output',us=500000,exact=True,outputID=1,length=29),
          dict(event='stop',us=600000)]
    trace.write_text(''.join(json.dumps(row)+'\n' for row in rows))
    trace.chmod(0o600)
    original=trace.read_bytes()
    assert 'Longest matching input 29/29' in inspect('--report')
    assert 'Exact sentence in export.' in inspect('--replay')
    assert trace.read_bytes()==original
    # Legacy and current logs can coexist. Never replay a source under a different name.
    other = trace.parent/'Slack.jsonl'
    other.write_bytes(original.replace(b'Codex chats',b'Slack'))
    other.chmod(0o600)
    docs = trace.parent/'GoogleDocs.jsonl'
    docs.write_bytes(original)
    docs.chmod(0o600)
    both = inspect('--replay')
    assert 'Codex chats · build 11' in both and 'Slack · build 11' in both
    assert both.count('Exact sentence in export.') == 2 and 'Google Docs' not in both
    docs.write_bytes(original.replace(b'Codex chats',b'Google Docs'))
    assert 'Google Docs has OCR measurements only' in inspect('--replay')
    # No sentence or writing is available to an offline reader of a free test.
    free = [dict(event='start',us=0,source='Google Docs',build=16,testKind='free'),
            dict(event='ocr',us=100000,lines=2,retriedAfter=dict(category='vision',code=9)),
            dict(event='output',us=200000,outputID=1,length=35),
            dict(event='ocrFailed',us=1230000,retriedAfter=dict(category='other',code=0),
                 ocrIssue=dict(category='vision',code=8)),
            dict(event='stop',us=2000000)]
    docs.write_text(''.join(json.dumps(row)+'\n' for row in free))
    snapshot=docs.read_bytes()
    output=inspect('--replay').split('Google Docs · build 16')[-1].split('\n\n')[0]
    assert 'Free writing' in output and '1 record captured.' in output
    assert 'OCR retries 2  ·  Recovered 1' in output and 'OCR failures 1' in output
    assert 'Last OCR failure at 1.2s · Unknown error (0) → Vision (8)' in output
    assert 'preview text not saved' in output and 'Free writing has no text replay' in output
    assert 'Blue kites' not in output and '29/29' not in output
    assert docs.read_bytes()==snapshot
    print("PASS · free writing report shows retry outcomes and failure timing without restoring text")
    assert not (home/'Applications').exists()
    assert not (trace.parent.parent/'Current.json').exists()
    assert not list(Path(tmp).glob('write-test-*'))
    print("PASS · signed report and replay commands read a temporary fixture, export exactly and leave no project")
