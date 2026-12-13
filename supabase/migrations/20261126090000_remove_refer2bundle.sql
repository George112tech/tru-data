-- Remove everything left from Refer2Bundle (the data API TRU Data no longer uses).
--
-- Orders are fulfilled by the admin on patupaa.com; nothing sends orders to
-- Refer2Bundle any more (its Edge Functions were removed earlier). What was
-- left in the database:
--   - public.failed_orders: orders the Refer2Bundle API had refused (empty).
--   - public.profiles.r2b_api_key: a per-user Refer2Bundle key (empty).
--   - public.orders: api_reference, api_response, api_status,
--     processed_by_api, retry_count (the API's replies and retries) and
--     provider ('refer2bundle' or 'patupaa'; every order is now patupaa).
--   - public.get_orders(): an old order list nothing uses (it returned provider).
--   - the same columns in private.deleted_orders_archive (the 4 cancelled
--     orders removed on 2026-12-13).
--
-- place_order and guest_complete wrote provider / api_status / retry_count /
-- processed_by_api for every new order: they are the live functions without
-- those four columns. audit_redact no longer names r2b_api_key / api_response.
-- (audit_row's list of columns to ignore in order diffs still names
-- api_response and retry_count; with the columns gone it simply never matches.)
--
-- The site must stop reading orders.api_reference first (admin order list):
-- merge the site change before running this.

-- 1. New orders no longer write the Refer2Bundle columns.
CREATE OR REPLACE FUNCTION public.place_order(p_bundle_id text, p_phone text, p_request_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_uid       uuid := auth.uid();
  v_bundle    public.bundles%rowtype;
  v_price     numeric;
  v_balance   numeric;
  v_existing  public.orders%rowtype;
  v_ref       text;
  v_quote     jsonb;
  v_fee       numeric := 0;
  v_combo     text;
begin
  if v_uid is null then
    raise exception 'Please log in first';
  end if;
  select balance into v_balance from public.profiles where id = v_uid for update;
  if not found then
    raise exception 'Profile not found';
  end if;
  if p_request_id is not null then
    select * into v_existing from public.orders
    where client_request_id = p_request_id and user_id = v_uid;
    if found then
      return jsonb_build_object('ref', v_existing.ref, 'amount', v_existing."Amount",
                                'new_balance', v_balance, 'duplicate', true,
                                'unverified_fee', v_existing.unverified_fee,
                                'unverified_combo', v_existing.unverified_combo);
    end if;
  end if;
  if coalesce(p_phone, '') !~ '^0(24|54|55|59|25|53|63|77|57|20|50|26|56|27|76|23|28|58)[0-9]{7}$' then
    raise exception 'Enter a valid 10-digit Ghana phone number';
  end if;
  select * into v_bundle from public.bundles where id = p_bundle_id and active;
  if not found then
    raise exception 'Bundle not found';
  end if;
  -- Unverified MTN number: this bundle's extra, or two bundles for a combo.
  v_quote := private.unverified_quote(p_phone, v_bundle.id);
  v_fee   := coalesce((v_quote ->> 'fee')::numeric, 0);
  v_combo := v_quote ->> 'combo';
  v_price := v_bundle.price + v_fee;
  if v_balance < v_price then
    raise exception 'Insufficient balance. Please deposit funds.';
  end if;
  v_ref := 'ORD-' || upper(substr(md5(gen_random_uuid()::text), 1, 8));
  update public.profiles set balance = balance - v_price, updated_at = now() where id = v_uid;
  insert into public.transactions (user_id, type, amount, reference, status, created_at)
  values (v_uid, 'purchase', v_price, v_ref, 'completed', now());
  insert into public.orders (
    ref, "Phone", "Network", bundle_name, "Amount", "Status", user_id,
    base_price_used, client_request_id, unverified_fee, unverified_combo, created_at, updated_at
  ) values (
    v_ref, p_phone, v_bundle.network, v_bundle.size, v_price, 'Pending', v_uid,
    v_bundle.price, p_request_id, v_fee, v_combo, now(), now()
  );
  return jsonb_build_object('ref', v_ref, 'amount', v_price,
                            'new_balance', v_balance - v_price, 'duplicate', false,
                            'unverified_fee', v_fee, 'unverified_combo', v_combo);
end;
$function$;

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
    ref, "Phone", "Network", bundle_name, "Amount", "Status", user_id, full_name,
    base_price_used, unverified_fee, unverified_combo, guest_phone, paystack_reference, guest_paid_with, created_at, updated_at
  ) values (
    v_ref, v_c.phone, v_c.network, v_c.bundle_name, v_c.bundle_price + v_c.unverified_fee, 'Pending', null, 'Guest',
    v_c.bundle_price, v_c.unverified_fee, v_c.unverified_combo, v_c.contact_phone, p_reference, v_c.provider, now(), now()
  );
  update private.guest_checkouts
     set status = 'paid', order_ref = v_ref, paid_amount = v_paid, paystack_id = p_paystack_id, paid_at = now()
   where reference = p_reference;
  return jsonb_build_object('order_ref', v_ref, 'already', false) || private.guest_receipt(v_ref);
end;
$function$;

-- 2. The audit log's "hide secrets" list no longer names Refer2Bundle columns.
CREATE OR REPLACE FUNCTION private.audit_redact(p jsonb)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select coalesce(jsonb_object_agg(k, case
           when k in ('api_key', 'dispatch_secret', 'encrypted_password')
             then case when v = 'null'::jsonb then v else to_jsonb('(hidden)'::text) end
           else v end), '{}'::jsonb)
  from jsonb_each(coalesce(p, '{}'::jsonb)) as e(k, v);
$function$;

-- 3. The leftovers themselves.
drop function if exists public.get_orders();
drop table if exists public.failed_orders;
alter table public.profiles drop column if exists r2b_api_key;
alter table public.orders
  drop column if exists api_reference,
  drop column if exists api_response,
  drop column if exists api_status,
  drop column if exists processed_by_api,
  drop column if exists retry_count,
  drop column if exists provider;
do $$
begin
  if to_regclass('private.deleted_orders_archive') is not null then
    alter table private.deleted_orders_archive
      drop column if exists api_reference,
      drop column if exists api_response,
      drop column if exists api_status,
      drop column if exists processed_by_api,
      drop column if exists retry_count,
      drop column if exists provider;
  end if;
end $$;
