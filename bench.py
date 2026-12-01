#!/usr/bin/env python3
"""Own binaries, own processes, fresh WAL per run; no sibling checkout dependency."""
import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import signal
import socket
import subprocess
import time
import urllib.request

ROOT = Path(__file__).resolve().parent

def get(port, path):
    with urllib.request.urlopen(f'http://127.0.0.1:{port}{path}', timeout=30) as response:
        return json.load(response)

def ready(port, process):
    for _ in range(600):
        if process.poll() is not None:
            raise RuntimeError('server exited; inspect service.log')
        try:
            return get(port, '/api/v1/metrics')
        except OSError:
            time.sleep(.05)
    raise RuntimeError('server readiness timeout')

def report(d):
    qps = sum(d[k] for k in ['status_requests', 'list_requests', 'lock_requests']) / d['simulation_seconds']
    print(f"{d['mode']}: users={d['users']:,} seats={d['seats']:,} success={d['success']:,} elapsed={d['simulation_seconds']:.3f}s HTTP QPS={qps:,.2f}", flush=True)
    print(f"Response bodies={d['response_bytes']/1e6:,.3f} MB; minimum wait={d['minimum_observed_wait_ms']:.6f}ms; valid={d['valid']}", flush=True)
    for name in ['http_all','list','lock_all','successful_user']:
        h=d['latencies'][name]
        print(f"{name}: samples={h['count']:,} p95={h['p95_ms']:.3f}ms p99={h['p99_ms']:.3f}ms",flush=True)

def main():
    p=argparse.ArgumentParser()
    p.add_argument('--mode',choices=['strict','sample'],default='strict')
    p.add_argument('--users',type=int,default=3000)
    p.add_argument('--concurrency',type=int)
    p.add_argument('--connections',type=int,default=256)
    p.add_argument('--workers',type=int,default=4)
    p.add_argument('--sample-size',type=int,default=4)
    p.add_argument('--port',type=int,default=19302)
    p.add_argument('--timeout-seconds',type=int,default=600)
    p.add_argument('--label',default='')
    a=p.parse_args()
    if a.concurrency is None:a.concurrency=128 if a.mode=='strict' else 16384
    if not (2<=a.users<=111111110 and a.concurrency>0 and a.connections>0 and 1<=a.workers<=64 and 1<=a.sample_size<=64 and 1<=a.timeout_seconds<=86400 and 1<=a.port<=65535):p.error('invalid scale, workers, timeout or port')
    if a.mode=='strict' and a.concurrency>a.connections:p.error('strict mode requires concurrency <= connections; one user per connection')
    if a.concurrency>64*a.connections:p.error('at most 64 active users per connection')
    if any(ch not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-' for ch in a.label):p.error('invalid label')
    for name in ['server','load']:
        if not (ROOT/'zig-out/bin'/name).is_file():p.error('run make build first')
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
        sock.bind(('127.0.0.1',a.port))
    tag=datetime.now().strftime('%Y%m%d-%H%M%S-%f')+f'-{a.mode}-{a.users}'+('-'+a.label if a.label else '')
    run=ROOT/'results'/tag;run.mkdir(parents=True,exist_ok=False)
    wal=ROOT/'run'/(tag+'.wal');wal.parent.mkdir(exist_ok=True)
    hardware={'system':platform.system(),'architecture':platform.machine(),'logical_cpus':os.cpu_count()}
    if platform.system()=='Darwin':
        hardware['cpu']=subprocess.check_output(['sysctl','-n','machdep.cpu.brand_string'],text=True).strip()
        hardware['memory_bytes']=int(subprocess.check_output(['sysctl','-n','hw.memsize'],text=True))
    fingerprints={str(f.relative_to(ROOT)):hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted(ROOT.glob('src/**/*.zig'))}
    for f in [ROOT/'Makefile',ROOT/'bench.py',ROOT/'build.zig',*sorted((ROOT/'src/assets').iterdir())]:
        fingerprints[str(f.relative_to(ROOT))]=hashlib.sha256(f.read_bytes()).hexdigest()
    fingerprints.update({str(f.relative_to(ROOT)):hashlib.sha256(f.read_bytes()).hexdigest() for f in sorted((ROOT/'zig-out/bin').iterdir()) if f.is_file()})
    (run/'environment.json').write_text(json.dumps({'arguments':vars(a),'hardware':hardware,'zig_version':subprocess.check_output(['zig','version'],text=True).strip(),'fingerprints':fingerprints,'note':'Direct Zig HTTP; no Caddy. Both client and service use explicit worker threads.'},indent=2)+'\n')
    server_args=[str(ROOT/'zig-out/bin/server'),'--port',str(a.port),'--seats',str(a.users*9//10),'--workers',str(a.workers),'--wal',str(wal)]
    client_args=[str(ROOT/'zig-out/bin/load'),'--port',str(a.port),'--users',str(a.users),'--mode',a.mode,'--concurrency',str(a.concurrency),'--connections',str(a.connections),'--workers',str(a.workers),'--sample-size',str(a.sample_size),'--delay-ms','100','--latency','true','--timeout-seconds',str(a.timeout_seconds),'--output',str(run/'result.json')]
    (run/'command.json').write_text(json.dumps({'server':server_args,'client':client_args},indent=2)+'\n')
    processes=[]
    try:
        with (run/'service.log').open('w') as log:
            def start():
                proc=subprocess.Popen(server_args,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT)
                processes.append(proc);ready(a.port,proc);return proc
            server=start()
            with (run/'client.log').open('w') as client_log,(run/'resources.csv').open('w') as resources:
                client=subprocess.Popen(client_args,cwd=ROOT,stdout=client_log,stderr=subprocess.STDOUT);processes.append(client)
                resources.write('elapsed_s,pid,cpu_percent,rss_kib\n');start_time=time.monotonic()
                while client.poll() is None:
                    if time.monotonic()-start_time>a.timeout_seconds+60:
                        raise RuntimeError('load generator exceeded outer deadline')
                    for proc in [server,client]:
                        rows=subprocess.run(['ps','-p',str(proc.pid),'-o','pid=,pcpu=,rss='],text=True,capture_output=True).stdout.split()
                        if len(rows)==3:resources.write(f'{time.monotonic()-start_time:.3f},'+','.join(rows)+'\n')
                    resources.flush();time.sleep(.5)
                code=client.wait()
            path=run/'result.json'
            if not path.is_file():raise RuntimeError('client failed without result; inspect client.log')
            d=json.loads(path.read_text())
            d['deployment']='zig-direct-http';d['run_finished_at']=datetime.now().astimezone().isoformat()
            path.write_text(json.dumps(d,indent=2)+'\n');report(d)
            server.send_signal(signal.SIGTERM);server.wait(timeout=30)
            if server.returncode!=0:raise RuntimeError('server shutdown failed; inspect service.log')
            recovered=start();audit=get(a.port,'/api/v1/audit')
            (run/'replay-audit.json').write_text(json.dumps(audit,indent=2)+'\n')
            if audit!=d['server_audit']:raise RuntimeError('WAL recovery mismatch')
            print('WAL recovery: PASS\nRESULT_DIR='+str(run),flush=True)
            return code
    finally:
        for proc in reversed(processes):
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
                try:proc.wait(timeout=30)
                except subprocess.TimeoutExpired:proc.kill();proc.wait()

if __name__=='__main__':raise SystemExit(main())
