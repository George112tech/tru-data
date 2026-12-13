-- Remove what TRU Data no longer uses (database clean-up, 2026-12-13).
--
-- Every item below was checked against the live database (other functions,
-- triggers, RLS policies, cron jobs), the site (index.html), both Android apps
-- and the Edge Functions. Nothing calls or reads any of it.
--
-- Functions:
--   - get_admin_stats(): an old dashboard counter (it counted "Pending" and
--     "Completed" orders); the admin page works its stats out itself.
--   - credit_momo_deposit(): replaced long ago by credit_momo_deposit_net
--     (which takes the deposit fee into account).
--   - get_user_role(): only used by three old orders policies, replaced
--     below by is_admin(), which checks exactly the same thing (role = 'admin').
--
-- Orders policies: there were five SELECT, two UPDATE and one DELETE policy,
-- most of them doing the same thing twice. Now: customers see their own orders,
-- admins see/update/delete all. Nobody gains or loses access.
-- "Service role can manage ..." on profiles and transactions did nothing: the
-- service role skips RLS anyway.
--
-- Duplicates: orders had two identical "set updated_at" triggers; profiles.email
-- and orders.ref each had a plain index next to their unique index.
--
-- Orders columns:
--   - "Completed", "Delivered", "Processing": stray text columns (one 2026-05
--     order had the words "Completed"/"Processing" in them); status lives in "Status".
--   - failure_reason: never written (empty in every order).
--   - full_name: only there because the primary key was (id, full_name); it
--     held '' for customers and 'Guest' for guest orders, which the admin page
--     already tells apart by the missing user. The primary key is now just id
--     (ids are unique). guest_complete is the live function without full_name.

-- 1. Guest orders no longer write full_name.
CREATE OR REPLACE FUNCTION public.guest_complete(p_reference text, p_paid_pesewas bigint, p_paystack_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private'
AS $function$
declare
  v_c   private.guest_checkouts%rowtype;
  v_ref text;
  v_paid numeric := round(coalesce(p_paid_pesewas, 0)::numeric / 100, 2);
begin
  select * into v_c from private.guest_checkouts where reference = p_reference for update;
  if not found then
    raise exception 'Unknown payment reference';
  end if;
  if v_c.status = 'paid' then
    return jsonb_build_object('order_ref', v_c.order_ref, 'already', true) || private.guest_receipt(v_c.order_ref);
  end if;
  if v_paid + 0.009 < v_c.total then
    update private.guest_checkouts set status = 'underpaid', paid_amount = v_paid, paystack_id = p_paystack_id where reference = p_reference;
    perform private.audit_add('money', 'guest.underpaid',
      'Guest payment ' || p_reference || ' paid ' || private.ghs(v_paid) || ' instead of ' || private.ghs(v_c.total) || ': no order made',
      'guest_checkouts', p_reference, null, null, jsonb_build_object('paid', v_paid, 'total', v_c.total));
    return jsonb_build_object('error', 'underpaid', 'paid', v_paid, 'total', v_c.total);
  end if;
  if v_c.status = 'underpaid' then
    return jsonb_build_object('error', 'underpaid', 'paid', v_c.paid_amount, 'total', v_c.total);
  end if;
  v_ref := 'ORD-' || upper(substr(md5(gen_random_uuid()::text), 1, 8));
  insert into public.orders (
    ref, "Phone", "Network", bundle_name, "Amount", "Status", user_id,
    base_price_used, unverified_fee, unverified_combo, guest_phone, paystack_reference, guest_paid_with, created_at, updated_at
  ) values (
    v_ref, v_c.phone, v_c.network, v_c.bundle_name, v_c.bundle_price + v_c.unverified_fee, 'Pending', null,
    v_c.bundle_price, v_c.unverified_fee, v_c.unverified_combo, v_c.contact_phone, p_reference, v_c.provider, now(), now()
  );
  update private.guest_checkouts
     set status = 'paid', order_ref = v_ref, paid_amount = v_paid, paystack_id = p_paystack_id, paid_at = now()
   where reference = p_reference;
  return jsonb_build_object('order_ref', v_ref, 'already', false) || private.guest_receipt(v_ref);
end;
$function$;

-- 2. Orders policies: one per job, all using is_admin().
drop policy if exists "Users can view own orders simple" on public.orders;
drop policy if exists "Enable select for users" on public.orders;
drop policy if exists "Enable select for admins" on public.orders;
drop policy if exists "Admins can view all orders" on public.orders;
drop policy if exists "Admins can update all orders" on public.orders;
drop policy if exists "Admins can update orders" on public.orders;
drop policy if exists "Admins can delete orders" on public.orders;
create policy "Admins can view all orders" on public.orders
  for select to authenticated using (public.is_admin());
create policy "Admins can update orders" on public.orders
  for update to authenticated using (public.is_admin()) with check (public.is_admin());
create policy "Admins can delete orders" on public.orders
  for delete to authenticated using (public.is_admin());
-- ("Users can view their own orders" stays: user_id = auth.uid().)

drop policy if exists "Service role can manage all profiles" on public.profiles;
drop policy if exists "Service role can manage all transactions" on public.transactions;

-- 3. Unused functions.
drop function if exists public.get_admin_stats();
drop function if exists public.credit_momo_deposit(uuid, numeric, text);
drop function if exists public.get_user_role(uuid);

-- 4. Duplicates.
drop trigger if exists trg_orders_updated_at on public.orders;
drop index if exists public.idx_profiles_email;
drop index if exists public.idx_orders_ref;

-- 5. Unused orders columns, and the primary key on id alone.
alter table public.orders drop constraint orders_pkey;
alter table public.orders add constraint orders_pkey primary key (id);
alter table public.orders
  drop column if exists full_name,
  drop column if exists failure_reason,
  drop column if exists "Completed",
  drop column if exists "Delivered",
  drop column if exists "Processing";
