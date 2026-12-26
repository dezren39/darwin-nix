// SPDX-License-Identifier: MIT OR Apache-2.0
// Uncached query inference: ten repeats, resumable in bounded one-worker phases.
import { readFile, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';
const base='.retrieval-rerun/';
if(process.env.RETRIEVAL_ARCTIC_APPROVED!=='1')throw Error('Explicit memory clearance required');
const raw=await readFile(base+'dataset.json','utf8'),dataset=JSON.parse(raw),freeze=JSON.parse(await readFile(base+'freeze-summary.json','utf8'));
if(createHash('sha256').update(raw).digest('hex')!==freeze.datasetSha256)throw Error('Evidence fingerprint mismatch');
const scored=JSON.parse(await readFile(base+'arctic-scores.json','utf8'));
if(scored.datasetSha256!==freeze.datasetSha256)throw Error('Ranking fingerprint mismatch');
const {createNativeProcessEmbedder}=await import(pathToFileURL(process.env.ARCTIC_PROCESS_SOURCE).href);
const backend=createNativeProcessEmbedder();
const payload=text=>({backend:{kind:'native-onnx',snapshotDir:process.env.LOCAL_EMBED_SNAPSHOT,maxTokens:8192},inputs:[text],nativeDimensions:768});
const free=()=>{const text=execFileSync('/usr/bin/memory_pressure',['-Q'],{encoding:'utf8'}),match=text.match(/System-wide memory free percentage:\s*(\d+)%/);if(!match)throw Error('Memory pressure reading unavailable');return Number(match[1]);};
let receipt;try{receipt=JSON.parse(await readFile(base+'arctic-query-latency.json','utf8'));}catch(error){if(error.code!=='ENOENT')throw error;receipt={datasetSha256:freeze.datasetSha256,times:{},starts:[]};}
if(receipt.datasetSha256!==freeze.datasetSha256)throw Error('Latency evidence mismatch');
const rows=Object.entries(dataset.queries).flatMap(([corpus,rows])=>rows.map(row=>({corpus,row})));
const began=performance.now(),budget=Number(process.env.RETRIEVAL_PHASE_MS??180000);
let done=0,stoppedForMemory=false;
try{
  if(free()<30)throw Error('Machine free memory below30%; model not started');
  const t=performance.now();await backend.embed(payload('query: '+rows[0].row.query));receipt.starts.push({coldStartMs:performance.now()-t});
  outer:for(let repeat=0;repeat<10;repeat++)for(const {row}of rows){
    const values=receipt.times[row.selection]??=[];
    if(values.length>repeat)continue;
    if(performance.now()-began>budget)break outer;
    if(free()<30){stoppedForMemory=true;break outer;}
    const start=performance.now();const result=await backend.embed(payload('query: '+row.query));
    if(result.vectors.length!==1||result.vectors[0].length!==768)throw Error('Invalid latency-oracle result');
    values.push(performance.now()-start);done++;
    if(done%20===0)await writeFile(base+'arctic-query-latency.json',JSON.stringify(receipt));
  }
  await writeFile(base+'arctic-query-latency.json',JSON.stringify(receipt));
  const complete=rows.every(({row})=>(receipt.times[row.selection]?.length??0)===10);
  if(complete){
    const quantile=(values,p)=>[...values].sort((a,b)=>a-b)[Math.floor((values.length-1)*p)];
    for(const corpus of ['tools','documents']){
      const times=dataset.queries[corpus].flatMap(row=>receipt.times[row.selection]);
      Object.assign(scored.resources[corpus],{uncachedQueryMedianMs:quantile(times,.5),uncachedQueryP95Ms:quantile(times,.95),uncachedQueryRepeats:10,queryInferenceLatencyPending:false});
    }
    await writeFile(base+'arctic-scores.json',JSON.stringify(scored));
  }
  console.log(JSON.stringify({phase:'uncached-query-latency',complete,requestsThisRun:done,totalRequests:Object.values(receipt.times).reduce((sum,x)=>sum+x.length,0),targetRequests:rows.length*10,stoppedForMemory,resources:complete?scored.resources:undefined}));
}finally{await backend.dispose();}
