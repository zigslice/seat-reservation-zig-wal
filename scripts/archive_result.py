#!/usr/bin/env python3
"""Export verified, path-free synthetic results for this independent repository."""
import argparse
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('run',type=Path)
    parser.add_argument('output',type=Path)
    args=parser.parse_args()
    source=args.run/'result.json'
    d=json.loads(source.read_text())
    replay=json.loads((args.run/'replay-audit.json').read_text())
    env=json.loads((args.run/'environment.json').read_text())
    if not (d['valid'] and d['latency_counts_valid'] and d['minimum_observed_wait_ms']>=100 and d['server_audit']==replay):
        raise RuntimeError('refusing to export a failed or unrecovered run')
    for h in d['latencies'].values():
        if sum(n for _,n in h['buckets_upper_ns_count'])!=h['count']:
            raise RuntimeError('histogram count mismatch')
    d['recovery_audit']=replay
    d['reference_context']={
        'source_experiment':args.run.name,
        'source_result_sha256':hashlib.sha256(source.read_bytes()).hexdigest(),
        'hardware':env['hardware'],
        'zig_version':env['zig_version'],
        'arguments':env['arguments'],
        'fingerprints':env['fingerprints'],
        'note':'Client and service on the same machine; background load not isolated. Full sparse histogram buckets retained. No Caddy or Go runtime.',
    }
    args.output.parent.mkdir(parents=True,exist_ok=True)
    # Keep complete histograms without expanding each integer into a diff line.
    packed=[]
    for h in d['latencies'].values():
        packed.append(h['buckets_upper_ns_count'])
        h['buckets_upper_ns_count']=f'__HISTOGRAM_BUCKETS_{len(packed)-1}__'
    text=json.dumps(d,indent=2)
    for i,buckets in enumerate(packed):
        text=text.replace(json.dumps(f'__HISTOGRAM_BUCKETS_{i}__'),json.dumps(buckets,separators=(',',':')))
    args.output.write_text(text+'\n')

if __name__=='__main__':main()
