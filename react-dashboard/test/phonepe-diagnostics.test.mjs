import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { PGlite } from '@electric-sql/pglite';

const sql = await readFile(new URL('../../supabase/migrations/20261213081510_phonepe_notification_diagnostics.sql', import.meta.url), 'utf8');
const ownerA = '11111111-1111-4111-8111-111111111111';
const ownerB = '22222222-2222-4222-8222-222222222222';

test('diagnostics isolate owners and retries without modifying payments', async () => {
  const db = new PGlite();
  try {
    await db.exec(`CREATE ROLE anon; CREATE ROLE authenticated; CREATE SCHEMA auth;
      CREATE TABLE auth.users(id uuid PRIMARY KEY);
      INSERT INTO auth.users VALUES ('${ownerA}'), ('${ownerB}');
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
        SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
      GRANT USAGE ON SCHEMA auth TO anon, authenticated;
      GRANT EXECUTE ON FUNCTION auth.uid() TO anon, authenticated;
      CREATE TABLE public.payment_events(id int PRIMARY KEY, amount int);
      INSERT INTO public.payment_events VALUES(1,360);`);
    await db.exec(sql);
    const asOwner = async (owner) => {
      await db.exec('RESET ROLE');
      await db.query("SELECT set_config('request.jwt.claim.sub', $1, false)", [owner || '']);
      await db.exec(`SET ROLE ${owner ? 'authenticated' : 'anon'}`);
    };
    const insert = (id, owner = ownerA, pkg = 'com.phonepe.app') => db.query(`
      INSERT INTO public.phonepe_notification_diagnostics
        (owner_id,id,captured_at,package_name,source_id,transaction_key,parse_outcome,metadata)
      VALUES($1,$2,now(),$3,'same-notification','same-payment','accepted','{"extras":{"providerId":"123"}}')
      ON CONFLICT(owner_id,id) DO NOTHING`, [owner,id,pkg]);
    await asOwner(null);
    await assert.rejects(db.query('SELECT * FROM public.phonepe_notification_diagnostics'), /permission denied/);
    await assert.rejects(insert('anonymous'), /permission denied/);
    await asOwner(ownerA);
    await insert('delivery-one');
    await insert('delivery-one'); // Lost-response retry must not add a delivery.
    await insert('delivery-two'); // Repeated notification must remain inspectable.
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.phonepe_notification_diagnostics')).rows[0].n, 2);
    await assert.rejects(insert('foreign-owner', ownerB), /row-level security/);
    await assert.rejects(insert('other-app', ownerA, 'com.whatsapp'), /check constraint/);
    await assert.rejects(db.query('UPDATE public.phonepe_notification_diagnostics SET metadata=\'{}\''), /permission denied/);
    await assert.rejects(db.query('DELETE FROM public.phonepe_notification_diagnostics'), /permission denied/);
    await asOwner(ownerB);
    assert.equal((await db.query('SELECT * FROM public.phonepe_notification_diagnostics')).rows.length, 0);
    await insert('delivery-one', ownerB);
    assert.equal((await db.query('SELECT * FROM public.phonepe_notification_diagnostics')).rows.length, 1);
    await db.exec('RESET ROLE');
    assert.deepEqual((await db.query('SELECT * FROM public.payment_events')).rows, [{id:1,amount:360}]);
  } finally {
    await db.close();
  }
});
