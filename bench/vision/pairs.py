"""bench-verify times the process. Read the nested, per-turn clocks independently."""
import json, subprocess, sys
from pathlib import Path
from statistics import mean, median

tool = sys.argv[1]
runs = 8
sides = ('baseline','candidate')
stages = ('snapshot','register','request','response','roi','dispatch')

def read(p):
    return json.loads(Path(p).read_text())

def run(*args):
    subprocess.run([sys.executable, '-B', tool, *args], check=True)

def summary(values):
    return [round(f(values), 4) for f in (median, min, max)]

def compare(mode):
    folder = Path(mode)
    folder.mkdir()
    spec = dict(version=1, id='vision-'+mode, question='Do warm capture changes reduce offline click time?',
        finishLine='More than 10% lower elapsed time with exact screenshot, request and grid parity.',
        scope='component', unit='ms', direction='lower_is_better', minimumUsefulGain=0.10,
        runs=runs, warmup=1, timeoutSeconds=15, interleave=True,
        equivalence=dict(mode='exact_sha256', minBytes=12*(10240+3072+8)),
        sentinels=dict(latencyInjectMs=350, latencyEnv='VISION_DELAY_MS', corruptEnv='VISION_CORRUPT'),
        caveats=['Process wall includes setup, output, verification and one priming click. See per-turn logs for internal times. Synthetic only.'])
    for side, binary in zip(sides, ('main','candidate')):
        spec[side] = dict(label=binary, cmd=['./'+binary, mode, mode],
            tunedNote='Swift -O whole-module, 1 thread, Swift 5 mode, identical synthetic inputs and fixed SSE.')
    config, out = mode+'.spec.json', mode+'.receipt.json'
    Path(config).write_text(json.dumps(spec,indent=2))
    run('run', config, '--out', out, '--calibrate')
    run('verify', out, '--check-spec', config)
    receipt = read(out)
    assert receipt['calibration']['passed'] and receipt['equivalence']['ok']
    assert receipt['execution']['order'] == ['AB','BA']*(runs//2)
    assert len(receipt['execution']['pairs']) == runs
    assert len(list(folder.glob('run_*.out.json'))) == 2*runs
    # Independently decode the captured warmup payloads, outside the timer.
    from base64 import b64decode
    import hashlib
    raw = (folder/'warm_0_baseline.out').read_bytes()
    assert raw == (folder/'warm_0_candidate.out').read_bytes()
    result, medians, expected = {}, [], None
    offset = 0
    for r in read(folder/'warm_0_baseline.out.json'):
        body = json.loads(raw[offset:offset+r['body']])
        url = body['messages'][-1]['content'][-1]['image_url']['url']
        jpeg = b64decode(url.split(',',1)[1], validate=True)
        assert len(jpeg)==r['jpeg'] and jpeg.startswith(bytes.fromhex('ffd8')) and jpeg.endswith(bytes.fromhex('ffd9'))
        offset += r['body']+3072+10240
        assert int.from_bytes(raw[offset:offset+8], 'little') == r['pts']
        offset += 8
    assert offset == len(raw)
    result['warm_sha256'] = hashlib.sha256(raw).hexdigest()
    for side in sides:
        groups = [read(folder/f'run_{i}_{side}.out.json') for i in range(runs)]
        for rows in groups:
            assert len(rows) == 12
            for i, row in enumerate(rows, 1):
                assert row['turn']==i and row['pts']==1000+8*i and row['body']>row['jpeg']>0
                assert row['frame']==(0 if mode=='idle' or i%2==0 else (i+1)//2)
                assert row['total']==sum(row[k] for k in stages) and all(row[k]>0 for k in stages)
            sizes = [(r['jpeg'],r['body']) for r in rows]
            if expected is None:
                expected = sizes
            assert sizes == expected
        clocks = {k:[median(r[k] for r in g)/1e6 for g in groups] for k in stages+('total',)}
        result[side] = {k:summary(v) for k,v in clocks.items()}
        medians.append(clocks['total'])
    # Check the sentinel also reached the inner interval. The process timer alone
    # cannot catch a clock starting too late or stopping before model submission.
    delayed = [read(p)[0] for p in folder.glob('cal_lat_*.out.json')]
    assert delayed and all(r['total'] >= r['request'] >= 350_000_000 for r in delayed)
    result['pair_ms'] = list(zip(*medians))
    result['paired_gain_pct'] = summary([100*(a-b)/a for a,b in zip(*medians)])
    result['bytes_mean_min_max'] = {key:[mean(v),min(v),max(v)] for key,v in zip(('jpeg','body'), zip(*expected))}
    result['body_sum'] = sum(b for _,b in expected)
    result['body_per_turn'] = [b for _,b in expected]
    result['process_verdict'] = receipt['verdict']
    result['disjoint_faster'] = max(medians[1]) < min(medians[0])
    print(mode,json.dumps(result),flush=True)
    return result

summary_data = {mode:compare(mode) for mode in ('fresh','idle','held')}
Path('summary.json').write_text(json.dumps(summary_data,indent=2)+'\n')
