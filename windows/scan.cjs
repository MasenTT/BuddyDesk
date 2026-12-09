'use strict';
const {parentPort,workerData}=require('node:worker_threads');
const scan=require('./core.cjs').createScanner();
const persistent=typeof workerData==='object'&&workerData?.persistent===true;
const root=persistent?workerData.root:workerData;
const run=async()=>{try{return {rows:await scan(root)};}catch(e){return {error:['SCHEMA','SOURCE_BUSY_OR_LARGE'].includes(e.message)?e.message:'READ'};}};
if(persistent){
  let queue=Promise.resolve();
  parentPort.on('message',msg=>{
    if(!msg||!['string','number'].includes(typeof msg.id))return;
    queue=queue.then(async()=>parentPort.postMessage({id:msg.id,...(await run())}));
  });
  parentPort.postMessage({ready:true});
}else run().then(result=>parentPort.postMessage(result));
