import { useEffect, useState } from 'react';
import { isSupabaseConfigured, supabase } from './supabase';
import SignIn from './SignIn';

export default function AuthGate({ children }) {
  const [session, setSession] = useState(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');

  useEffect(() => {
    if (!supabase) return;
    let active = true;
    let authChanged = false;
    const { data: { subscription } } = supabase.auth.onAuthStateChange((_event, value) => {
      authChanged = true;
      if (active) { setSession(value); setLoading(false); }
    });
    supabase.auth.getSession().then(({ data, error: authError }) => {
      if (!active || authChanged) return;
      if (authError) setError(authError.message);
      setSession(data.session);
      setLoading(false);
    }).catch(() => {
      if (active) { setError('Unable to restore your session.'); setLoading(false); }
    });
    return () => { active = false; subscription.unsubscribe(); };
  }, []);

  if (!isSupabaseConfigured) return <main className="shell"><p>Payment Tracker needs configuration. Follow the project setup instructions.</p></main>;
  if (loading) return <main className="shell"><p role="status">Loading your session…</p></main>;
  if (error) return <main className="shell"><p role="alert">{error}</p></main>;
  return session ? <div key={session.user.id}>{children}</div> : <SignIn />;
}
