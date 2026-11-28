// Exercise the shipped script against the loopback Drive HTTP server.
const fs = require('node:fs');
const vm = require('node:vm');
const crypto = require('node:crypto');
const {spawnSync} = require('node:child_process');
const path = require('node:path');
const origin = process.argv[2];
const context = {
  CacheService: {getUserCache:()=>({get:()=>null,put:()=>{}})},
  ScriptApp: { getOAuthToken: () => 'fixture' },
  Utilities: {
    DigestAlgorithm: { MD5: 'md5', SHA_256:'sha256' },
    computeDigest: (alg, bytes) => Array.from(crypto.createHash(alg).update(Buffer.from(bytes)).digest()),
    base64Decode: str => Array.from(Buffer.from(str,'base64')),
    newBlob: bytes => Buffer.from(bytes)
  },
  UrlFetchApp: {
    fetch: (url, options) => {
      const u = new URL(url);
      if (u.origin !== 'https://www.googleapis.com') throw new Error('Unexpected host');
      const args = ['-sS','--max-time','20','-D','-','-H','Expect:','-w','%{http_code}','-X',(options.method || 'GET').toUpperCase()];
      for (const [k,v] of Object.entries(options.headers)) args.push('-H',k+': '+v);
      if (options.payload) args.push('--data-binary','@-');
      const res = spawnSync('curl',[...args,origin+u.pathname+u.search],
        {input:options.payload,maxBuffer:40*1024*1024});
      if (res.status !== 0) throw new Error('Loopback transfer failed');
      const end=res.stdout.indexOf('\r\n\r\n');
      const headers=Object.fromEntries(res.stdout.subarray(0,end).toString().split('\r\n').slice(1).map(line=>{
        const i=line.indexOf(':');return [line.slice(0,i),line.slice(i+1).trim()];
      }));
      const body = res.stdout.subarray(end+4,-3), status = Number(res.stdout.subarray(-3).toString());
      return {getAllHeaders:()=>headers,getResponseCode:()=>status,getBlob:()=>({getBytes:()=>Array.from(body)}),getContentText:()=>body.toString()};
    }
  },
  request: JSON.parse(fs.readFileSync(0,'utf8'))
};
vm.createContext(context);
vm.runInContext(fs.readFileSync(path.join(__dirname,'../../Cloud/DriveRevision/Code.gs'),'utf8'),context);
const result = vm.runInContext('({appendRevision,appendLargeRevision})[request.function](request.parameters[0])',context);
process.stdout.write(JSON.stringify({done:true,response:{result}}));
