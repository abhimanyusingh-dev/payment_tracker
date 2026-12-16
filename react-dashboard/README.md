# Payment Tracker Dashboard

React + Vite dashboard for successful incoming payments owned by the signed-in Supabase user.

Copy `.env.local.example` to `.env.local` and provide `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` (a publishable/anon key). Run `npm ci` and `npm run dev`, then sign in with the same owner account used on Android.

Apply the secure database migration and provision the owner account before rollout. See the root README for coordinated deployment and legacy-record ownership instructions. Anonymous reads are no longer supported. The dashboard defaults to today in India Standard Time (Asia/Kolkata). Use **All dates** or choose another date to browse history. Server-side pagination supports 25, 50 (default), or 100 payments per page, with first/previous/next/last controls and an exact matching count. Search, app, and date filters apply across the entire history and reset to page 1. Page summaries and day subtotals describe only the current page.

`npm test` runs isolated PostgreSQL security/ingestion tests with PGlite. `npm run build` verifies the production bundle. Neither command modifies a live database.
