begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
set local request.jwt.claim.role = 'service_role';
select plan(53);

insert into auth.users(instance_id, id, aud, role, email, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values ('00000000-0000-0000-0000-000000000000', '00000000-0000-4000-8000-414100000093',
  'authenticated', 'authenticated', 'stock-proof@example.invalid', '{}', '{}', now(), now());
insert into public.shops(shop_id, shop_code, shop_name, shop_status)
values ('10000000-0000-4000-8000-414100000093', 'STK493', 'Stock proof', 'active');

-- Both tills can refund. A reference belonging to another till is still invalid.
insert into public.staff_accounts(staff_id, shop_id, staff_code, display_name, role_key, status,
  credential_kind, credential_hash, credential_updated_at, credential_status,
  credential_version, must_change_credential, max_discount_percent)
select ('30000000-0000-4000-8000-4141000000'||n)::uuid, '10000000-0000-4000-8000-414100000093',
  'POS'||n, 'Staff '||n, 'manager', 'active', 'pin', '$scrypt-v1$pgTAP-fixture-not-a-real-credential',
  now(), 'active', 1, false, 10 from generate_series(93,94) n;
insert into public.shop_devices(shop_device_id, shop_id, device_identifier, device_type, display_name, status)
select ('40000000-0000-4000-8000-4141000000'||n)::uuid, '10000000-0000-4000-8000-414100000093',
  'stock-pos-'||n, 'pos', 'POS '||n, 'active' from generate_series(93,94) n;
insert into public.pos_device_credentials(pos_device_credential_id, shop_id, shop_device_id, staff_id,
  token_hash, staff_credential_version, status, issued_at, expires_at)
select ('50000000-0000-4000-8000-4141000000'||n)::uuid, '10000000-0000-4000-8000-414100000093',
  ('40000000-0000-4000-8000-4141000000'||n)::uuid, ('30000000-0000-4000-8000-4141000000'||n)::uuid,
  'sha256:'||repeat(n::text,32), 1, 'active', now() - interval '1 hour', now() + interval '1 day'
from generate_series(93,94) n;
insert into public.pos_sessions(pos_session_id, shop_id, shop_device_id, staff_id, pos_device_credential_id,
  session_token_hash, staff_credential_version, status, issued_at, expires_at)
select ('60000000-0000-4000-8000-4141000000'||n)::uuid, '10000000-0000-4000-8000-414100000093',
  ('40000000-0000-4000-8000-4141000000'||n)::uuid, ('30000000-0000-4000-8000-4141000000'||n)::uuid,
  ('50000000-0000-4000-8000-4141000000'||n)::uuid, 'sha256:'||repeat((n+2)::text,32),
  1, 'active', now() - interval '30 minutes', now() + interval '8 hours'
from generate_series(93,94) n;
insert into public.staff_role_permissions(shop_id, role_key, permission_key, enabled)
select '10000000-0000-4000-8000-414100000093', 'manager', k, true
from unnest(array['pos.sell','pos.pay','pos.refund','pos.void']) k
on conflict (shop_id, role_key, permission_key) do update set enabled = excluded.enabled;

create or replace function pg_temp.stock_line(
  p_client_line_id text,
  p_product_id uuid,
  p_quantity numeric,
  p_unit_clp bigint,
  p_amount_clp bigint,
  p_stock_delta numeric,
  p_client_original_line_id text default null,
  p_line_type text default 'item'
)
returns jsonb
language sql
as $$
  select jsonb_build_object(
    'clientLineId', p_client_line_id,
    'clientOriginalLineId', p_client_original_line_id,
    'lineType', p_line_type,
    'linePosition', 1,
    'productId', p_product_id,
    'quantity', p_quantity,
    'stockQuantityDelta', p_stock_delta,
    'unitAmountClp', p_unit_clp,
    'amountClp', p_amount_clp,
    'unitPrice', abs(p_unit_clp),
    'lineTotal', abs(p_amount_clp)
  );
$$;

create or replace function pg_temp.stock_sale(
  p_client_sale_id text,
  p_kind text,
  p_original_sale_id text,
  p_lines jsonb,
  p_gross bigint,
  p_discount bigint,
  p_tax bigint,
  p_net bigint,
  p_payment_method text default 'cash'
)
returns jsonb
language sql
as $$
  select jsonb_build_object(
    'clientSaleId', p_client_sale_id,
    'clientOriginalSaleId', p_original_sale_id,
    'idempotencyKey', p_client_sale_id,
    'payloadHash', 'sha256:' || encode(sha256(convert_to(p_client_sale_id, 'UTF8')), 'hex'),
    'businessKind', p_kind,
    'occurredAt', now(),
    'businessDate', current_date,
    'currency', 'CLP',
    'grossAmountClp', p_gross,
    'discountAmountClp', p_discount,
    'taxAmountClp', p_tax,
    'netAmountClp', p_net,
    'paidAmountClp', p_net,
    'changeAmountClp', 0,
    'subtotal', p_gross,
    'discountTotal', p_discount,
    'taxTotal', p_tax,
    'total', abs(p_net),
    'fiscalStatus', case when p_kind = 'void' then 'voided' else 'not_required' end,
    'lines', p_lines,
    'payments', jsonb_build_array(jsonb_build_object(
      'clientPaymentId', 'payment-' || p_client_sale_id,
      'method', p_payment_method,
      'amountClp', p_net,
      'changeClp', 0
    ))
  );
$$;

create or replace function pg_temp.stock_apply(
  p_batch text,
  p_staff_id uuid,
  p_session_id uuid,
  p_sales jsonb
)
returns jsonb
language sql
as $$
  select public.pos_sales_sync_apply_v1(
    '10000000-0000-4000-8000-414100000093',
    'STK493',
    session_row.shop_device_id,
    p_staff_id,
    p_session_id,
    p_batch,
    p_batch,
    'sha256:' || encode(sha256(convert_to(p_sales::text, 'UTF8')), 'hex'),
    'pos-sales-ledger-v2',
    p_sales,
    jsonb_build_object('source', 'pgTAP')
  )
  from public.pos_sessions session_row
  where session_row.pos_session_id = p_session_id;
$$;

-- A refund can be owed even when the physical decrement was refused.
-- Use the same signed-in synthetic POS and the checked sales RPC throughout.
select ok(
  not has_function_privilege('service_role',
    'public.pos_sales_sync_apply_unchecked_v1(uuid,text,uuid,uuid,uuid,text,text,text,text,jsonb,jsonb)', 'execute')
  and not has_function_privilege('authenticated',
    'public.pos_apply_sale_stock_movement(uuid,uuid,uuid,uuid,text,numeric,text,jsonb)', 'execute')
  and not has_function_privilege('anon',
    'public.pos_apply_sale_stock_movement(uuid,uuid,uuid,uuid,text,numeric,text,jsonb)', 'execute')
  and has_function_privilege('service_role',
    'public.pos_apply_sale_stock_movement(uuid,uuid,uuid,uuid,text,numeric,text,jsonb)', 'execute'),
  'stock helper remains server-only and unchecked RPC remains private'
);
insert into public.profiles(profile_id, display_name, profile_status)
values ('00000000-0000-4000-8000-414100000093', 'Synthetic owner', 'active')
on conflict(profile_id) do update set profile_status='active';
insert into public.shop_members(profile_id, shop_id, role_key, membership_status)
values ('00000000-0000-4000-8000-414100000093', '10000000-0000-4000-8000-414100000093', 'shop_owner', 'active');
insert into public.shop_devices(shop_device_id, shop_id, device_identifier, device_type, display_name, status)
values ('40000000-0000-4000-8000-414100000095', '10000000-0000-4000-8000-414100000093',
        'stock-price-device', 'mobile', 'Mobile', 'active');
insert into public.inventory_products(id, owner_user_id, shop_id, barcode, product_name, retail_price, stock_quantity)
select ('20000000-0000-4000-8000-4141' || lpad(sku, 8, '0'))::uuid,
       '00000000-0000-4000-8000-414100000093', '10000000-0000-4000-8000-414100000093',
       sku, 'Stock ' || sku, price, opening
from (values ('00999',1500,1.000), ('00123',2000,10.500), ('00124',2000,1.250)) p(sku,price,opening);

-- Multiple occurrences of the same product must be addressed by original line.
create function pg_temp.stock_ticket(
  ticket text, kind text, sku text, amounts numeric[],
  original text default null, original_positions integer[] default null, till int default 93,
  custom_line_id text default null
) returns text language sql as $$
  with lines as (
    select n, round(q * price)::bigint as gross,
      pg_temp.stock_line(coalesce(custom_line_id, ticket || '-' || n),
        ('20000000-0000-4000-8000-4141' || lpad(sku, 8, '0'))::uuid, q, price,
        round(q * price)::bigint * case when kind = 'sale' then 1 else -1 end,
        case when kind = 'sale' then -q else q end,
        original || '-' || original_positions[n::int]
      ) || jsonb_build_object('linePosition', n, 'barcode', sku) as line
    from unnest(amounts) with ordinality as items(q,n)
    cross join (select case when sku = '00999' then 1500 else 2000 end as price) p
  ), response as (
    select pg_temp.stock_apply('batch-' || ticket,
      ('30000000-0000-4000-8000-4141000000'||till)::uuid,
      ('60000000-0000-4000-8000-4141000000'||till)::uuid, jsonb_build_array(
        pg_temp.stock_sale(ticket, kind, original, jsonb_agg(line order by n),
          sum(gross)::bigint, 0, 0, sum(gross)::bigint * case when kind = 'sale' then 1 else -1 end)
      )) as body from lines
  )
  select coalesce(body #>> '{batch,status}', body ->> 'code') from response;
$$;
create function pg_temp.stock_balance(sku text) returns numeric language sql as $$
  select stock_quantity::numeric from public.inventory_products
  where shop_id = '10000000-0000-4000-8000-414100000093' and barcode = sku;
$$;
create function pg_temp.stock_events() returns bigint language sql as $$
  select count(*) from public.sync_events
  where shop_id = '10000000-0000-4000-8000-414100000093' and domain = 'catalog';
$$;
create temporary table stock_start as select pg_temp.stock_events() as events;

select is(pg_temp.stock_ticket('short', 'sale', '00999', array[2]), 'accepted', 'paid sale accepted despite shortage');
select ok(exists (
  select 1 from public.pos_sales s join public.pos_sale_stock_movements m using(pos_sale_id)
  where s.client_sale_id = 'short' and s.status = 'accepted' and s.net_amount_clp = 3000
    and s.stock_warning_count = 1 and m.status = 'stock_conflict'
    and m.issue_code = 'negative_stock_blocked' and m.stock_before = 1 and m.stock_after = 1
), 'economic acceptance does not prove a decrement');
select is(pg_temp.stock_ticket('foreign-r', 'refund', '00999', array[2], 'short', array[1], 94),
  'validation_failed', 'another authorized till cannot reverse the original till''s receipt');
select is(pg_temp.stock_ticket('short-r', 'refund', '00999', array[2], 'short', array[1]), 'accepted',
  'full refund is payable even after a blocked decrement');
select is(pg_temp.stock_ticket('short-r', 'refund', '00999', array[2], 'short', array[1]), 'duplicate',
  'same refund key replays the prior acceptance');
select is(pg_temp.stock_ticket('short-r2', 'refund', '00999', array[1], 'short', array[1]), 'validation_failed',
  'a new key does not reset the economic residual');
select is(pg_temp.stock_balance('00999'), 1.000, 'one unit remains after sale of two and full refund');
select ok((
  select count(*) = 1 and bool_and(s.status = 'accepted' and s.stock_warning_count = 1
    and s.stock_sync_status = 'stock_conflict' and l.stock_sync_status = 'stock_conflict'
    and l.stock_issue_code = 'original_stock_not_applied' and m.status = 'stock_conflict'
    and m.issue_code = l.stock_issue_code and m.quantity_delta = 2 and m.stock_before = 1 and m.stock_after = 1)
  from public.pos_sales s join public.pos_sale_lines l using(pos_sale_id)
  join public.pos_sale_stock_movements m using(pos_sale_line_id)
  where s.client_sale_id = 'short-r'
), 'one explicit stock warning for the refused return, reported through ticket and line');
select ok((
  select count(*) = 4 and sum(amount_clp) filter (where entry_type in ('payment','refund_payment')) = 0
    and sum(amount_clp) filter (where entry_type in ('item','refund_item')) = 0
    and min(amount_clp) filter (where entry_type = 'refund_payment') = -3000
  from public.pos_revenue_ledger_entries join public.pos_sales using(pos_sale_id)
  where client_sale_id in ('short','short-r','short-r2')
), 'one sale and one refund balance both merchandise and cash');
select is(pg_temp.stock_events(), (select events from stock_start), 'no catalog event for unapplied movements');

select is(pg_temp.stock_ticket('mixed', 'sale', '00124', array[0.750,0.625]), 'accepted',
  'two fractional lines of one product, only the first can be deducted');
select is(pg_temp.stock_balance('00124'), 0.500, 'first fractional line applied');
select is(pg_temp.stock_ticket('mixed-ambiguous', 'refund', '00124', array[0.250], 'mixed'), 'validation_failed',
  'two original lines require an explicit reference');
select is(pg_temp.stock_ticket('mixed-r', 'refund', '00124', array[0.250,0.625], 'mixed', array[1,2]), 'accepted',
  'one refund pays both lines');
select is(pg_temp.stock_balance('00124'), 0.750, 'only the first line replenishes stock');
select ok((
  select count(*) = 2 and count(*) filter (where l.line_position = 1 and m.status = 'applied'
    and m.quantity_delta = 0.250) = 1
    and count(*) filter (where l.line_position = 2 and m.status = 'stock_conflict'
    and m.issue_code = 'original_stock_not_applied' and m.stock_before = m.stock_after) = 1
  from public.pos_sales s join public.pos_sale_lines l using(pos_sale_id)
  join public.pos_sale_stock_movements m using(pos_sale_line_id) where s.client_sale_id = 'mixed-r'
), 'a blocked line cannot consume the other line''s stock allowance');
select is(pg_temp.stock_ticket('mixed-over', 'void', '00124', array[0.750], 'mixed', array[1]),
  'validation_failed', 'void after partial refund cannot exceed the remaining amount');
select is(pg_temp.stock_ticket('mixed-v', 'void', '00124', array[0.500], 'mixed', array[1]),
  'accepted', 'void for the exact remainder is accepted');
select is(pg_temp.stock_balance('00124'), 1.250, 'partial refund and void restore only the original deduction');
select ok((
  select count(*) = 3 and sum(net_amount_clp) = 0 and sum(stock_warning_count) = 2
  from public.pos_sales where client_sale_id like 'mixed%'
), 'mixed receipt totals are balanced with both stock warnings');
select is(pg_temp.stock_events(), (select events + 3 from stock_start), 'one event per effective SKU change');

select is(pg_temp.stock_ticket('normal', 'sale', '00123', array[2]), 'accepted', 'ordinary sale');
select is(pg_temp.stock_ticket('normal', 'sale', '00123', array[2]), 'duplicate', 'sale replay is harmless');
select is(pg_temp.stock_balance('00123'), 8.500, 'two units deducted once');
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-414100000093","role":"authenticated"}';
select is((select public.mobile_catalog_apply_product_v1(
  '33000000-0000-4000-8000-414100000093', owner_user_id, shop_id, id, 'stock-price-device',
  updated_at, '2026-12-31 12:00:00+00', '{"retail_price":2500}')->>'status'
  from public.inventory_products where id = '20000000-0000-4000-8000-414100000123'),
  'applied', 'only retail price changes on the current revision');
reset role;
set local request.jwt.claim.role = 'service_role';
set local request.jwt.claims = '{"role":"service_role"}';
select is(pg_temp.stock_ticket('normal-r', 'refund', '00123', array[1], 'normal', array[1]), 'accepted',
  'refund uses historical 2000 after price changed to 2500');
select is(pg_temp.stock_ticket('normal-r', 'refund', '00123', array[1], 'normal', array[1]), 'duplicate',
  'refund replay is harmless');
select is(pg_temp.stock_ticket('normal-over', 'refund', '00123', array[2], 'normal', array[1]), 'validation_failed',
  'excess refund with another key is rejected');
select is(pg_temp.stock_balance('00123'), 9.500, 'one unit returned exactly once');
select ok((
  select count(*) = 2 and bool_and(l.unit_amount_clp = 2000 and p.retail_price = 2500)
    and sum(s.net_amount_clp) = 2000 and sum(m.quantity_delta) = -1 and bool_and(m.status = 'applied')
  from public.pos_sales s join public.pos_sale_lines l using(pos_sale_id)
  join public.pos_sale_stock_movements m using(pos_sale_line_id)
  join public.inventory_products p on p.id = l.product_id where s.client_sale_id like 'normal%'
), 'historical unit price, current price, sale totals and physical movements agree');
select is(pg_temp.stock_events(), (select events + 6 from stock_start),
  'the second sale, price edit and refund add exactly three catalog events');


-- An accepted historical bill need not have an immutable inventory movement.
insert into public.inventory_products(id, owner_user_id, shop_id, barcode, product_name, retail_price, stock_quantity)
values ('20000000-0000-4000-8000-414100000093', '00000000-0000-4000-8000-414100000093',
  '10000000-0000-4000-8000-414100000093', '00093', 'Historical', 100, 4);
insert into public.pos_sales_sync_batches (
  pos_sales_sync_batch_id, shop_id, shop_code, shop_device_id, staff_id,
  pos_session_id, client_batch_id, idempotency_key, payload_hash,
  sale_count, line_count, status
) values (
  '70000000-0000-4000-8000-414100000093',
  '10000000-0000-4000-8000-414100000093', 'STK493',
  '40000000-0000-4000-8000-414100000093',
  '30000000-0000-4000-8000-414100000093',
  '60000000-0000-4000-8000-414100000093',
  'original-batch', 'original-batch',
  'sha256:1111111111111111111111111111111111111111111111111111111111111111',
  1, 1, 'accepted'
);
insert into public.pos_sales (
  pos_sale_id, pos_sales_sync_batch_id, shop_id, shop_code, shop_device_id,
  staff_id, pos_session_id, client_sale_id, idempotency_key, payload_hash,
  occurred_at, business_date, subtotal, discount_total, tax_total, total,
  status, source_schema_version, business_kind, gross_amount_clp,
  discount_amount_clp, tax_amount_clp, net_amount_clp, paid_amount_clp,
  fiscal_status
) values (
  '80000000-0000-4000-8000-414100000093',
  '70000000-0000-4000-8000-414100000093',
  '10000000-0000-4000-8000-414100000093', 'STK493',
  '40000000-0000-4000-8000-414100000093',
  '30000000-0000-4000-8000-414100000093',
  '60000000-0000-4000-8000-414100000093',
  'original-sale', 'original-sale',
  'sha256:2222222222222222222222222222222222222222222222222222222222222222',
  now() - interval '1 day', current_date - 1, 200, 20, 10, 190,
  'accepted', 'pos-sales-ledger-v2', 'sale', 200, 20, 10, 190, 190,
  'not_required'
);
insert into public.pos_sale_lines (
  pos_sale_line_id, pos_sale_id, pos_sales_sync_batch_id, shop_id,
  client_line_id, line_position, product_id, quantity, unit_price, line_total,
  line_type, unit_amount_clp, amount_clp, stock_quantity_delta
) values (
  '90000000-0000-4000-8000-414100000093',
  '80000000-0000-4000-8000-414100000093',
  '70000000-0000-4000-8000-414100000093',
  '10000000-0000-4000-8000-414100000093',
  'original-line', 1, '20000000-0000-4000-8000-414100000093',
  2, 100, 200, 'item', 100, 200, -2
);

select is(
  (
    pg_temp.stock_apply(
      'first-refund',
      '30000000-0000-4000-8000-414100000093',
      '60000000-0000-4000-8000-414100000093',
      jsonb_build_array(pg_temp.stock_sale(
        'first-refund-sale', 'refund', 'original-sale',
        jsonb_build_array(pg_temp.stock_line(
          'first-refund-line', '20000000-0000-4000-8000-414100000093',
          1, 100, -100, 1, 'original-line'
        )), 100, 10, 5, -95
      ))
    ) ->> 'code'
  ), 'success', 'corrected Win item-only proportional reversal accepted'
);
select ok(exists (
  select 1 from public.pos_sales s
  join public.pos_sale_stock_movements m using (pos_sale_id)
  where s.client_sale_id = 'first-refund-sale' and s.status = 'accepted'
    and s.stock_warning_count = 1 and m.status = 'stock_conflict'
    and m.issue_code = 'original_stock_unproven' and m.stock_before = m.stock_after
), 'historical sale without a movement pays the proportional refund but cannot prove a return');

select is(pg_temp.stock_balance('00093'), 4::numeric, 'historical stock remains unchanged');

-- Older records can establish a smaller physical debit than the economic
-- sale quantity. Here the one unit actually removed has already come back.
-- The old refund predates original_pos_sale_line_id and the SKU is unique.
insert into public.inventory_products(id, owner_user_id, shop_id, barcode, product_name, retail_price, stock_quantity)
values ('20000000-0000-4000-8000-414100000125', '00000000-0000-4000-8000-414100000093',
  '10000000-0000-4000-8000-414100000093', '00125', 'Historical residual', 2000, 4);
insert into public.pos_sales_sync_batches(
  pos_sales_sync_batch_id, shop_id, shop_code, shop_device_id, staff_id,
  pos_session_id, client_batch_id, idempotency_key, payload_hash, sale_count, line_count, status
) values (
  '70000000-0000-4000-8000-414100000125', '10000000-0000-4000-8000-414100000093', 'STK493',
  '40000000-0000-4000-8000-414100000093', '30000000-0000-4000-8000-414100000093',
  '60000000-0000-4000-8000-414100000093', 'archive', 'archive', 'sha256:'||repeat('3',64), 2, 2, 'accepted'
);
insert into public.pos_sales(
  pos_sale_id, pos_sales_sync_batch_id, shop_id, shop_code, shop_device_id, staff_id, pos_session_id,
  client_sale_id, idempotency_key, payload_hash, occurred_at, business_date, subtotal, total,
  status, source_schema_version, business_kind, original_pos_sale_id, client_original_sale_id,
  gross_amount_clp, discount_amount_clp, tax_amount_clp, net_amount_clp, paid_amount_clp, fiscal_status
)
select ('80000000-0000-4000-8000-414100000'||n)::uuid, '70000000-0000-4000-8000-414100000125',
  '10000000-0000-4000-8000-414100000093', 'STK493', '40000000-0000-4000-8000-414100000093',
  '30000000-0000-4000-8000-414100000093', '60000000-0000-4000-8000-414100000093',
  ticket, ticket, 'sha256:'||repeat('4',64), now() - interval '1 day', current_date - 1, abs(net), abs(net),
  'accepted', 'pos-sales-ledger-v2', kind,
  case when kind = 'refund' then '80000000-0000-4000-8000-414100000125'::uuid end,
  case when kind = 'refund' then 'archive' end, abs(net), 0, 0, net, net, 'not_required'
from (values (125,'archive','sale',4000), (126,'archive-r','refund',-2000)) t(n,ticket,kind,net);
insert into public.pos_sale_lines(
  pos_sale_line_id, pos_sale_id, pos_sales_sync_batch_id, shop_id, client_line_id,
  line_position, product_id, quantity, unit_price, line_total, line_type, unit_amount_clp,
  amount_clp, stock_quantity_delta, stock_sync_status
)
select ('90000000-0000-4000-8000-414100000'||n)::uuid, ('80000000-0000-4000-8000-414100000'||n)::uuid,
  '70000000-0000-4000-8000-414100000125', '10000000-0000-4000-8000-414100000093',
  ticket || '-1', 1, '20000000-0000-4000-8000-414100000125', qty, 2000, 2000*qty,
  'item', 2000, net, delta, 'applied'
from (values (125,'archive',2,4000,-1), (126,'archive-r',1,-2000,1)) t(n,ticket,qty,net,delta);
insert into public.pos_sale_stock_movements(
  movement_key, pos_sale_id, pos_sale_line_id, shop_id, product_id, movement_kind,
  quantity_delta, status, stock_before, stock_after
)
select 'archive-'||n, ('80000000-0000-4000-8000-414100000'||n)::uuid,
  ('90000000-0000-4000-8000-414100000'||n)::uuid, '10000000-0000-4000-8000-414100000093',
  '20000000-0000-4000-8000-414100000125', kind, delta, 'applied', opening, opening + delta
from (values (125,'sale_decrement',-1,4), (126,'refund_increment',1,3)) t(n,kind,delta,opening);
select is(pg_temp.stock_ticket('archive-v', 'void', '00125', array[1], 'archive', array[1]),
  'accepted', 'final economic reversal remains due when the physical allowance has run out');
select is(pg_temp.stock_balance('00125'), 4::numeric, 'the historical unbound return consumes the physical residual');
select ok(exists (
  select 1 from public.pos_sales s join public.pos_sale_stock_movements m using(pos_sale_id)
  where s.client_sale_id = 'archive-v' and s.net_amount_clp = -2000 and s.stock_warning_count = 1
    and m.status = 'stock_conflict' and m.issue_code = 'return_stock_exceeds_residual'
    and m.stock_before = 4 and m.stock_after = 4
), 'no additional unit credited and the final reversal retains an explicit warning');

-- Two different (ticket, line) pairs yield the same legacy movement key.
-- The second refund must never inherit the first movement's applied status.
insert into public.inventory_products(id, owner_user_id, shop_id, barcode, product_name, retail_price, stock_quantity)
select ('20000000-0000-4000-8000-4141' || lpad(sku, 8, '0'))::uuid,
       '00000000-0000-4000-8000-414100000093', '10000000-0000-4000-8000-414100000093',
       sku, 'Stock ' || sku, 2000, 3
from (values ('00127'), ('00128')) p(sku);
create temporary table stock_limits_start as select pg_temp.stock_events() as events;
select is(pg_temp.stock_ticket('key-sale', 'sale', '00127', array[2]), 'accepted', 'two units deducted before collision');
select is(pg_temp.stock_ticket('key:a', 'refund', '00127', array[1], 'key-sale', array[1], 93, 'b'),
  'accepted', 'first key is valid');
select is(pg_temp.stock_ticket('key', 'refund', '00127', array[1], 'key-sale', array[1], 93, 'a:b'),
  'accepted', 'key collision does not cancel the second economic refund');
select is(pg_temp.stock_ticket('key:a', 'refund', '00127', array[1], 'key-sale', array[1], 93, 'b'),
  'duplicate', 'the original refund still replays');
select is(pg_temp.stock_ticket('key', 'refund', '00127', array[1], 'key-sale', array[1], 93, 'a:b'),
  'duplicate', 'the colliding refund also replays without another movement');
select ok((
  select count(*) = 2
    and count(*) filter (where s.client_sale_id = 'key:a' and l.client_line_id = 'b'
      and m.status = 'applied' and m.stock_before = 1 and m.stock_after = 2) = 1
    and count(*) filter (where s.client_sale_id = 'key' and l.client_line_id = 'a:b'
      and s.stock_warning_count = 1 and l.stock_sync_status = 'stock_conflict'
      and l.stock_issue_code = 'movement_key_conflict' and m.status = 'stock_conflict'
      and m.issue_code = l.stock_issue_code and m.stock_before = 2 and m.stock_after = 2) = 1
  from public.pos_sales s join public.pos_sale_lines l using(pos_sale_id)
  join public.pos_sale_stock_movements m using(pos_sale_line_id)
  where s.client_sale_id in ('key:a','key') and m.pos_sale_id = s.pos_sale_id
), 'only the first return is physical, the second has its own durable warning');
select ok((
  select count(*) = 3 and sum(amount_clp) = 0 and pg_temp.stock_balance('00127') = 2
  from public.pos_sales join public.pos_revenue_ledger_entries using(pos_sale_id)
  where client_sale_id in ('key-sale','key:a','key') and entry_type in ('payment','refund_payment')
), 'one payment and both refunds offset, no stock invented');
select is(pg_temp.stock_events(), (select events + 2 from stock_limits_start), 'collision emits no catalog change');

-- Replenishment intervenes after a proved sale. The physical result no longer
-- fits the movement ledger, but the economic return is still legitimate.
select is(pg_temp.stock_ticket('limit-sale', 'sale', '00128', array[1]), 'accepted', 'sale before replenishment');
set local role authenticated;
set local request.jwt.claim.role = 'authenticated';
set local request.jwt.claims = '{"sub":"00000000-0000-4000-8000-414100000093","role":"authenticated"}';
select is((select public.mobile_catalog_apply_product_v1(
  '33000000-0000-4000-8000-414100000128', owner_user_id, shop_id, id, 'stock-price-device',
  updated_at, '2026-12-31 13:00:00+00', '{"stock_quantity":999999999.999}')->>'status'
  from public.inventory_products where id = '20000000-0000-4000-8000-414100000128'),
  'applied', 'stock replenished to the exact numeric(12,3) limit');
reset role;
set local request.jwt.claim.role = 'service_role';
set local request.jwt.claims = '{"role":"service_role"}';
select is(pg_temp.stock_ticket('limit-r', 'refund', '00128', array[1], 'limit-sale', array[1]),
  'accepted', 'overflow cannot cancel a valid refund');
select is(pg_temp.stock_ticket('limit-r', 'refund', '00128', array[1], 'limit-sale', array[1]),
  'duplicate', 'overflow warning survives replay');
select ok((
  select count(*) = 1 and bool_and(s.net_amount_clp = -2000 and s.stock_warning_count = 1
    and l.stock_sync_status = 'stock_conflict' and l.stock_issue_code = 'return_stock_overflow'
    and m.status = 'stock_conflict' and m.issue_code = l.stock_issue_code
    and m.stock_before = 999999999.999 and m.stock_after = m.stock_before)
  from public.pos_sales s join public.pos_sale_lines l using(pos_sale_id)
  join public.pos_sale_stock_movements m using(pos_sale_line_id) where s.client_sale_id = 'limit-r'
), 'overflow is visible on the line and in the movement ledger');
select ok((
  select count(*) = 2 and sum(amount_clp) = 0 and pg_temp.stock_balance('00128') = 999999999.999
  from public.pos_sales join public.pos_revenue_ledger_entries using(pos_sale_id)
  where client_sale_id in ('limit-sale','limit-r') and entry_type in ('payment','refund_payment')
), 'overflow leaves the current stock intact and the payment refunded');
select is(pg_temp.stock_events(), (select events + 4 from stock_limits_start),
  'only sale and replenishment add events at the stock limit');

select * from finish();
rollback;
