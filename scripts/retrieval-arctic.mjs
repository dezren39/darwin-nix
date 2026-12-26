// SPDX-License-Identifier: MIT OR Apache-2.0
// Local-only, resumable embedding phase. Never invokes the opencode service CLI.
import { readFile, writeFile, open, stat } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
const base = '.retrieval-rerun/';
const hash = text => createHash('sha256').update(text).digest('hex');
if (process.env.RETRIEVAL_ARCTIC_APPROVED !== '1') throw Error('Explicit memory clearance is required');
const datasetText = await readFile(base + 'dataset.json', 'utf8');
const dataset = JSON.parse(datasetText);
const frozen = JSON.parse(await readFile(base + 'freeze-summary.json', 'utf8'));
if (hash(datasetText) !== frozen.datasetSha256) throw Error('Frozen dataset fingerprint mismatch');
const runtimeSource = process.env.ARCTIC_PROCESS_SOURCE, snapshot = process.env.LOCAL_EMBED_SNAPSHOT;
if (!runtimeSource || !snapshot) throw Error('Set ARCTIC_PROCESS_SOURCE and rooted LOCAL_EMBED_SNAPSHOT');
const { createNativeProcessEmbedder } = await import(pathToFileURL(runtimeSource).href);
const backend = createNativeProcessEmbedder();
const input = texts => ({ backend: { kind: 'native-onnx', snapshotDir: snapshot, maxTokens: 8192 }, inputs: texts, nativeDimensions: 768 });
const rssOf = pid => Number(execFileSync('/bin/ps', ['-o', 'rss=', '-p', String(pid)], { encoding: 'utf8' }).trim()) * 1024;
const memory = phase => { const pids = backend.pids(); return { phase, parentRssBytes: rssOf(process.pid), childRssBytes: pids.reduce((sum,pid)=>sum+rssOf(pid),0), workerCount: pids.length }; };
const freeMemory = () => {
  const text = execFileSync('/usr/bin/memory_pressure', ['-Q'], { encoding: 'utf8' });
  const match = text.match(/System-wide memory free percentage:\s*(\d+)%/);
  if (!match) throw Error('Cannot establish machine free-memory percentage');
  return Number(match[1]);
};
const manifestPath = base + 'arctic-vector-manifest.json', binaryPath = base + 'arctic-vectors.f32';
let cache;
try { cache = JSON.parse(await readFile(manifestPath,'utf8')); } catch(error) { if(error.code !== 'ENOENT') throw error; cache = { datasetSha256: frozen.datasetSha256, offsets: {}, batches: [] }; }
if(cache.datasetSha256 !== frozen.datasetSha256) throw Error('Vector cache belongs to another evidence set');
const vectors = new Map();
if(Object.keys(cache.offsets).length) {
  const bytes=await readFile(binaryPath);
  for(const [key,offset] of Object.entries(cache.offsets)) {
    if(offset+768*4>bytes.byteLength)throw Error('Incomplete binary vector cache');
    vectors.set(key,new Float32Array(bytes.buffer.slice(bytes.byteOffset+offset,bytes.byteOffset+offset+768*4)));
  }
}
const binary=await open(binaryPath,'a');
let byteOffset=(await stat(binaryPath)).size;
const keyOf = text => hash('Snowflake/arctic-m-v2.0|768|' + text);
const chunks=[];
for(const corpus of ['tools','documents']) for(const item of dataset[corpus]) {
  const text=corpus==='tools'?item.path+'\n'+item.description+'\n'+item.parameters.join(' '):item.scope+'/'+item.relative+'\n'+item.text;
  for(let offset=0;offset<text.length;offset+=2000) {
    const part=text.slice(offset,offset+2000);chunks.push({corpus,id:item.id,key:keyOf(part),text:part});
  }
}
const queries=[];
for(const corpus of ['tools','documents']) for(const row of dataset.queries[corpus])queries.push({corpus,row,key:keyOf('query: '+row.query),text:'query: '+row.query});
const unique=[...new Map([...chunks,...queries].map(x=>[x.key,x])).values()];
const missing=unique.filter(x=>!vectors.has(x.key));
const began=performance.now(),budget=Number(process.env.RETRIEVAL_PHASE_MS??180000),samples=[memory('before_load')];
let embedded=0,stoppedForMemory=false;
const checkpoint=()=>writeFile(manifestPath,JSON.stringify(cache));
try {
  for(let offset=0;offset<missing.length;offset+=8) {
    if(performance.now()-began>budget)break;
    if(freeMemory()<30){stoppedForMemory=true;break;}
    const batch=missing.slice(offset,offset+8),t=performance.now();
    const result=await backend.embed(input(batch.map(x=>x.text)));
    if(result.vectors.length!==batch.length)throw Error('Embedding count mismatch');
    for(const [i,value] of result.vectors.entries()) {
      if(value.length!==768||!value.every(Number.isFinite))throw Error('Invalid vector');
      const vector=new Float32Array(value),bytes=new Uint8Array(vector.buffer);
      await binary.write(bytes);cache.offsets[batch[i].key]=byteOffset;byteOffset+=bytes.byteLength;vectors.set(batch[i].key,vector);
    }
    cache.batches.push({count:batch.length,ms:performance.now()-t});embedded+=batch.length;
    if(offset===0)samples.push(memory('loaded'));
    if(embedded%80===0)await checkpoint();
  }
  await checkpoint();
  if(unique.some(x=>!vectors.has(x.key)) || (embedded > 0 && performance.now()-began>budget-30000)) {
    console.log(JSON.stringify({phase:'embeddings',datasetSha256:frozen.datasetSha256,total:unique.length,cached:vectors.size,embeddedThisRun:embedded,stoppedForMemory,complete:false}));
  } else {
    const dot=(a,b)=>{let sum=0;for(let i=0;i<768;i++)sum+=a[i]*b[i];return sum;};
    const resources={},corpora={};
    for(const corpus of ['tools','documents']) {
      const entries=dataset[corpus],queryRows=dataset.queries[corpus],times=[],cases=[];
      for(const row of queryRows) {
        if(freeMemory()<30)throw Error('Paused: free memory below30% during ranking; worker will stop');
        const allowed=entries.filter(item=>corpus==='documents'?item.scope===row.scope:row.source==='skill'?item.kind==='skill':item.kind==='tool'&&(!row.scope||item.path===row.scope.replace(/^tools\./,'')||item.path.startsWith(row.scope.replace(/^tools\./,'')+'.')));
        const ids=new Set(allowed.map(x=>x.id)),scopeChunks=chunks.filter(x=>x.corpus===corpus&&ids.has(x.id));
        const query=vectors.get(keyOf('query: '+row.query));
        let output;
        for(let repeat=0;repeat<10;repeat++) {
          const t=performance.now(),scores=new Map();
          for(const chunk of scopeChunks)scores.set(chunk.id,Math.max(scores.get(chunk.id)??-Infinity,dot(query,vectors.get(chunk.key))));
          output=[...scores].sort((a,b)=>b[1]-a[1]||(a[0]<b[0]?-1:1));times.push(performance.now()-t);
        }
        if(output.length!==allowed.length)throw Error('Missing document vectors');
        cases.push({session:row.session,selection:row.selection,source:row.source,gold:row.gold,scores:output});
      }
      corpora[corpus]=cases;const sorted=[...times].sort((a,b)=>a-b);
      resources[corpus]={queries:cases.length,repeats:10,rankingMedianMs:sorted[Math.floor(sorted.length*.5)],rankingP95Ms:sorted[Math.floor((sorted.length-1)*.95)],queryInferenceLatencyPending:true};
    }
    samples.push(memory('scoring_complete'));
    await writeFile(base+'arctic-scores.json',JSON.stringify({datasetSha256:frozen.datasetSha256,model:'Snowflake/snowflake-arctic-embed-m-v2.0',dimensions:768,corpora,resources,batches:cache.batches}));
    console.log(JSON.stringify({phase:'embeddings-and-ranking',datasetSha256:frozen.datasetSha256,total:unique.length,embeddedThisRun:embedded,complete:true,resources}));
  }
} finally {
  await binary.close();await backend.dispose();samples.push(memory('after_dispose'));
  await writeFile(base+'arctic-memory-'+Date.now()+'.json',JSON.stringify(samples,null,2));
}
