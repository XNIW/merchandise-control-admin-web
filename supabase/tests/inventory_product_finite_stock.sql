begin;

set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;

select plan(29);

select has_trigger(
  'public', 'inventory_products', 'inventory_products_guard_finite_stock',
  'the shared product table enforces finite stock on writes'
);

select ok(
  not has_function_privilege('anon', 'app_private.guard_inventory_product_finite_stock_v1()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'app_private.guard_inventory_product_finite_stock_v1()', 'EXECUTE')
  and not (
    select prosecdef from pg_proc
    where oid = 'app_private.guard_inventory_product_finite_stock_v1()'::regprocedure
  ),
  'the trigger adds neither a client-callable helper nor privilege elevation'
);

insert into auth.users (id, email, aud, role, raw_app_meta_data, raw_user_meta_data)
values
  ('69570000-0000-4000-8000-000000000001', 'finite-stock-owner@example.invalid', 'authenticated', 'authenticated', '{}', '{}'),
  ('69570000-0000-4000-8000-000000000002', 'finite-stock-peer@example.invalid', 'authenticated', 'authenticated', '{}', '{}');

update public.profiles set profile_status = 'active'
where profile_id in ('69570000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000002');

insert into public.shops (shop_id, shop_code, shop_name, shop_status, created_by_profile_id)
values
  ('69571000-0000-4000-8000-000000000001', 'FINITE_STOCK', 'Finite stock fixture', 'active', '69570000-0000-4000-8000-000000000001'),
  ('69571000-0000-4000-8000-000000000002', 'FINITE_PEER', 'Finite stock foreign shop', 'active', '69570000-0000-4000-8000-000000000002');

insert into public.shop_members (shop_id, profile_id, role_key, membership_status)
values
  ('69571000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000001', 'shop_owner', 'active'),
  ('69571000-0000-4000-8000-000000000002', '69570000-0000-4000-8000-000000000002', 'shop_owner', 'active');

insert into public.shop_inventory_sources (
  shop_id, owner_user_id, source_kind, mapping_state, verified_at,
  verified_by_profile_id, created_by_profile_id
) values (
  '69571000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000001',
  'mobile_owner', 'mapped', now(), '69570000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000001'
);

insert into public.inventory_products (id, owner_user_id, shop_id, barcode, product_name, stock_quantity)
values (
  '69572000-0000-4000-8000-000000000002', '69570000-0000-4000-8000-000000000002',
  '69571000-0000-4000-8000-000000000002', 'FINITE-PEER', 'Foreign control', 3.125
);

-- Model a pre-migration row without disabling triggers on the product table.
create temporary table pre_guard_stock (
  id integer primary key,
  stock_quantity double precision,
  product_name text,
  deleted_at timestamptz
) on commit drop;
insert into pre_guard_stock values (1, 'NaN', 'Legacy A', null), (2, 'Infinity', 'Legacy B', null);
grant select, update on pre_guard_stock to authenticated;
create trigger pre_guard_stock_finite
before insert or update of stock_quantity on pre_guard_stock
for each row execute function app_private.guard_inventory_product_finite_stock_v1();

set local role authenticated;
set local request.jwt.claims = '{"sub":"69570000-0000-4000-8000-000000000001","role":"authenticated"}';

select lives_ok($$
  insert into public.inventory_products (id, owner_user_id, shop_id, barcode, product_name, stock_quantity)
  values (
    '69572000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000001',
    '69571000-0000-4000-8000-000000000001', 'FINITE-OWNER', 'Owner control', null
  )
$$, 'an authenticated owner can insert NULL stock');

select is(
  (select stock_quantity from public.inventory_products where id = '69572000-0000-4000-8000-000000000001'),
  null::double precision,
  'SQL NULL remains NULL'
);

select throws_ok(
  format($sql$
    insert into public.inventory_products (id, owner_user_id, shop_id, barcode, product_name, stock_quantity)
    values (
      %L, '69570000-0000-4000-8000-000000000001', '69571000-0000-4000-8000-000000000001',
      %L, 'Invalid stock', %L::double precision
    )
  $sql$, product_id, barcode, quantity),
  '23514', 'product stock_quantity must be finite', 'INSERT rejects ' || quantity
)
from (values
  ('69573000-0000-4000-8000-000000000001', 'INVALID-NAN', 'NaN'),
  ('69573000-0000-4000-8000-000000000002', 'INVALID-INF', 'Infinity'),
  ('69573000-0000-4000-8000-000000000003', 'INVALID-NEG-INF', '-Infinity')
) as invalid(product_id, barcode, quantity);

select throws_ok(
  format($sql$
    update public.inventory_products
    set stock_quantity = %L::double precision
    where id = '69572000-0000-4000-8000-000000000001'
  $sql$, quantity),
  '23514', 'product stock_quantity must be finite', 'UPDATE rejects ' || quantity
)
from (values ('NaN'), ('Infinity'), ('-Infinity')) as invalid(quantity);

select is(
  public.shop_catalog_create_product_with_sync(
    '69571000-0000-4000-8000-000000000001', 'INVALID-RPC',
    p_product_name => 'Invalid Admin stock', p_stock_quantity => 'NaN'::double precision
  )->>'code',
  'db_failure',
  'the canonical Admin create RPC reports its normal failure for rejected storage'
);

select is(
  public.shop_catalog_create_product_with_sync(
    '69571000-0000-4000-8000-000000000001', 'FINITE-RPC',
    p_product_name => 'Valid Admin stock', p_stock_quantity => 6.125
  )->>'code',
  'success',
  'the same actor can create a product with finite stock through the Admin RPC'
);

select lives_ok($$
  update public.inventory_products set stock_quantity = 8.375
  where id = '69572000-0000-4000-8000-000000000001'
$$, 'the owner can update to fractional stock');

select is(
  (select stock_quantity from public.inventory_products where id = '69572000-0000-4000-8000-000000000001'),
  8.375::double precision,
  'fractional stock remains exact'
);

select lives_ok($$
  update public.inventory_products set stock_quantity = -2.125
  where id = '69572000-0000-4000-8000-000000000001'
$$, 'finite negative stock still follows the existing direct writer policy');

select is(
  (select stock_quantity from public.inventory_products where id = '69572000-0000-4000-8000-000000000001'),
  -2.125::double precision,
  'the trigger does not coerce finite negative quantities'
);

select lives_ok($$
  update public.inventory_products set stock_quantity = 8.375
  where id = '69572000-0000-4000-8000-000000000001'
$$, 'the owner can return to positive stock');

select lives_ok($$
  insert into public.inventory_products (id, owner_user_id, shop_id, barcode, product_name, stock_quantity)
  values (
    '69572000-0000-4000-8000-000000000001', '69570000-0000-4000-8000-000000000001',
    '69571000-0000-4000-8000-000000000001', 'FINITE-OWNER', 'Owner control', 8.375
  ) on conflict (id) do update set stock_quantity = excluded.stock_quantity
$$, 'a mobile-style finite upsert can replay the same row');

select is_empty($$
  select id from public.inventory_products where id = '69572000-0000-4000-8000-000000000002'
$$, 'the other shop remains invisible to this owner');

select is_empty($$
  update public.inventory_products set stock_quantity = 10
  where id = '69572000-0000-4000-8000-000000000002' returning id
$$, 'the other shop remains unwritable to this owner');

select lives_ok($$ update pre_guard_stock set product_name = 'Metadata revised' where id = 1 $$,
  'existing non-finite stock does not block unrelated edits');

select lives_ok($$ update pre_guard_stock set stock_quantity = 'NaN' where id = 1 $$,
  'replaying an unchanged legacy stock value as an update does not create a new violation');

select throws_ok($$ update pre_guard_stock set stock_quantity = '-Infinity' where id = 1 $$,
  '23514', 'product stock_quantity must be finite', 'changing legacy stock to a different non-finite value is rejected');

select lives_ok($$ update pre_guard_stock set deleted_at = now() where id = 1 $$,
  'the guard does not prevent archiving an existing non-finite row');

select lives_ok($$ update pre_guard_stock set stock_quantity = 3.125 where id = 2 $$,
  'existing non-finite stock can be corrected to a finite fraction');

select is((select stock_quantity from pre_guard_stock where id = 2), 3.125::double precision,
  'legacy correction persists the finite value');

reset role;

select is(
  (select count(*) from public.sync_events where shop_id = '69571000-0000-4000-8000-000000000001'
    and entity_ids @> '{"product_ids":["69572000-0000-4000-8000-000000000001"]}'),
  4::bigint,
  'only the insert and three genuine stock changes emit catalog events'
);

select is_empty($$
  select id from public.inventory_products where shop_id = '69571000-0000-4000-8000-000000000001'
    and barcode like 'INVALID-%'
$$, 'rejected writes leave no malformed rows behind');

select is(
  (select stock_quantity from public.inventory_products where id = '69572000-0000-4000-8000-000000000002'),
  3.125::double precision,
  'foreign stock stays unchanged'
);

select * from finish();

rollback;
