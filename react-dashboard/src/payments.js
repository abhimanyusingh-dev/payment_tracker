export const PAYMENT_TIME_ZONE = 'Asia/Kolkata';
export const PAYMENT_APPS = ['Google Pay', 'Google Pay Business', 'Paytm Business', 'PhonePe'];

export function paymentDateKey(value = new Date()) {
  const parts = new Intl.DateTimeFormat('en-GB', {
    timeZone: PAYMENT_TIME_ZONE, year: 'numeric', month: '2-digit', day: '2-digit',
  }).formatToParts(new Date(value));
  const part = (type) => parts.find((item) => item.type === type).value;
  return `${part('year')}-${part('month')}-${part('day')}`;
}

export function paymentDateRange(date) {
  // Business dates use IST even when the browser is in another time zone.
  const start = new Date(`${date}T00:00:00+05:30`);
  return { start: start.toISOString(), end: new Date(start.getTime() + 86400000).toISOString() };
}

const SEARCH_FIELDS = [
  'app_name', 'package_name', 'transaction_key', 'raw_title', 'raw_body', 'raw_text',
  'payee_name', 'transaction_id', 'reference_id', 'upi_id', 'note',
];

export function queryPayments(client, { page = 0, pageSize = 50, date = '', app = 'all', search = '', signal } = {}) {
  let query = client.from('payment_events').select('*', { count: 'exact' })
    .eq('received', true).eq('status', 'success').is('superseded_by', null);

  if (date) {
    const { start, end } = paymentDateRange(date);
    query = query.gte('timestamp', start).lt('timestamp', end);
  }
  if (app !== 'all') query = query.eq('app_name', app);
  const term = search.trim();
  if (term) {
    // Escape LIKE wildcards, then quote the value for PostgREST's filter grammar.
    const pattern = `%${term.replace(/[\\%_]/g, '\\$&')}%`;
    const quoted = `"${pattern.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`;
    query = query.or(SEARCH_FIELDS.map((field) => `${field}.ilike.${quoted}`).join(','));
  }

  query = query.order('timestamp', { ascending: false }).order('id', { ascending: false })
    .range(page * pageSize, (page + 1) * pageSize - 1);
  return signal ? query.abortSignal(signal) : query;
}
