'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { createRouter, TRANSPORT } = require('./route.cjs');
const root = 'C:\\Users\\Demo\\WorkBuddy';
const other = 'C:\\Users\\Demo\\WorkBuddy-B';
const uuid = '12345678-1234-4321-8534-123456789abc';
const different = '12345678-1234-4321-8534-123456789abd';
const request = { sourceRoot: root, sessionId: uuid };
const identity = {root, pid:100, processBornMs:1750000000000, endpointId:'demo-owner:100', transport:TRANSPORT,
  sameUser:true, verifiedImage:true, ownsExactRoot:true, exclusiveEndpoint:true};
function accepted({ target, sessionId, nonce }) {
  return { opened:true, sourceRoot:target.root, pid:target.pid,
    processBornMs:target.processBornMs, endpointId:target.endpointId, sessionId, nonce };
}
function mock({ evidence = {}, mutate, probe, openExact } = {}) {
  const calls = [];
  const adapter = {
    transport:TRANSPORT,
    async probe(args) {
      calls.push(['probe',args]);
      return probe ? probe(args) : {activeSession:true, sourceRoot:root, sessionId:uuid, instances:[identity], ...evidence};
    },
    async openExact(args) {
      calls.push(['openExact',args]);
      return openExact ? openExact(args) : {...accepted(args),...mutate};
    }
  };
  return { router:createRouter({ platform:'win32', adapter, timeoutMs:30 }), calls, adapter };
}

test('default Windows production gate is closed; Linux/macOS cannot accidentally dispatch',async()=>{
  const { adapter,calls } = mock();
  const windows = createRouter({platform:'win32'});
  assert.equal(windows.capability().available,false);
  assert.equal((await windows.open(request)).code,'UNAVAILABLE');
  assert.equal((await createRouter({platform:'darwin',adapter}).open(request)).code,'NOT_WINDOWS');
  assert.equal((await createRouter({platform:'win32',adapter:{...adapter,transport:'global-url'}}).open(request)).code,'UNAVAILABLE');
  assert.equal(calls.length,0);
});
test('unique authenticated owner with exact acknowledged session succeeds silently',async()=>{
  const {router,calls}=mock();
  assert.deepEqual(router.capability(),{available:true});
  assert.deepEqual(await router.open({sourceRoot:'c:/Users/Demo/WorkBuddy/',sessionId:uuid.toUpperCase()}),{ok:true,code:'OPENED'});
  const [probe,open]=calls;
  assert.equal(probe[1].sourceRoot,root);
  assert.equal(open[1].target.pid,100);
  assert.equal(open[1].target.root,root);
  assert.equal(open[1].sessionId,uuid);
  assert.ok(open[1].nonce);
});
test('invalid and injection-shaped inputs are rejected before touching an adapter',async()=>{
  const {router,calls}=mock();
  for (const sourceRoot of ['relative','.','C:', 'C:\\', 'C:\\a\\..\\b','\\\\srv\\shared','\\\\.\\pipe\\abc','\\\\?\\C:\\Demo','C:\\a:s','C:\\Demo\\nul','C:\\Demo\\Trailing.','C:\\Demo\\A\nB']) {
    assert.equal((await router.open({...request,sourceRoot})).code,'INVALID_TARGET',sourceRoot);
  }
  for(const sessionId of ['sample-1',uuid+'?a=b',uuid+'+file',uuid+';exit','https://example.invalid/'+uuid,null]) {
    assert.equal((await router.open({...request,sessionId})).code,'INVALID_TARGET');
  }
  for (const payload of [null, 42, 'bad', []]) assert.equal((await router.open(payload)).code,'INVALID_TARGET');
  assert.equal(calls.length,0);
});
test('deleted, wrong instance, stale or ambiguous ownership cannot dispatch',async()=>{
  for (const evidence of [
    {activeSession:false},
    {sessionId:different},
    {sourceRoot:other},
    {sourceRoot:root.toLowerCase()},
    {instances:[]},
    {instances:[identity,{...identity,pid:200}]},
    {instances:[{...identity,root:other}]},
    {instances:[{...identity,exclusiveEndpoint:false}]},
    {instances:[{...identity,pid:0}]},
    {instances:[{...identity,processBornMs:0}]},
    {instances:[{...identity,sameUser:false}]},
    {instances:[{...identity,verifiedImage:false}]},
    {instances:[{...identity,ownsExactRoot:false}]},
    {instances:[{...identity,transport:'global-url'}]}
  ]) {
    const {router,calls}=mock({evidence});
    const result=await router.open(request);
    assert.ok(['SESSION_UNVERIFIED','INSTANCE_UNVERIFIED'].includes(result.code));
    assert.deepEqual(calls.map(x=>x[0]),['probe']);
  }
});
test('wrong acknowledgment, ignored opens, and recycled process identities never report success',async()=>{
  for(const mutate of [{opened:false},{sessionId:different},{sourceRoot:other},{pid:101},{processBornMs:1750000000001},{endpointId:'different'},{nonce:'replayed'}]){
    const {router,calls}=mock({mutate});
    assert.equal((await router.open(request)).code,'NOT_CONFIRMED');
    assert.deepEqual(calls.map(x=>x[0]),['probe','openExact']);
  }
});
test('timed-out probe cannot dispatch even when it finishes late',async()=>{
  let release;
  const held = new Promise(resolve=>{release=resolve;});
  const {router,calls}=mock({probe:()=>held});
  assert.equal((await router.open(request)).code,'TIMEOUT');
  assert.equal((await router.open(request)).code,'BUSY');
  release({activeSession:true,sourceRoot:root,sessionId:uuid,instances:[identity]});
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(calls.map(x=>x[0]),['probe']);
});
test('timed-out dispatch receives AbortSignal; a second request cannot retry while first unresolved',async()=>{
  let release;
  const held=new Promise(resolve=>{release=resolve;});
  const {router,calls}=mock({openExact:()=>held});
  assert.equal((await router.open(request)).code,'TIMEOUT');
  assert.equal(calls[1][1].signal.aborted,true);
  assert.equal((await router.open(request)).code,'BUSY');
  release(accepted(calls[1][1]));
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(calls.map(x=>x[0]),['probe','openExact']);
});
