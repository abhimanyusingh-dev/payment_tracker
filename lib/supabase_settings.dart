// Publishable/anon keys belong in clients; service-role keys must never be used.
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');
bool get isSupabaseConfigured =>
    Uri.tryParse(supabaseUrl)?.hasScheme == true && supabaseAnonKey.isNotEmpty;
