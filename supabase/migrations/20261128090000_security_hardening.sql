-- Security hardening (2026-12-13), from the black-box review.
--
-- No exploitable hole was found; these are defence-in-depth.
--
-- Fix 1 — Narrow the orders UPDATE grant.
--   Signed-in users held a column UPDATE grant on ~22 order columns (Amount,
--   user_id, ref, ...). It is harmless today because no RLS policy lets a
--   normal user's UPDATE through, but it is a landmine: a future permissive
--   policy would instantly expose all those columns. The admin dashboard only
--   ever writes "Status" and updated_at directly (every other change goes
--   through a SECURITY DEFINER function, which ignores this grant), so the
--   grant is narrowed to exactly those two columns. The admin still updates
--   orders because the "Admins can update orders" policy (is_admin()) plus this
--   column grant cover it.
--
-- Fix 4 — Pin search_path on nine helper functions the linter flagged as
--   having a mutable search_path. They are pure math/string/jsonb helpers; the
--   pinned path matches what they already run under, so behaviour is unchanged.
--
-- (Fix 2 from the review — revoking net.http_* from anon/authenticated — cannot
--  be done here: the pg_net extension is owned by supabase_admin and the
--  postgres role cannot change its grants. It is not reachable through the
--  public API regardless, since the `net` schema is not exposed by PostgREST.)

-- Fix 1
revoke update on public.orders from authenticated;
grant update ("Status", updated_at) on public.orders to authenticated;

-- Fix 4
alter function private.lock_minutes(integer)          set search_path = 'public', 'private';
alter function private.lock_text(integer)             set search_path = 'public', 'private';
alter function private.minutes_until(timestamptz)     set search_path = 'public', 'private';
alter function private.audit_redact(jsonb)            set search_path = 'public', 'private';
alter function private.ghs(numeric)                   set search_path = 'public', 'private';
alter function private.audit_diff(jsonb, jsonb, text[]) set search_path = 'public', 'private';
alter function private.bundle_mb(text)                set search_path = 'public', 'private';
alter function public.sms_money(numeric)              set search_path = 'public';
alter function public.sms_normalize_phone(text)       set search_path = 'public';
