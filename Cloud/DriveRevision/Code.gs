// Called with the signed-in user's Google credentials through scripts.run.
function appendRevision(edit) {
  const valid = /^[a-zA-Z0-9_-]+$/.test(edit.id) && /^[0-9a-f]{32}$/.test(edit.base)
    && /^[0-9a-f]{32}$/.test(edit.result) && typeof edit.etag === 'string'
    && edit.tail.length <= 2 * 1024 * 1024 && edit.length <= 32 * 1024 * 1024;
  if (!valid) throw new Error('Invalid revision.');
  const root = 'https://www.googleapis.com/';
  const headers = {Authorization: 'Bearer ' + ScriptApp.getOAuthToken(), 'If-Match': edit.etag};
  const read = UrlFetchApp.fetch(root + 'drive/v3/files/' + edit.id + '?alt=media',
    {headers: {Authorization: headers.Authorization}, muteHttpExceptions: true});
  if (read.getResponseCode() !== 200) throw new Error('Drive read failed: ' + read.getResponseCode());
  const original = read.getBlob().getBytes();
  function md5(bytes) {
    return Utilities.computeDigest(Utilities.DigestAlgorithm.MD5, bytes)
      .map(b => ((b + 256) % 256).toString(16).padStart(2, '0')).join('');
  }
  if (original.length !== edit.length || md5(original) !== edit.base) throw new Error('Base revision changed.');
  const bytes = original.concat(Utilities.base64Decode(edit.tail));
  if (md5(bytes) !== edit.result) throw new Error('Revision checksum mismatch.');
  const response = UrlFetchApp.fetch(root + 'upload/drive/v2/files/' + edit.id
    + '?uploadType=media&fields=etag,title,md5Checksum',
    {method: 'put', headers, contentType:'application/pdf', payload: Utilities.newBlob(bytes, 'application/pdf'),
      muteHttpExceptions:true});
  if (response.getResponseCode() !== 200) throw new Error('Drive write failed: ' + response.getResponseCode());
  const result = JSON.parse(response.getContentText());
  if (result.md5Checksum !== edit.result) throw new Error('Unexpected saved revision.');
  return result;
}

// Large revisions reuse bounded ranges of the existing Drive file. Only the last
// request publishes the revision. Probe that exact conditional commit before use.
const DRIVE_ROOT = 'https://www.googleapis.com/';
const RANGE_SIZE = 4 * 1024 * 1024;
function googleRequest_(url, method, headers, payload) {
  const options = {method, headers:Object.assign({Authorization:'Bearer '+ScriptApp.getOAuthToken()},headers),
    followRedirects:false,muteHttpExceptions:true};
  if (payload !== undefined) options.payload = payload;
  return UrlFetchApp.fetch(url,options);
}
function header_(response,key) {
  const headers=response.getAllHeaders();
  const name=Object.keys(headers).find(k=>k.toLowerCase()===key.toLowerCase());
  return name ? String(headers[name]) : '';
}
function checkStatus_(response,code) {
  if(response.getResponseCode()!==code) throw new Error('Drive returned HTTP '+response.getResponseCode());
  return response;
}
function session_(id,etag,total) {
  const response=googleRequest_(DRIVE_ROOT+'upload/drive/v2/files/'+id+'?uploadType=resumable&fields=etag,title,md5Checksum',
    'put',{'If-Match':etag,'X-Upload-Content-Type':'application/pdf','X-Upload-Content-Length':String(total),
    'Content-Type':'application/json'},'{}');
  checkStatus_(response,200);
  const url=header_(response,'Location');
  if (!/^https:\/\/www\.googleapis\.com\/upload\//.test(url)) throw new Error('Unexpected Drive upload session.');
  return url;
}
function sendPart_(url,etag,offset,total,bytes) {
  return googleRequest_(url,'put',{'If-Match':etag,
    'Content-Range':'bytes '+offset+'-'+(offset+bytes.length-1)+'/'+total},
    Utilities.newBlob(bytes,'application/pdf'));
}
function checkResumableWrites_() {
  const cache=CacheService.getUserCache();
  if(cache.get('conditional-final-part-v1')==='yes') return;
  const create=googleRequest_(DRIVE_ROOT+'drive/v3/files?fields=id','post',{'Content-Type':'application/json'},
      JSON.stringify({name:'Drishi Reader resumable write check',parents:['appDataFolder']}));
  const id=JSON.parse(checkStatus_(create,200).getContentText()).id;
  const media=DRIVE_ROOT+'upload/drive/v2/files/'+id+'?uploadType=media&fields=etag,title,md5Checksum';
  try {
    const initial=JSON.parse(checkStatus_(googleRequest_(media,'put',{},Utilities.newBlob([1],'application/pdf')),200).getContentText());
    const block=new Array(256*1024).fill(0);
    const session=session_(id,initial.etag,block.length+1);
    checkStatus_(sendPart_(session,initial.etag,0,block.length+1,block),308);
    const other=JSON.parse(checkStatus_(googleRequest_(media,'put',{'If-Match':initial.etag},Utilities.newBlob([2],'application/pdf')),200).getContentText());
    checkStatus_(sendPart_(session,initial.etag,block.length,block.length+1,[3]),412);
    const actual=JSON.parse(checkStatus_(googleRequest_(DRIVE_ROOT+'drive/v2/files/'+id+'?fields=md5Checksum','get',{}),200).getContentText());
    if(actual.md5Checksum!==other.md5Checksum) throw new Error('Drive did not preserve the concurrent revision.');
    cache.put('conditional-final-part-v1','yes',1800);
  } finally {
    googleRequest_(DRIVE_ROOT+'drive/v3/files/'+id,'delete',{});
  }
}
function appendLargeRevision(edit) {
  if (!/^[a-zA-Z0-9_-]+$/.test(edit.id) || !Number.isSafeInteger(edit.length) || edit.length<=0
      || edit.tail.length>2*1024*1024 || !Array.isArray(edit.chunks)
      || edit.chunks.length!==Math.ceil(edit.length/RANGE_SIZE)) throw new Error('Invalid large revision.');
  const suffix=Utilities.base64Decode(edit.tail);
  const total=edit.length+suffix.length;
  const meta=JSON.parse(checkStatus_(googleRequest_(DRIVE_ROOT+'drive/v2/files/'+edit.id+'?fields=etag,md5Checksum',
      'get',{}),200).getContentText());
  if(meta.etag!==edit.etag || meta.md5Checksum!==edit.base) throw new Error('Base revision changed.');
  checkResumableWrites_();
  const session=session_(edit.id,edit.etag,total);
  for(let offset=0;offset<edit.length;offset+=RANGE_SIZE) {
    const end=Math.min(edit.length,offset+RANGE_SIZE)-1;
    const range='bytes='+offset+'-'+end;
    const read=googleRequest_(DRIVE_ROOT+'drive/v3/files/'+edit.id+'?alt=media','get',{Range:range});
    checkStatus_(read,206);
    if(header_(read,'Content-Range')!=='bytes '+offset+'-'+end+'/'+edit.length) throw new Error('Unexpected source range.');
    let bytes=read.getBlob().getBytes();
    if(bytes.length!==end-offset+1) throw new Error('Incomplete source range.');
    const final=end+1===edit.length;
    if(final) bytes=bytes.concat(suffix);
    const sum=Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256,bytes).map(b=>((b+256)%256).toString(16).padStart(2,'0')).join('');
    if(sum!==edit.chunks[offset/RANGE_SIZE]) throw new Error('Source range changed.');
    const sent=sendPart_(session,edit.etag,offset,total,bytes);
    if(final){
      const result=JSON.parse(checkStatus_(sent,200).getContentText());
      if(result.md5Checksum!==edit.result) throw new Error('Unexpected saved revision.');
      return result;
    }
    checkStatus_(sent,308);
    if(header_(sent,'Range')!=='bytes=0-'+end) throw new Error('Drive did not acknowledge the entire range.');
  }
}
