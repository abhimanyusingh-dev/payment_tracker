import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';
const original = await readFile(new URL('../../supabase/migrations/20261210153541_secure_payment_ingestion.sql',import.meta.url),'utf8');
const migration = await readFile(new URL('../../supabase/migrations/20261215143949_payment_capture_reliability.sql',import.meta.url),'utf8');
const a='11111111-1111-4111-8111-111111111111', b='22222222-2222-4222-8222-222222222222';
const keys=['a','b','c'].map(x=>`v2:${x.repeat(64)}`);
const payload=(key,status='success')=>({transaction_key:key,source_id:'notification',package_name:'com.phonepe.app',app_name:'PhonePe',amount:310,received:true,timestamp:'2026-12-15T13:43:52.490Z',status});
async function role(db,owner) {
  await db.exec('RESET ROLE');
  await db.query("select set_config('request.jwt.claim.sub',$1,false)",[owner||'']);
  await db.exec(`SET ROLE ${owner?'authenticated':'anon'}`);
}
const ingest=(db,key,status)=>db.query('select public.ingest_payment($1::jsonb) as id',[JSON.stringify(payload(key,status))]);

test('aliases reconcile old/new keys without deleting payments or crossing owners',async()=>{
 const db=new PGlite();
 try {
  await db.exec(`create role anon; create role authenticated; create schema auth;
   create table auth.users(id uuid primary key); insert into auth.users values('${a}'),('${b}');
   create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
   grant usage on schema auth to anon,authenticated; grant execute on function auth.uid() to anon,authenticated;`);
  await db.exec(original);
  await role(db,a);
  const canonical=(await ingest(db,keys[0])).rows[0].id;
  const duplicate=(await ingest(db,keys[1])).rows[0].id;
  await db.exec('RESET ROLE');
  await db.exec(migration);
  await db.query('insert into public.payment_key_aliases(owner_id,alias_key,canonical_key) values($1,$2,$4),($1,$3,$4)',[a,keys[1],keys[2],keys[0]]);
  await db.query('update public.payment_events set superseded_by=$1 where id=$2',[canonical,duplicate]);
  await role(db,null);
  await assert.rejects(db.query('select * from public.payment_key_aliases'),/permission denied/);
  await assert.rejects(db.query('select * from public.payment_notification_diagnostics'),/permission denied/);
  await role(db,a);
  for(const key of keys) assert.equal((await ingest(db,key)).rows[0].id,canonical);
  await ingest(db,keys[2],'pending');
  assert.equal((await db.query('select status from public.payment_events where id=$1',[canonical])).rows[0].status,'success');
  await ingest(db,keys[2],'reversed');
  await ingest(db,keys[1]);
  assert.equal((await db.query('select status from public.payment_events where id=$1',[canonical])).rows[0].status,'reversed');
  assert.equal((await db.query('select count(*)::int n from public.payment_events')).rows[0].n,1);
  await db.exec('RESET ROLE');
  assert.equal((await db.query('select count(*)::int n from public.payment_events')).rows[0].n,2);
  await role(db,a);
  assert.equal((await db.query('select count(*)::int n from public.payment_events where superseded_by is null')).rows[0].n,1);
  await assert.rejects(db.query('update public.payment_events set superseded_by=null'),/permission denied/);
  await assert.rejects(db.query('delete from public.payment_key_aliases'),/permission denied/);
  await assert.rejects(db.query('insert into public.payment_key_aliases(owner_id,alias_key,canonical_key) values($1,$2,$3)',[a,keys[0],keys[1]]),/permission denied/);
  await assert.rejects(db.query('select public.ingest_payment($1::jsonb)',[JSON.stringify({...payload(keys[2]),amount:999})]),/Alias payment mismatch/);
  const diagnostic=(id,owner=a,pkg='com.google.android.apps.nbu.paisa.merchant')=>db.query(`insert into public.payment_notification_diagnostics(owner_id,id,captured_at,package_name,parse_outcome,metadata)
   values($1,$2,now(),$3,'rejected','{"parser":{"reasons":["no incoming signal"]}}') on conflict(owner_id,id) do nothing`,[owner,id,pkg]);
  await diagnostic('callback-a'); await diagnostic('callback-a'); await diagnostic('callback-b');
  assert.equal((await db.query('select count(*)::int n from public.payment_notification_diagnostics')).rows[0].n,2);
  await assert.rejects(diagnostic('foreign',b),/row-level security/);
  await assert.rejects(diagnostic('unrelated',a,'com.whatsapp'),/check constraint/);
  await role(db,b);
  assert.equal((await db.query('select * from public.payment_key_aliases')).rows.length,0);
  assert.equal((await db.query('select * from public.payment_notification_diagnostics')).rows.length,0);
  assert.notEqual((await ingest(db,keys[2])).rows[0].id,canonical);
 } finally {await db.close();}
});
