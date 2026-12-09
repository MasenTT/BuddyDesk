'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const {entries,matches,makeStore,roleKey,stateOf}=require('./roles.js');

function memory(){
  const data=new Map();
  return {getItem:key=>data.get(key),setItem:(key,value)=>data.set(key,value)};
}
const sample=(id,groupKey,group)=>({id,groupKey,group,phase:'completed'});
test('ships four categories with 36 selectable roles and eight valid sprite sheets each',()=>{
  assert.equal(entries.length,144);
  assert.equal(new Set(entries.map(x=>x.id)).size,144);
  for(const category of ['动物','水果','食物','人物'])assert.equal(matches('',category).length,36);
  for(const e of entries){
    assert.deepEqual(Object.keys(e.clips).sort(),['completed','completed-unread','failed','planning','running','stopped','unknown','waiting']);
    for(const [state,[hold,durations]] of Object.entries(e.clips)){
      const png=fs.readFileSync(path.join(__dirname,'assets','roles',e.id,state+'.png'));
      assert.equal(png.subarray(0,8).toString('hex'),'89504e470d0a1a0a');
      assert.equal(png.readUInt32BE(16),44*durations.length);
      assert.equal(png.readUInt32BE(20),38);
      assert.ok(hold>=0&&hold<durations.length);
    }
  }
});
test('native group identity—not the display name—links roles, with moves taking destination assignment',()=>{
  const state=makeStore(memory());
  const a=sample('1','group:a','同名'),b=sample('2','group:a','已改名'),c=sample('2','group:b','同名');
  state.prepare('A',[a,c]);state.prepare('B',[b]);
  const first=state.selected('A',a), second=state.selected('A',c);
  assert.equal(state.selected('B',b),first);
  assert.notEqual(first,second);
  assert.ok(state.set('A',a,'cat'));
  assert.equal(state.selected('B',b),'cat');
  assert.equal(state.selected('A',{...a,groupKey:'group:b'}),second);
});
test('unknown membership cannot be selected; separate ungrouped profiles and demo isolation',()=>{
  const state=makeStore(memory());const a=sample('1');
  assert.equal(roleKey('A',{...a,group:'未知分组'}),null);
  assert.equal(roleKey('A',{...a,groupVerified:false}),null);
  assert.equal(roleKey('A',{...a,groupKey:'label:unknown'}),null);
  assert.notEqual(roleKey('A',a),roleKey('B',a));
  assert.notEqual(roleKey('demo-a',sample('1','space:s')),roleKey('A',sample('1','space:s')));
  assert.equal(state.set('A',{...a,group:'未验证'},'cat'),false);
  assert.equal(state.set('A',a,'does-not-exist'),false);
});
test('persisted assignments stay stable and only reuse the least-used roles after exhaustion',()=>{
  const data=memory(),store=makeStore(data);
  const rows=Array.from({length:144},(_,i)=>sample('t-'+i));
  store.prepare('A',rows);
  const ids=rows.map(row=>store.selected('A',row));
  assert.equal(new Set(ids).size,144);
  const extra=[sample('extra1'),sample('extra2')];
  store.prepare('A',extra);
  assert.notEqual(store.selected('A',extra[0]),store.selected('A',extra[1]));
  const reloaded=makeStore(data);reloaded.prepare('A',rows.slice().reverse());
  assert.deepEqual(rows.map(row=>reloaded.selected('A',row)),ids);
});
test('search resolves alternate real name; unread variant only applies to completed work',()=>{
  assert.equal(matches(' 周杰伦 ','人物')[0].id,'hero-ticket');
  assert.equal(matches('周杰伦','动物').length,0);
  assert.equal(stateOf({phase:'completed',unread:true}),'completed-unread');
  assert.equal(stateOf({phase:'running',unread:true}),'running');
  assert.equal(stateOf({phase:'future',unread:true}),'unknown');
});
