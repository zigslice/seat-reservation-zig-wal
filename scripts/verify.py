#!/usr/bin/env python3
"""Independent wire assertions: not the production server's own valid flag."""
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import signal
import socket
import struct
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

ROOT=Path(__file__).resolve().parents[1]

def port():
    with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]

def request(p,path,body=None):
    data=None if body is None else json.dumps(body).encode()
    req=urllib.request.Request(f'http://127.0.0.1:{p}{path}',data=data,headers={'Content-Type':'application/json'})
    try:
        with urllib.request.urlopen(req,timeout=5) as r:return r.status,r.read()
    except urllib.error.HTTPError as e:
        with e:return e.code,e.read()

def start_server(p,wal,seats=90):
    proc=subprocess.Popen([str(ROOT/'zig-out/bin/server'),'--port',str(p),'--seats',str(seats),'--workers','4','--wal',str(wal)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    for _ in range(100):
        if proc.poll() is not None:raise RuntimeError('server failed')
        try:
            if request(p,'/api/v1/metrics')[0]==200:return proc
        except OSError:pass
        time.sleep(.02)
    proc.kill();proc.wait();raise RuntimeError('readiness timeout')

def stop(proc):
    proc.send_signal(signal.SIGTERM);proc.wait(timeout=10)
    if proc.returncode!=0:raise RuntimeError('unclean server exit')

class Integration(unittest.TestCase):
    def test_api_concurrency_and_durable_replay(self):
        with tempfile.TemporaryDirectory() as tmp:
            wal=Path(tmp)/'seats.wal';p=port();proc=start_server(p,wal)
            try:
                cases=[({'number':'1'},404),({'number':'00001'},404),({'number':'9999'},404),({'number':'0001','user':'user1'},200),({'number':'0001','user':'user1'},200),({'number':'0001','user':'user2'},409),({'number':'0002','user':''},200),({'number':'0002','user':''},200),({'number':'0003'},200),({'number':'0003'},409),({'number':'0004','user':'a"b'},200),({'number':'0004','user':'a"b'},200),({'number':'0004','user':'other'},409),({'number':'0005','user':'x'*257},400)]
                for body,code in cases:self.assertEqual(request(p,'/api/v1/lock',body)[0],code,body)
                with ThreadPoolExecutor(max_workers=24) as pool:
                    codes=list(pool.map(lambda i:request(p,'/api/v1/lock',{'number':'0005','user':f'racer{i}'})[0],range(24)))
                self.assertEqual(codes.count(200),1);self.assertEqual(codes.count(409),23)
                time.sleep(.25)
                full=json.loads(request(p,'/api/v1/list?free=1')[1]);self.assertEqual(len(full),85)
                self.assertTrue(all(set(row)=={'id','number','status'} and row['status']==1 and row['id']>5 for row in full))
                all_seats=json.loads(request(p,'/api/v1/list')[1]);self.assertEqual(len(all_seats),90)
                samples=json.loads(request(p,'/api/v1/list?sample=64')[1]);self.assertEqual(len(samples),64);self.assertTrue(all(x>5 for x in samples))
                before=json.loads(request(p,'/api/v1/audit')[1]);self.assertEqual(before['occupied'],5)
                bits=request(p,'/api/v1/map?start=1&count=90')[1];self.assertEqual(hashlib.sha256(bits).hexdigest(),before['bitmap_sha256'])
                self.assertEqual(bits[0]&31,31)
                self.assertEqual(request(p,'/status')[0],200);self.assertEqual(request(p,'/status.js')[0],200);self.assertEqual(request(p,'/status.css')[0],200)
            finally:stop(proc)
            data=wal.read_bytes();self.assertEqual(data[:8],b'SEATWAL1');self.assertEqual(struct.unpack('<Q',data[8:16])[0],90)
            # Parse the independent binary contract, checking record boundaries.
            records=[];i=16
            while i<len(data):
                seat,owner,n=struct.unpack_from('<IQI',data,i);i+=16;name=data[i:i+n];i+=n;records.append((seat,owner,name))
            self.assertEqual(i,len(data));self.assertEqual(len(records),5)
            self.assertEqual(records[0],(1,2,b''))
            with wal.open('ab') as f:f.write(b'partial')
            proc=start_server(p,wal)
            try:
                after=json.loads(request(p,'/api/v1/audit')[1]);self.assertEqual(before,after)
                self.assertEqual(request(p,'/api/v1/lock',{'number':'0004','user':'a"b'})[0],200)
                self.assertEqual(wal.stat().st_size,len(data))
            finally:stop(proc)

    def test_large_full_list_under_concurrent_backpressure(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=port();proc=start_server(p,Path(tmp)/'seats.wal',90000)
            try:
                baseline=request(p,'/api/v1/list?free=1')[1]
                seats=json.loads(baseline)
                self.assertEqual(len(seats),90000)
                self.assertEqual(seats[0],{'id':1,'number':'0001','status':1})
                self.assertEqual(seats[-1],{'id':90000,'number':'90000','status':1})
                expected=(len(baseline),hashlib.sha256(baseline).hexdigest())
                def fetch(_):
                    digest=hashlib.sha256();size=0
                    with urllib.request.urlopen(f'http://127.0.0.1:{p}/api/v1/list?free=1',timeout=20) as response:
                        while True:
                            chunk=response.read(4096)
                            if not chunk:break
                            size+=len(chunk);digest.update(chunk)
                            if size%65536==0:time.sleep(.0005)
                    return size,digest.hexdigest()
                with ThreadPoolExecutor(max_workers=32) as pool:
                    for actual in pool.map(fetch,range(64)):self.assertEqual(actual,expected)
            finally:stop(proc)

    def test_client_wire_order_wait_retries_and_histogram_counts(self):
        for mode,active,connections in [('strict',4,4),('sample',16,4)]:
            with self.subTest(mode=mode):
                state={'free':set(range(1,19)),'pages':0,'lists':0,'locks':0,'conflicts':0,'violations':[]}
                mu=threading.Lock();pending=defaultdict(deque);page_allowance=defaultdict(int)
                class Handler(BaseHTTPRequestHandler):
                    protocol_version='HTTP/1.1'
                    def log_message(self,*args):pass
                    def emit(self,obj,code=200):
                        b=json.dumps(obj,separators=(',',':')).encode();self.send_response(code);self.send_header('Content-Length',str(len(b)));self.end_headers();self.wfile.write(b);self.wfile.flush()
                    def do_GET(self):
                        conn=self.client_address
                        with mu:
                            if self.path=='/api/v1/audit':
                                bits=bytearray(3)
                                for i in range(1,19):
                                    if i not in state['free']:bits[(i-1)//8]|=1<<((i-1)%8)
                                self.emit({'total':18,'occupied':18-len(state['free']),'free':len(state['free']),'bitmap_sha256':hashlib.sha256(bits).hexdigest(),'journal_error':'<nil>'});return
                            if self.path=='/status':state['pages']+=1;page_allowance[conn]+=1;self.emit({'page':True});return
                            if self.path.startswith('/api/v1/list?'):
                                state['lists']+=1
                                if page_allowance[conn]<=0:state['violations'].append('list before page')
                                page_allowance[conn]-=1
                                ids=sorted(state['free'])
                                # Everyone sees the same legal candidate, forcing 409 and a full retry.
                                body=[{'id':n,'number':f'{n:04}','status':1} for n in ids] if mode=='strict' else ids[:1]
                                self.emit(body)
                                if ids:pending[conn].append((time.monotonic_ns(),set(ids)))
                                return
                            self.emit({},404)
                    def do_POST(self):
                        body=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                        with mu:
                            state['locks']+=1
                            if not pending[self.client_address]:state['violations'].append('POST without list')
                            else:
                                listed,ids=pending[self.client_address].popleft()
                                if time.monotonic_ns()-listed<100_000_000:state['violations'].append('POST before 100ms')
                                if int(body['number']) not in ids:state['violations'].append('seat absent from own list')
                            seat=int(body['number'])
                            if seat in state['free']:state['free'].remove(seat);self.emit({'result':'success'})
                            else:state['conflicts']+=1;self.emit({'result':'conflict'},409)
                server=ThreadingHTTPServer(('127.0.0.1',0),Handler);thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
                try:
                    with tempfile.TemporaryDirectory() as tmp:
                        result=Path(tmp)/'result.json'
                        cmd=[str(ROOT/'zig-out/bin/load'),'--port',str(server.server_port),'--users','20','--mode',mode,'--concurrency',str(active),'--connections',str(connections),'--workers','2','--output',str(result),'--timeout-seconds','20']
                        run=subprocess.run(cmd,capture_output=True,text=True,timeout=25)
                        self.assertEqual(run.returncode,0,run.stderr)
                        d=json.loads(result.read_text());self.assertTrue(d['valid']);self.assertTrue(d['latency_counts_valid']);self.assertGreaterEqual(d['minimum_observed_wait_ms'],100)
                        self.assertEqual(d['success'],18);self.assertEqual(state['free'],set());self.assertEqual(state['violations'],[])
                        self.assertEqual(d['status_requests'],state['pages']);self.assertEqual(d['list_requests'],state['lists']);self.assertEqual(d['lock_requests'],state['locks']);self.assertGreater(state['conflicts'],0)
                        for name in ['successful_user','attempt_to_lock_response']:self.assertGreaterEqual(d['latencies'][name]['min_ms'],100)
                        for h in d['latencies'].values():self.assertEqual(sum(n for _,n in h['buckets_upper_ns_count']),h['count'])
                finally:server.shutdown();server.server_close();thread.join()

if __name__=='__main__':unittest.main(verbosity=2)
