import { useEffect, useMemo, useState } from 'react';
import { isSupabaseConfigured, supabase } from './supabase';
import { PAYMENT_APPS, PAYMENT_TIME_ZONE, paymentDateKey, queryPayments } from './payments';

const formatMoney = (value, currency = '₹') => {
  const amount = Number(value || 0);
  const currencyCode = currency === '₹' ? 'INR' : currency || 'INR';

  return new Intl.NumberFormat('en-IN', {
    style: 'currency',
    currency: currencyCode,
    maximumFractionDigits: amount % 1 === 0 ? 0 : 2,
  }).format(amount);
};

const formatTimestamp = (value) => {
  if (!value) {
    return 'Unknown time';
  }

  const date = new Date(value);
  return new Intl.DateTimeFormat('en-IN', {
    timeZone: PAYMENT_TIME_ZONE,
    dateStyle: 'medium',
    timeStyle: 'short',
  }).format(date);
};

const formatDayLabel = (value) => {
  if (!value) {
    return 'Unknown day';
  }

  const date = new Date(`${value}T00:00:00+05:30`);
  return new Intl.DateTimeFormat('en-IN', {
    timeZone: PAYMENT_TIME_ZONE,
    weekday: 'long',
    day: 'numeric',
    month: 'long',
    year: 'numeric',
  }).format(date);
};

const normalizePayment = (row) => ({
  id: row.id,
  transactionKey: row.transaction_key || '',
  sourceId: row.source_id,
  packageName: row.package_name,
  appName: row.app_name,
  amount: Number(row.amount || 0),
  received: Boolean(row.received),
  payeeName: row.payee_name || '',
  timestamp: row.timestamp,
  status: row.status || 'unknown',
  transactionId: row.transaction_id || '',
  referenceId: row.reference_id || '',
  upiId: row.upi_id || '',
  currency: row.currency || '₹',
  title: row.raw_title || '',
  description: row.raw_body || row.raw_text || '',
  rawTitle: row.raw_title || '',
  rawBody: row.raw_body || '',
  rawText: row.raw_text || '',
  note: row.note || '',
  maskedAccount: row.masked_account || '',
});

function StatCard({ label, value, hint, tone = 'default' }) {
  return (
    <div className={`stat-card stat-card--${tone}`}>
      <span>{label}</span>
      <strong>{value}</strong>
      <p>{hint}</p>
    </div>
  );
}

function PaymentCard({ payment }) {
  return (
    <article className="payment-card received">
      <div className="payment-card__top">
        <div>
          <div className="payment-card__app">{payment.appName}</div>
          <div className="payment-card__meta">Credited · {payment.status}</div>
        </div>
        <div className="payment-card__amount">
          {formatMoney(payment.amount, payment.currency)}
        </div>
      </div>

      <div className="payment-card__grid">
        <div>
          <span>Title</span>
          <strong>{payment.title || 'Not captured'}</strong>
        </div>
        <div>
          <span>Description</span>
          <strong>{payment.description || 'Not captured'}</strong>
        </div>
        <div>
          <span>Payee</span>
          <strong>{payment.payeeName || 'Not captured'}</strong>
        </div>
        <div>
          <span>Timestamp</span>
          <strong>{formatTimestamp(payment.timestamp)}</strong>
        </div>
{/*         <div> */}
{/*           <span>Transaction</span> */}
{/*           <strong>{payment.transactionId || payment.referenceId || 'Not captured'}</strong> */}
{/*         </div> */}
{/*         <div> */}
{/*           <span>Transaction key</span> */}
{/*           <strong>{payment.transactionKey || 'Not captured'}</strong> */}
{/*         </div> */}
{/*         <div> */}
{/*           <span>Source</span> */}
{/*           <strong>{payment.packageName}</strong> */}
{/*         </div> */}
      </div>

      {(payment.note || payment.maskedAccount) && (
        <div className="payment-card__footer">
          {payment.note && <p>{payment.note}</p>}
          {payment.maskedAccount && <p>{payment.maskedAccount}</p>}
        </div>
      )}
    </article>
  );
}

function Pagination({ page, pageSize, count, busy, onPageChange, onPageSizeChange, position }) {
  const pages = Math.max(1, Math.ceil(count / pageSize));
  return (
    <nav className="pagination" aria-label={`Payment pagination ${position}`}>
      <label>
        Payments per page
        <select value={pageSize} onChange={(event) => onPageSizeChange(Number(event.target.value))}>
          {[25, 50, 100].map((size) => <option key={size} value={size}>{size}</option>)}
        </select>
      </label>
      <p role="status" aria-live="polite">
        {busy ? 'Loading payments...' : `${count ? page * pageSize + 1 : 0}–${Math.min((page + 1) * pageSize, count)} of ${count} payments · Page ${page + 1} of ${pages}`}
      </p>
      <div className="pagination__buttons">
        <button type="button" disabled={busy || page === 0} onClick={() => onPageChange(0)}>First</button>
        <button type="button" disabled={busy || page === 0} onClick={() => onPageChange(page - 1)}>Previous</button>
        <button type="button" disabled={busy || page >= pages - 1} onClick={() => onPageChange(page + 1)}>Next</button>
        <button type="button" disabled={busy || page >= pages - 1} onClick={() => onPageChange(pages - 1)}>Last</button>
      </div>
    </nav>
  );
}

export default function App() {
  const [rows, setRows] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [search, setSearch] = useState('');
  const [appFilter, setAppFilter] = useState('all');
  const [dateFilter, setDateFilter] = useState('today');
  const [today, setToday] = useState(() => paymentDateKey());
  const [page, setPage] = useState(0);
  const [pageSize, setPageSize] = useState(50);
  const [count, setCount] = useState(0);
  const [refreshVersion, setRefreshVersion] = useState(0);
  const selectedDate = dateFilter === 'today' ? today : dateFilter;

  useEffect(() => {
    const timer = setInterval(() => {
      const currentDay = paymentDateKey();
      if (currentDay !== today) {
        setToday(currentDay);
        if (dateFilter === 'today') setPage(0);
      }
    }, 30000);
    return () => clearInterval(timer);
  }, [today, dateFilter]);

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setError('');
    setRows([]);
    setCount(0);
    const load = async () => {
      try {
        if (!isSupabaseConfigured) throw new Error('Missing VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY.');
        const { data, count: total, error: queryError } = await queryPayments(supabase, {
          page, pageSize, date: selectedDate, app: appFilter, search, signal: controller.signal,
        });
        if (controller.signal.aborted) return;
        if (queryError) throw queryError;
        const lastPage = Math.max(0, Math.ceil((total || 0) / pageSize) - 1);
        if (page > lastPage) {
          setPage(lastPage);
          return;
        }
        setRows((data || []).map(normalizePayment));
        setCount(total || 0);
      } catch (queryError) {
        if (!controller.signal.aborted) setError(queryError.message || 'Unable to load payments. Please refresh.');
      } finally {
        if (!controller.signal.aborted) setLoading(false);
      }
    };
    load();
    return () => controller.abort();
  }, [page, pageSize, selectedDate, appFilter, search, refreshVersion]);

  const changeDate = (date) => { setDateFilter(date); setPage(0); };
  const appOptions = Array.from(new Set([...PAYMENT_APPS, ...rows.map((row) => row.appName), appFilter]))
    .filter((app) => app && app !== 'all').sort();
  const paginationProps = {
    page, pageSize, count, busy: loading || Boolean(error), onPageChange: setPage,
    onPageSizeChange: (size) => { setPageSize(size); setPage(0); },
  };

  const dayGroups = useMemo(() => {
    const grouped = new Map();

    for (const row of rows) {
      const key = paymentDateKey(row.timestamp) || 'unknown';
      if (!grouped.has(key)) {
        grouped.set(key, []);
      }
      grouped.get(key).push(row);
    }

    return Array.from(grouped.entries()).map(([dateKey, groupRows]) => ({
      dateKey,
      label: dateKey === 'unknown' ? 'Unknown day' : formatDayLabel(dateKey),
      rows: groupRows,
      total: groupRows.reduce((sum, row) => sum + row.amount, 0),
      latest: groupRows[0]?.timestamp || '',
    }));
  }, [rows]);

  const totals = useMemo(() => {
    return rows.reduce(
      (acc, row) => {
        acc.count += 1;
        acc.credited += row.amount;
        acc.apps.add(row.appName);
        acc.latest = acc.latest || row.timestamp;
        return acc;
      },
      {
        count: 0,
        credited: 0,
        apps: new Set(),
        latest: '',
      },
    );
  }, [rows]);

  return (
    <main className="shell">
      <section className="hero">
        <div>
          <p className="eyebrow">SINGH CABLE NETWORK</p>
          <h1>Payment Tracker</h1>
          <p className="hero__copy">
            A dashboard displaying payment information from PhonePe, Google Pay, Google Pay
            Business, and Paytm payments.
          </p>
          {!isSupabaseConfigured && (
            <p className="hero__copy hero__copy--alert">
              Add <code>VITE_SUPABASE_URL</code> and <code>VITE_SUPABASE_ANON_KEY</code> in{' '}
              <code>.env.local</code> to load data.
            </p>
          )}
        </div>

        <div className="hero__status">
          <span className={`status-dot ${error ? 'status-dot--error' : 'status-dot--ok'}`} />
          <div>
            <strong>{error ? 'Sync issue' : loading ? 'Loading' : 'Connected'}</strong>
            <p>{error || 'Showing successful payments.'}</p>
          </div>
          <button type="button" onClick={async () => {
            const { error: signOutError } = await supabase.auth.signOut({ scope: 'local' });
            if (signOutError) setError(signOutError.message);
          }}>Sign out</button>
          <button type="button" onClick={() => setRefreshVersion((value) => value + 1)} disabled={loading}>
            {loading ? 'Loading...' : 'Refresh'}
          </button>
        </div>
      </section>

      <section className="toolbar">
        <label>
          <span>Search</span>
          <input
            type="search"
            placeholder="App, payee, UPI, note..."
            value={search}
            onChange={(event) => { setSearch(event.target.value); setPage(0); }}
          />
        </label>

        <label>
          <span>App</span>
          <select value={appFilter} onChange={(event) => { setAppFilter(event.target.value); setPage(0); }}>
            <option value="all">All apps</option>
            {appOptions.map((app) => (
              <option key={app} value={app}>
                {app}
              </option>
            ))}
          </select>
        </label>

        <div className="date-filter">
          <label>
            <span>Date (IST)</span>
            <input type="date" value={selectedDate} onChange={(event) => changeDate(event.target.value)} />
          </label>
          <div className="date-filter__shortcuts">
            <button type="button" aria-pressed={dateFilter === 'today'} onClick={() => changeDate('today')}>Today</button>
            <button type="button" aria-pressed={dateFilter === ''} onClick={() => changeDate('')}>All dates</button>
          </div>
        </div>

      </section>

      <section className="stats">
        <StatCard
          label="Matching payments"
          value={loading ? '…' : count}
          hint="All payments matching the current filters."
          tone="teal"
        />
{/*         <StatCard */}
{/*           label="Credited total" */}
{/*           value={formatMoney(totals.credited)} */}
{/*           hint="Incoming money from payment apps." */}
{/*           tone="green" */}
{/*         /> */}
        <StatCard
          label="Apps on this page"
          value={totals.apps.size}
          hint={`${totals.apps.size} payment app${totals.apps.size === 1 ? '' : 's'} shown.`}
          tone="blue"
        />
        <StatCard
          label="Days on this page"
          value={dayGroups.length}
          hint="Grouped by calendar day in IST."
          tone="teal"
        />
      </section>

      <section className="content">
        <div className="content__header">
          <div>
            <h2>Transactions</h2>
            <p>
              {selectedDate ? formatDayLabel(selectedDate) : 'All days'} · IST · Latest on this page:{' '}
              {totals.latest ? formatTimestamp(totals.latest) : 'No records yet'}
            </p>
          </div>
          <div className="content__count">
            {loading ? 'Loading...' : `${count} matching payments`}
          </div>
        </div>

        <Pagination {...paginationProps} position="top" />
        {loading ? (
          <div className="empty-state">Loading payment rows from Supabase...</div>
        ) : error ? (
          <div className="empty-state empty-state--error">{error}</div>
        ) : rows.length === 0 ? (
          <div className="empty-state">
            No payments match the current filters. Try a broader search or refresh the data.
          </div>
        ) : (
          <div className="day-groups">
            {dayGroups.map((group) => (
              <section key={group.dateKey} className="day-group">
                <div className="day-group__header">
                  <div>
                    <h3>{group.label}</h3>
                    <p>{group.rows.length} credited payment{group.rows.length === 1 ? '' : 's'} on this page</p>
                  </div>
                  <strong>{formatMoney(group.total)}</strong>
                </div>
                <div className="payments">
                  {group.rows.map((payment) => (
                    <PaymentCard key={payment.id} payment={payment} />
                  ))}
                </div>
              </section>
            ))}
          </div>
        )}
        {!loading && !error && count > 0 && <Pagination {...paginationProps} position="bottom" />}
      </section>
    </main>
  );
}
