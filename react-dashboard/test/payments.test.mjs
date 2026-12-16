import test from 'node:test';
import assert from 'node:assert/strict';
import { createClient } from '@supabase/supabase-js';
import { paymentDateKey, paymentDateRange, queryPayments } from '../src/payments.js';

function fixture(data = [], count = 973, status = 200) {
  const requests = [];
  const client = createClient('https://payments.example.test', 'test-public-key', {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { fetch: async (url, options) => {
      const params = new URL(url).searchParams;
      requests.push({ params, options });
      const offset = Number(params.get('offset'));
      return new Response(JSON.stringify(data), {
        status, headers: { 'Content-Type': 'application/json', 'Content-Range': `${offset}-${offset + data.length - 1}/${count}` },
      });
    } },
  });
  return { client, requests };
}

test('business dates change at midnight IST regardless of browser time zone', () => {
  assert.equal(paymentDateKey('2026-12-10T18:29:59.999Z'), '2026-12-10');
  assert.equal(paymentDateKey('2026-12-10T18:30:00.000Z'), '2026-12-11');
  assert.deepEqual(paymentDateRange('2026-12-10'), {
    start: '2026-12-09T18:30:00.000Z', end: '2026-12-10T18:30:00.000Z',
  });
  assert.equal(paymentDateRange('2027-01-01').start, '2026-12-31T18:30:00.000Z');
});

test('today queries successful receipts with inclusive start and exclusive next midnight', async () => {
  const { client, requests } = fixture([{ id: 'receipt' }], 7);
  const result = await queryPayments(client, { date: '2026-12-10' });
  assert.equal(result.count, 7);
  assert.deepEqual(result.data, [{ id: 'receipt' }]);
  const { params, options } = requests[0];
  assert.equal(params.get('received'), 'eq.true');
  assert.equal(params.get('status'), 'eq.success');
  assert.equal(params.get('superseded_by'), 'is.null');
  assert.deepEqual(params.getAll('timestamp'), ['gte.2026-12-09T18:30:00.000Z', 'lt.2026-12-10T18:30:00.000Z']);
  assert.equal(params.get('order'), 'timestamp.desc,id.desc');
  assert.equal(options.headers.get('Prefer'), 'count=exact');
});

test('all dates pages through all 973 records with no 500-row ceiling', async () => {
  const { client, requests } = fixture();
  for (let page = 0; page < 20; page++) {
    assert.equal((await queryPayments(client, { page })).count, 973);
  }
  assert.deepEqual(requests.map(({ params }) => Number(params.get('offset'))), Array.from({ length: 20 }, (_, i) => i * 50));
  for (const { params } of requests) {
    assert.equal(params.get('limit'), '50');
    assert.equal(params.has('timestamp'), false);
  }
});

test('app and search filters are sent to the server on every page', async () => {
  const { client, requests } = fixture();
  await queryPayments(client, { page: 3, pageSize: 25, app: 'PhonePe', search: 'older receipt' });
  const { params } = requests[0];
  assert.equal(params.get('app_name'), 'eq.PhonePe');
  assert.equal(params.get('offset'), '75');
  assert.equal(params.get('limit'), '25');
  assert.match(params.get('or'), /raw_title\.ilike\."%older receipt%"/);
  assert.match(params.get('or'), /payee_name\.ilike\."%older receipt%"/);
});

test('search punctuation is quoted and LIKE wildcards are escaped', async () => {
  const { client, requests } = fixture();
  await queryPayments(client, { search: '50%_"x",(test)\\' });
  const or = requests[0].params.get('or');
  const pattern = '"%50\\\\%\\\\_\\"x\\",(test)\\\\\\\\%"';
  assert.ok(or.startsWith(`(app_name.ilike.${pattern},`));
});

test('blank search and all apps do not add restrictive filters', async () => {
  const { client, requests } = fixture([], 0);
  const result = await queryPayments(client, { search: '  ' });
  assert.equal(result.count, 0);
  assert.equal(result.error, null);
  assert.equal(requests[0].params.has('or'), false);
  assert.equal(requests[0].params.has('app_name'), false);
});

test('database errors remain available to the UI instead of becoming empty results', async () => {
  const { client } = fixture({ message: 'Access denied', code: '42501' }, 0, 403);
  const result = await queryPayments(client);
  assert.equal(result.error.code, '42501');
  assert.equal(result.data, null);
});
