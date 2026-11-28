"""Loopback Drive, including conditional resumable commits and server-side ranges."""
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

folder = Path(sys.argv[1])
pdf = folder / "remote.pdf"
probe = folder / "probe.pdf"

def md5(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream,"md5").hexdigest() if hasattr(hashlib,"file_digest") else hashlib.md5(stream.read()).hexdigest()

class Drive(BaseHTTPRequestHandler):
    def reply(self,status,payload,headers=None):
        body = payload if isinstance(payload,bytes) else json.dumps(payload).encode()
        self.send_response(status)
        for k,v in (headers or {}).items(): self.send_header(k,v)
        self.send_header("Content-Length",str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_request(self):
        body=self.rfile.read(int(self.headers.get("Content-Length",0)))
        with (folder/"requests.jsonl").open("a") as log:
            log.write(json.dumps([self.command,self.path,len(body)])+"\n")
        route=urlsplit(self.path).path
        id=route.split("/")[-1]
        target=probe if id=="probe" else pdf
        if route=="/token": return self.reply(200,{"access_token":"fixture"})
        if route=="/v1/scripts/fixture:run":
            proc=subprocess.run(["node",str(Path(__file__).with_name("apps-script.cjs")),
                f"http://127.0.0.1:{self.server.server_port}"],input=body,capture_output=True,timeout=100)
            return self.reply(200,json.loads(proc.stdout) if proc.returncode==0 else {"error":{"message":proc.stderr.decode()}})
        if route=="/drive/v3/files" and self.command=="POST":
            probe.write_bytes(b"")
            return self.reply(200,{"id":"probe"})
        if route=="/drive/v3/files/probe" and self.command=="DELETE":
            return self.reply(204,b"")
        if route=="/drive/v3/files": return self.reply(200,{"files":[]})
        if id not in ("trip","probe"):return self.reply(404,{})
        if "alt=media" in self.path:
            if "Range" not in self.headers: return self.reply(200,target.read_bytes())
            start,end=map(int,self.headers["Range"][6:].split("-"))
            with target.open('rb') as f:
                f.seek(start)
                data=f.read(end-start+1)
            return self.reply(206,data,{"Content-Range":f"bytes {start}-{end}/{target.stat().st_size}"})
        if "uploadType=resumable" in self.path:
            if self.headers.get("If-Match")!=md5(target):return self.reply(412,{})
            (folder/(id+".partial")).write_bytes(b"")
            return self.reply(200,b"",{"Location":"https://www.googleapis.com/upload/session/"+id})
        if self.command=="PUT":
            partial=folder/(id+".partial")
            if route.startswith("/upload/session/"):
                start,end,total=map(int,re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)",self.headers["Content-Range"]).groups())
                if start!=partial.stat().st_size or len(body)!=end-start+1:return self.reply(400,{})
                with partial.open("ab") as f:f.write(body)
                if end+1!=total: return self.reply(308,b"",{"Range":f"bytes=0-{end}"})
            race=folder/"concurrent.pdf"
            if id=="trip" and race.exists():race.replace(target)
            ignore=(folder/"unsafe-final").exists() and route.startswith("/upload/session/")
            if "If-Match" in self.headers and self.headers["If-Match"]!=md5(target) and not ignore:
                return self.reply(412,{})
            if route.startswith("/upload/session/"):partial.replace(target)
            else:target.write_bytes(body)
        digest=md5(target)
        return self.reply(200,{"md5Checksum":digest,"title":"Fixture.pdf","etag":digest})

    do_GET=do_PUT=do_POST=do_DELETE=handle_request
    def log_message(self,*args):pass

server=ThreadingHTTPServer(("127.0.0.1",0),Drive)
print(server.server_port,flush=True)
server.serve_forever()
