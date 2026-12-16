import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const migration = await readFile(new URL('../../supabase/migrations/20261210153541_secure_payment_ingestion.sql', import.meta.url), 'utf8');
const ownerA = '11111111-1111-4111-8111-111111111111';
const ownerB = '22222222-2222-4222-8222-222222222222';
const key = `v2:${'a'.repeat(64)}`;
const payload = (overrides = {}) => ({ transaction_key: key, source_id: 'reusable-android-id', package_name: 'com.phonepe.app', app_name: 'PhonePe', amount: 100, received: true, timestamp: '2026-12-10T10:00:00Z', status: 'success', ...overrides });

async function setup({ legacy = false, secure = true } = {}) {
  const db = new PGlite();
  await db.exec(`CREATE ROLE anon; CREATE ROLE authenticated;
    CREATE SCHEMA auth;
    CREATE TABLE auth.users(id uuid PRIMARY KEY, email text, email_confirmed_at timestamptz);
    INSERT INTO auth.users VALUES ('${ownerA}', 'owner-a@example.test', now()), ('${ownerB}', 'owner-b@example.test', now());
    CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    GRANT USAGE ON SCHEMA auth TO anon, authenticated;
    GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated;`);
  if (legacy) {
    await db.exec(`CREATE TABLE public.payment_events (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), transaction_key text,
      source_id text NOT NULL UNIQUE, package_name text NOT NULL, app_name text NOT NULL,
      amount numeric(12,2), received boolean NOT NULL DEFAULT false, payee_name text,
      timestamp timestamptz NOT NULL, status text, transaction_id text, reference_id text,
      upi_id text, currency text, raw_title text, raw_body text, raw_text text,
      note text, masked_account text, created_at timestamptz NOT NULL DEFAULT now());
      ALTER TABLE public.payment_events ADD CONSTRAINT payment_events_transaction_key_key UNIQUE(transaction_key);
      INSERT INTO public.payment_events(source_id,package_name,app_name,amount,timestamp)
        VALUES ('legacy','com.phonepe.app','PhonePe',100,now());
      ALTER TABLE public.payment_events ENABLE ROW LEVEL SECURITY;
      CREATE POLICY legacy_public_read ON public.payment_events FOR SELECT USING (true);
      CREATE TABLE public.notification_diagnostics(raw_body text);
      GRANT ALL ON public.notification_diagnostics TO anon, authenticated;`);
  }
  if (secure) await db.exec(migration);
  return db;
}
async function asOwner(db, owner) {
  await db.exec('RESET ROLE');
  await db.query("SELECT set_config('request.jwt.claim.sub', $1, false)", [owner || '']);
  await db.exec(`SET ROLE ${owner ? 'authenticated' : 'anon'}`);
}
const ingest = (db, value = payload()) => db.query('SELECT public.ingest_payment($1::jsonb) AS id', [JSON.stringify(value)]);

test('anonymous clients cannot read, insert, or call ingestion', async () => {
  const db = await setup();
  try {
    await asOwner(db, null);
    await assert.rejects(db.query('SELECT * FROM public.payment_events'), /permission denied/);
    await assert.rejects(ingest(db), /permission denied/);
    await assert.rejects(db.query("INSERT INTO public.payment_events(source_id,package_name,app_name,timestamp) VALUES ('x','x','x',now())"), /permission denied/);
  } finally { await db.close(); }
});

test('owners are isolated and payload owner IDs cannot redirect ingestion', async () => {
  const db = await setup();
  try {
    await asOwner(db, ownerA);
    await ingest(db, payload({ owner_id: ownerB }));
    assert.equal((await db.query('SELECT owner_id FROM public.payment_events')).rows[0].owner_id, ownerA);
    await asOwner(db, ownerB);
    assert.equal((await db.query('SELECT * FROM public.payment_events')).rows.length, 0);
    assert.equal((await db.query("UPDATE public.payment_events SET amount=999 RETURNING id")).rows.length, 0);
    await assert.rejects(db.query("INSERT INTO public.payment_events(owner_id,source_id,package_name,app_name,timestamp) VALUES ($1,'fake','x','x',now())", [ownerA]), /row-level security/);
    await ingest(db);
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 1);
    await asOwner(db, ownerA);
    await assert.rejects(db.query('UPDATE public.payment_events SET owner_id=$1', [ownerB]), /row-level security/);
  } finally { await db.close(); }
});

test('retries are idempotent, statuses advance, and reused source IDs remain valid', async () => {
  const db = await setup();
  try {
    await asOwner(db, ownerA);
    const first = await ingest(db, payload({ status: 'pending', raw_body: 'Payment processing' }));
    const next = await ingest(db, payload({ raw_body: 'Payment received' }));
    assert.equal((await db.query('SELECT raw_body FROM public.payment_events')).rows[0].raw_body, 'Payment received');
    assert.equal(first.rows[0].id, next.rows[0].id);
    await ingest(db, payload({ status: 'failed', timestamp: '2026-12-10T11:00:00Z' }));
    await ingest(db, payload({ status: 'pending', raw_body: 'Payment processing' }));
    assert.equal((await db.query('SELECT status FROM public.payment_events')).rows[0].status, 'success');
    await ingest(db, payload({ status: 'reversed' }));
    await ingest(db);
    assert.equal((await db.query('SELECT status FROM public.payment_events')).rows[0].status, 'reversed');
    await ingest(db, payload({ transaction_key: `v2:${'b'.repeat(64)}` }));
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 2);
  } finally { await db.close(); }
});

test('invalid payments are rejected without creating rows', async () => {
  const db = await setup();
  try {
    await asOwner(db, ownerA);
    for (const value of [payload({amount:null}),payload({amount:-1}),payload({amount:1.234}),payload({received:false}),payload({transaction_key:'unbounded raw notification'}),payload({status:'invented'}),payload({package_name:'unrelated.app'})]) {
      await assert.rejects(ingest(db,value), /Invalid payment payload/);
    }
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 0);
  } finally { await db.close(); }
});

test('legacy migration preserves records, hides unowned rows, locks diagnostics, and is rerunnable', async () => {
  const db = await setup({ legacy: true });
  try {
    await db.exec(migration);
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 1);
    await asOwner(db,ownerA);
    assert.equal((await db.query('SELECT * FROM public.payment_events')).rows.length, 0);
    await assert.rejects(db.query('SELECT * FROM public.notification_diagnostics'), /permission denied/);
    await asOwner(db,null);
    await assert.rejects(db.query('SELECT * FROM public.notification_diagnostics'), /permission denied/);
    await asOwner(db,ownerA);
    await ingest(db);
    await asOwner(db,ownerB);
    await ingest(db);
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 1);
    await db.exec('RESET ROLE');
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count, 3);

  } finally { await db.close(); }
});


const rollout = await readFile(new URL('../../supabase/rollout/secure_owner.sql', import.meta.url), 'utf8');

test('production cutover assigns the owner and preserves every original field in an inaccessible snapshot', async () => {
  const db = await setup({legacy:true,secure:false});
  try {
    const before = (await db.query('SELECT to_jsonb(p) AS payment FROM public.payment_events p')).rows[0].payment;
    await db.exec(rollout.replace('REPLACE_WITH_OWNER_EMAIL','owner-a@example.test'));
    const after = (await db.query("SELECT to_jsonb(p) - 'owner_id' - 'last_notification_at' AS payment, owner_id FROM public.payment_events p")).rows[0];
    assert.deepEqual(after.payment,before);
    assert.equal(after.owner_id,ownerA);
    assert.deepEqual((await db.query('SELECT to_jsonb(p) AS payment FROM payment_rollout_backups.payment_events_before_security_20261210 p')).rows[0].payment,before);
    await asOwner(db,ownerA);
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count,1);
    await assert.rejects(db.query('SELECT * FROM payment_rollout_backups.payment_events_before_security_20261210'),/permission denied/);
    await asOwner(db,ownerB);
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count,0);
  } finally { await db.close(); }
});

test('production cutover refuses to proceed without a confirmed owner', async () => {
  const db = await setup({legacy:true,secure:false});
  try {
    await assert.rejects(db.exec(rollout),/Exactly one confirmed owner/);
    await db.exec('ROLLBACK');
    assert.equal((await db.query('SELECT count(*)::int AS count FROM public.payment_events')).rows[0].count,1);
    assert.equal((await db.query("SELECT count(*)::int AS count FROM information_schema.columns WHERE table_schema='public' AND table_name='payment_events' AND column_name='owner_id'")).rows[0].count,0);
  } finally { await db.close(); }
});

test('production cutover rolls back if a trigger alters original payment data', async () => {
  const db = await setup({legacy:true,secure:false});
  try {
    await db.exec("CREATE FUNCTION public.test_mutation() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.note := 'unexpected mutation'; RETURN NEW; END $$; CREATE TRIGGER test_mutation BEFORE UPDATE ON public.payment_events FOR EACH ROW EXECUTE FUNCTION public.test_mutation();");
    await assert.rejects(db.exec(rollout.replace('REPLACE_WITH_OWNER_EMAIL','owner-a@example.test')),/Original payment data changed/);
    await db.exec('ROLLBACK');
    assert.equal((await db.query('SELECT note FROM public.payment_events')).rows[0].note,null);
    assert.equal((await db.query("SELECT count(*)::int AS count FROM information_schema.columns WHERE table_schema='public' AND table_name='payment_events' AND column_name='owner_id'")).rows[0].count,0);
  } finally { await db.close(); }
});
