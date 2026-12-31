-- Solo fixture sintetiche. Il contratto POS registra la decisione sull'ordine,
-- senza riscrivere il ticket accettato, i pagamenti o le quantità.
begin;
set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(28);

create temp table runtime_4b on commit drop as
select gen_random_uuid() as owner_id, gen_random_uuid() as shop_id,
       gen_random_uuid() as staff_id, gen_random_uuid() as category_id,
       gen_random_uuid() as public_category_id, gen_random_uuid() as point_id,
       gen_random_uuid() as pickup_slot, gen_random_uuid() as zone_id,
       gen_random_uuid() as delivery_slot, gen_random_uuid() as batch_id,
       null::uuid as device_id, null::uuid as session_id;
insert into auth.users(instance_id, id, aud, role, email, raw_app_meta_data,
  raw_user_meta_data, created_at, updated_at)
select '00000000-0000-0000-0000-000000000000', owner_id, 'authenticated',
  'authenticated', 'fiscal-lines@example.invalid', '{}', '{}', now(), now()
from runtime_4b;
insert into public.profiles(profile_id, display_name, profile_status)
select owner_id, 'Fixture 4B', 'active' from runtime_4b
on conflict (profile_id) do update set profile_status = 'active';
insert into public.shops(shop_id, shop_code, shop_name, shop_status, created_by_profile_id)
select shop_id, 'FISCAL4B', 'Fixture 4B', 'active', owner_id from runtime_4b;
insert into public.shop_members(profile_id, shop_id, role_key, membership_status)
select owner_id, shop_id, 'shop_owner', 'active' from runtime_4b;
insert into public.staff_accounts(staff_id, shop_id, staff_code, display_name, role_key,
  status, credential_kind, credential_hash, credential_updated_at, credential_expires_at,
  must_change_credential, credential_version, credential_status)
select staff_id, shop_id, 'POS4B', 'Fixture 4B', 'pos_admin', 'active', 'password',
  'argon2id:fiscal4b:redacted-fixture', now(), now() + interval '4 hours', false, 7, 'active'
from runtime_4b;
insert into public.inventory_categories(id, owner_user_id, shop_id, name, updated_at)
select category_id, owner_id, shop_id, 'Fixture 4B', now() from runtime_4b;
insert into public.storefront_settings(shop_id, public_slug, storefront_enabled,
  pickup_enabled, delivery_enabled, reservation_enabled, require_product_image)
select shop_id, 'fiscal-4b', true, true, true, false, false from runtime_4b;
insert into public.storefront_categories(id, shop_id, source_category_id, slug, public_name, publication_status)
select public_category_id, shop_id, category_id, 'fiscal-4b', 'Fixture 4B', 'published' from runtime_4b;
insert into public.storefront_pickup_points(id, shop_id, public_name, address_line_1, commune, region, enabled)
select point_id, shop_id, 'Fixture 4B', 'Fixture 4B', 'Ñuñoa', 'Metropolitana', true from runtime_4b;
insert into public.storefront_delivery_zones(id, shop_id, public_name, region, fee_clp, enabled)
select zone_id, shop_id, 'Fixture 4B', 'Metropolitana', 100, true from runtime_4b;
insert into public.storefront_fulfillment_slots(id, shop_id, fulfillment_mode, pickup_point_id,
  delivery_zone_id, public_label, starts_at, ends_at, capacity, enabled)
select pickup_slot, shop_id, 'pickup', point_id, null::uuid, 'Ritiro',
  now() + interval '1 hour', now() + interval '3 hours', 40, true from runtime_4b
union all
select delivery_slot, shop_id, 'delivery', null::uuid, zone_id, 'Consegna',
  now() + interval '1 hour', now() + interval '3 hours', 40, true from runtime_4b;

-- I nomi sono uguali. Il listino di oggi è diverso da quello fotografato alla vendita.
create temp table sku_4b (
  code text primary key, product_id uuid default gen_random_uuid(),
  publication_id uuid default gen_random_uuid()
) on commit drop;
insert into sku_4b(code) values ('A'), ('B'), ('C'), ('D'), ('E');
insert into public.inventory_products(id, owner_user_id, shop_id, barcode, product_name,
  category_id, retail_price, stock_quantity, updated_at)
select product_id, owner_id, shop_id, '4B' || code, 'Articolo', category_id, 750, 8.500, now()
from runtime_4b cross join sku_4b;
insert into public.storefront_product_publications(id, shop_id, source_product_id,
  publication_status, public_name, public_category_id, retail_price_clp, pickup_enabled,
  delivery_enabled, reservation_enabled, availability_mode, published_at)
select publication_id, shop_id, product_id, 'published', 'Articolo', public_category_id,
  750, true, true, false, 'available', now()
from runtime_4b cross join sku_4b;

-- Ogni ordine ha un ID, una prenotazione e una revisione autonomi.
-- Formato delle righe di cassa: prodotto, quantità, prezzo unitario, importo, tipo.
create temp table scenario_4b (
  label text primary key,
  lines jsonb not null default '[["A",1,500,500],["B",2,500,1000],["C",1,400,400]]',
  order_id uuid unique default gen_random_uuid(),
  handoff_id uuid unique default gen_random_uuid(),
  sale_id uuid unique default gen_random_uuid(),
  lease_token uuid, ack_key uuid default gen_random_uuid(),
  accepted jsonb, result jsonb, replay jsonb, reuse_other jsonb
) on commit drop;
insert into scenario_4b(label, lines) values
  ('A', '[["B",0.5,500,250],["C",1,400,400],["A",1,500,500],["B",1.5,500,750]]'),
  ('D', '[["D",1,500,500],["B",2,500,1000],["C",1,400,400]]'),
  ('solo testata', '[]'),
  ('riga mancante', '[["B",3,500,1500],["C",1,400,400]]'),
  ('riga gratuita aggiunta', '[["A",1,500,500],["B",2,500,1000],["C",1,400,400],["E",1,0,0]]'),
  ('quantità scambiate', '[["A",2,500,1000],["B",1,500,500],["C",1,400,400]]'),
  ('prezzi scambiati', '[["A",1,400,400],["B",2,500,1000],["C",1,500,500]]'),
  ('frazioni scambiate', '[["A",1.002,500,501],["B",1.998,500,999],["C",1,400,400]]'),
  ('importi compensati', '[["A",1,500,500],["B",0.5,500,249],["B",1.5,500,751],["C",1,400,400]]'),
  ('arrotondamento cumulato', '[["A",1,500,500],["B",0.001,500,1],["B",1.999,500,1000],["C",1,400,400]]'),
  ('sconto non attribuito', '[["A",1,600,600],["B",2,500,1000],["C",1,400,400],[null,1,100,-100,"discount"]]'),
  ('consegna', '[["A",1,500,500],["B",2,500,1000],["C",1,400,400],[null,1,100,100,"adjustment"]]'),
  ('prodotto assente', '[[null,1,500,500],["B",2,500,1000],["C",1,400,400]]');
insert into scenario_4b(label) values ('annullato'), ('senza riferimento'), ('riuso'),
  ('prezzo CLP discordante'), ('totale CLP discordante'), ('rettifica testata');

insert into public.customer_orders(id, user_id, shop_id, quote_version, status,
  status_version, fulfillment_mode, slot_id, currency_code, subtotal_clp,
  delivery_fee_clp, total_clp, fulfillment_snapshot, placed_at, updated_at)
select order_id, owner_id, shop_id, 1,
  case label when 'annullato' then 'cancelled' when 'consegna' then 'out_for_delivery' else 'ready' end,
  4, case when label = 'consegna' then 'delivery' else 'pickup' end,
  case when label = 'consegna' then delivery_slot else pickup_slot end, 'CLP', 1900,
  case when label = 'consegna' then 100 else 0 end,
  case when label = 'consegna' then 2000 else 1900 end, '{}', now() - interval '1 minute', now()
from runtime_4b cross join scenario_4b;
insert into public.customer_order_items(order_id, shop_id, line_position, publication_id,
  source_product_id, public_name, quantity, unit_price_clp, compare_at_price_clp, line_total_clp)
select order_id, shop_id, position_no, publication_id, product_id, 'Articolo', qty, price,
  case when position_no = 1 then 550 end, qty * price
from runtime_4b cross join scenario_4b
cross join (values (1, 'A', 1, 500), (2, 'B', 2, 500), (3, 'C', 1, 400)) i(position_no, sku, qty, price)
cross join sku_4b
where code = case when label = 'D' and sku = 'A' then 'D' else sku end;
insert into public.customer_order_payments(order_id, user_id, shop_id, method, status, amount_clp, currency_code, terminal_at)
select order_id, owner_id, shop_id,
  case when label = 'consegna' then 'cash_on_delivery' else 'pay_at_pickup' end,
  case when label = 'annullato' then 'cancelled' else 'due_at_fulfillment' end,
  case when label = 'consegna' then 2000 else 1900 end, 'CLP',
  case when label = 'annullato' then statement_timestamp() end
from runtime_4b cross join scenario_4b;
insert into public.customer_order_outbox(id, order_id, shop_id, event_type, idempotency_key,
  payload, status, available_at)
select handoff_id, order_id, shop_id, 'customer_order.accepted.v1', gen_random_uuid(),
  '{"apiVersion":"customer-order-outbox.v1","eventType":"customer_order.accepted.v1","statusVersion":2}',
  'pending', now() - interval '1 minute'
from runtime_4b cross join scenario_4b;

grant select, update on runtime_4b, scenario_4b to service_role;
set local role service_role;
with login as materialized (
  select public.pos_runtime_first_login_commit_v2(shop_id, staff_id, 7,
    'fiscal4b:device', 'Fixture 4B', '1.0-fixture',
    'sha256:' || repeat('1', 64), 15552000,
    'sha256:' || repeat('2', 64), 43200, '{}') result
  from runtime_4b
)
update runtime_4b set device_id = (result->>'shopDeviceId')::uuid,
  session_id = (result->>'posSessionId')::uuid from login;
with claim as materialized (
  select public.pos_customer_order_claim_v1(shop_id, device_id, staff_id, session_id, 25) result
  from runtime_4b
)
update scenario_4b s set lease_token = (handoff->>'leaseToken')::uuid
from claim cross join lateral jsonb_array_elements(claim.result->'handoffs') handoff
where s.handoff_id = (handoff->>'handoffId')::uuid;
update scenario_4b set accepted = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, handoff_id, lease_token, 'accepted', 2, gen_random_uuid()
) from runtime_4b;
reset role;
select is((select count(*) from scenario_4b where accepted->>'code' = 'success'), 19::bigint,
  'Presa in carico delle 19 notifiche accettate');

insert into public.pos_sales_sync_batches(pos_sales_sync_batch_id, shop_id, shop_code,
  shop_device_id, staff_id, pos_session_id, client_batch_id, idempotency_key, payload_hash,
  sale_count, line_count, status)
select batch_id, shop_id, 'FISCAL4B', device_id, staff_id, session_id, 'batch-4b', 'batch-4b',
  'sha256:' || repeat('a',64), (select count(*) from scenario_4b),
  (select sum(jsonb_array_length(lines)) from scenario_4b), 'accepted' from runtime_4b;
insert into public.pos_sales(pos_sale_id, pos_sales_sync_batch_id, shop_id, shop_code,
  shop_device_id, staff_id, pos_session_id, client_sale_id, idempotency_key, payload_hash,
  occurred_at, currency, subtotal, discount_total, tax_total, total, status, source_schema_version,
  business_kind, gross_amount_clp, discount_amount_clp, tax_amount_clp, net_amount_clp,
  paid_amount_clp, change_amount_clp, fiscal_status, stock_sync_status)
select sale_id, batch_id, shop_id, 'FISCAL4B', device_id, staff_id, session_id,
  sale_id::text, sale_id::text, 'sha256:' || repeat('b',64), statement_timestamp(), 'CLP',
  gross, discount, 0, net, 'accepted', 'pos-sales-ledger-v2', 'sale',
  gross, discount, 0, net, net, 0, 'not_required', 'applied'
from runtime_4b cross join scenario_4b
cross join lateral (select
  case when label in ('consegna','sconto non attribuito') then 2000 else 1900 end gross,
  case label when 'sconto non attribuito' then 100 when 'rettifica testata' then 1 else 0 end discount,
  case when label = 'consegna' then 2000 else 1900 end net) amounts;
insert into public.pos_sale_lines(pos_sale_id, pos_sales_sync_batch_id, shop_id, client_line_id,
  line_position, line_type, product_id, quantity, unit_price, line_total,
  unit_amount_clp, amount_clp, stock_quantity_delta, stock_sync_status)
select sale_id, batch_id, shop_id, 'line-' || n, n, coalesce(item->>4,'item'), product_id,
  (item->>1)::numeric, (item->>2)::bigint, abs((item->>3)::bigint),
  (item->>2)::bigint + case when label = 'prezzo CLP discordante' and n = 1 then 1 else 0 end,
  (item->>3)::bigint + case when label = 'totale CLP discordante' and n = 1 then 1 else 0 end,
  case when item->>4 is null then -(item->>1)::numeric else 0 end, 'applied'
from runtime_4b cross join scenario_4b
cross join lateral jsonb_array_elements(lines) with ordinality as expanded(item,n)
left join sku_4b on code = item->>0;

-- Il controllo economico comprende anche le tabelle che l'ACK non deve toccare.
create temp view economic_4b as
select jsonb_build_array(
  (select jsonb_agg(to_jsonb(p) order by p.id) from public.customer_order_payments p where p.shop_id = r.shop_id),
  (select jsonb_agg(to_jsonb(e) order by e.id) from public.customer_payment_events e where e.shop_id = r.shop_id),
  (select jsonb_agg(to_jsonb(p) order by p.id) from public.inventory_products p where p.shop_id = r.shop_id),
  (select jsonb_agg(to_jsonb(s) order by s.pos_sale_id) from public.pos_sales s where s.shop_id = r.shop_id),
  (select jsonb_agg(to_jsonb(l) order by l.pos_sale_line_id) from public.pos_sale_lines l where l.shop_id = r.shop_id),
  (select count(*) from public.pos_sale_stock_movements m where m.shop_id = r.shop_id),
  (select count(*) from public.pos_revenue_ledger_entries e where e.shop_id = r.shop_id)
) as snapshot from runtime_4b r;
create temp view state_4b as
select jsonb_build_array(
  (select jsonb_agg(to_jsonb(o) order by o.id) from public.customer_orders o where o.shop_id = r.shop_id),
  (select jsonb_agg(to_jsonb(p) order by p.handoff_id,p.outcome)
    from public.customer_order_pos_receipts p where p.shop_id = r.shop_id),
  (select count(*) from public.customer_order_outbox x where x.shop_id = r.shop_id),
  (select count(*) from public.customer_order_status_events e where e.shop_id = r.shop_id)
) as snapshot from runtime_4b r;
create temp table before_4b on commit drop as
select s.snapshot as states, e.snapshot as economics from state_4b s cross join economic_4b e;

-- Il primo ordine A prova lo scontrino di D, stessa cassa e stesso totale.
set local role service_role;
update scenario_4b s set result = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, s.handoff_id, s.lease_token, 'completed', 4,
  gen_random_uuid(), case when s.label = 'A' then (select sale_id from scenario_4b where label = 'D') else s.sale_id end
) from runtime_4b where s.label not in ('D','senza riferimento','riuso');
reset role;
select is(result->>'code', case when label = 'annullato' then 'invalid_state' else 'fiscal_sale_mismatch' end,
  'Rifiuto per ' || case when label = 'A' then 'altro prodotto a parità di importo' else label end)
from scenario_4b where label not in ('D','senza riferimento','riuso') order by label;
select ok((select snapshot from state_4b) = (select states from before_4b),
  'Dopo i rifiuti restano invariati ordine, versione, ricevute ed eventi');
select ok((select snapshot from economic_4b) = (select economics from before_4b),
  'Dopo i rifiuti restano invariati ticket, righe, incassi, stock e pagamenti');

-- Senza ripristinare dati, completare A e D correttamente e perdere la risposta.
set local role service_role;
update scenario_4b set result = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, handoff_id, lease_token, 'completed', 4,
  ack_key, case when label = 'senza riferimento' then null else sale_id end
) from runtime_4b where label in ('A','D','senza riferimento');
update scenario_4b set replay = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, handoff_id, lease_token, 'completed', 4,
  ack_key, case when label = 'senza riferimento' then null else sale_id end
) from runtime_4b where label in ('A','D','senza riferimento');
update scenario_4b set result = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, handoff_id, lease_token, 'completed', 4,
  ack_key, (select sale_id from scenario_4b where label = 'A')
) from runtime_4b where label = 'riuso';
update scenario_4b set reuse_other = public.pos_customer_order_ack_v1(
  shop_id, device_id, staff_id, session_id, handoff_id, lease_token, 'completed', 4,
  gen_random_uuid(), (select sale_id from scenario_4b where label = 'D')
) from runtime_4b where label = 'riuso';
reset role;
select is(result->>'fiscalStatus', case when label = 'senza riferimento' then 'not_created' else 'linked' end,
  'Completamento legittimo per ' || label)
from scenario_4b where label in ('A','D','senza riferimento') order by label;
select is((select count(*) from scenario_4b where result->>'code' = 'success' and replay =
  jsonb_set(result, '{idempotent}', 'true'::jsonb)), 3::bigint, 'Replay esatto delle tre decisioni');
select is((select result->>'code' from scenario_4b where label = 'riuso'), 'conflict',
  'Lo stesso scontrino non può chiudere un secondo ordine dello stesso paniere');
select is((select reuse_other->>'code' from scenario_4b where label = 'riuso'), 'conflict',
  'Il riuso ha precedenza anche se lo scontrino già assegnato ha articoli differenti');
select is((select count(*) from scenario_4b s join public.customer_orders o on o.id = s.order_id
  join public.customer_order_pos_receipts r on r.order_id = s.order_id and r.outcome = 'completed'
  where s.label in ('A','D','senza riferimento') and o.status = 'completed' and o.status_version = 5
    and r.pos_sale_id is not distinct from case when s.label = 'senza riferimento' then null else s.sale_id end),
  3::bigint, 'Una sola revisione e una ricevuta con il riferimento corretto per ordine');
select is((select o.status || ':' || o.status_version::text from public.customer_orders o
  join scenario_4b s on s.order_id = o.id where s.label = 'riuso'), 'ready:4',
  'Il rifiuto del riuso non avanza lo stato né la versione');
select ok((select snapshot from economic_4b) = (select economics from before_4b),
  'Collegamento e replay non registrano nuove vendite, pagamenti o movimenti');
select * from finish();
rollback;
