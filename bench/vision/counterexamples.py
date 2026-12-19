"""Plant isolated faults in generated copies only. Never compile them into timing runs."""
from pathlib import Path
import os, subprocess, sys

source, dest = map(Path, sys.argv[1:])
dest.mkdir()
temp = dest.resolve()
home = temp/'home'
home.mkdir()
for d in ('tmp','codex','claude'):
    (temp/d).mkdir()
env = dict(PATH='/usr/bin:/bin:/usr/sbin:/sbin',HOME=str(home),CFFIXED_USER_HOME=str(home),
           CODEX_HOME=str(temp/'codex'),CLAUDE_CONFIG_DIR=str(temp/'claude'),
           TMPDIR=str(temp/'tmp')+'/',CLANG_MODULE_CACHE_PATH=str(temp/'cache'))
files = []
for f in (source/'candidate-src').glob('*.swift'):
    code = f.read_text()
    if f.name == 'MediaPipelines.swift':
        # A single fault is enabled per invocation. Nothing touches a real stream.
        prod, harness = code.split('// Appended to a scratch copy')
        cases = [
          ('!includeLuma || cached.includesLuma,', 'fault == "partial" || !includeLuma || cached.includesLuma,'),
          ('captureMonotonicNS: confirmedNS,', 'captureMonotonicNS: fault == "time" ? s.captureMonotonicNS : confirmedNS,'),
          ('abs(cached.quality - quality) < 0.0001 {', 'fault == "quality" || abs(cached.quality - quality) < 0.0001 {'),
          ('self.displayID == displayID,', 'self.displayID == (fault == "display" ? 42 : displayID),'),
          ('self.effectiveKeptOwn == keepingOwnWindows.subtracting(excludedIDs)',
           'self.effectiveKeptOwn == keepingOwnWindows.subtracting(fault == "exclusion" ? [] : excludedIDs)')]
        for old,new in cases:
            assert prod.count(old)==1, old
            prod = prod.replace(old,new)
        old = 'latestBuffer = pb'
        assert harness.count(old)==1
        harness = harness.replace(old, 'if fault != "pixels" || latestBuffer == nil { latestBuffer = pb }')
        code = prod + '\nprivate let fault = CommandLine.arguments.last!\n// Appended to a scratch copy' + harness
    if f.name == 'FixtureComputahDriver.swift':
        assert code.count('onButtonClicked?(label)')==1
        code=code.replace('onButtonClicked?(label)','if CommandLine.arguments.last != "dispatch" { onButtonClicked?(label) }')
    path = dest/f.name
    path.write_text(code)
    files.append(path)
exe = temp/'mutant'
subprocess.run(['swiftc','-j','1','-num-threads','1','-whole-module-optimization','-Onone',
                '-swift-version','5','-target','arm64-apple-macosx26.0',*sorted(files),source/'Pixels.swift','-o',exe],
                check=True, env=env)
env['BENCH_OUT_FILE']=str(temp/'dispatch.out')
for case,reason in [('clean',None),('partial','full snapshot lost grids'),('pixels','replacement JPEG or time at 1'),
                    ('display','display or privacy policy'),('exclusion','display or privacy policy'),
                    ('time','idle confirmation'),('quality','wrong quality cache hit'),('dispatch','invalid turn 0')]:
    result = subprocess.run([exe,'fresh' if case=='dispatch' else 'edges',temp,case],env=env,
                            capture_output=True,text=True,timeout=15)
    print(case,result.returncode,result.stdout.strip(),result.stderr.strip(),flush=True)
    if reason is None:
        assert result.returncode==0 and 'PASS' in result.stdout
    else:
        assert result.returncode==1 and result.stderr.strip()=='FAIL '+reason
