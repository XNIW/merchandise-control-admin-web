begin;
set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(38);
insert into auth.users(instance_id,id,aud,role,email,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
select '00000000-0000-0000-0000-000000000000', ('01000000-0000-4000-8000-00000000000'||n)::uuid,
 'authenticated','authenticated','catalog-'||n||'@example.invalid','{}','{}',now(),now() from generate_series(1,3) n;
insert into public.profiles(profile_id,display_name,profile_status)
select ('01000000-0000-4000-8000-00000000000'||n)::uuid,'Catalog '||n,'active' from generate_series(1,3) n
on conflict(profile_id) do update set profile_status='active';
insert into public.shops(shop_id,shop_code,shop_name,shop_status)
values ('11000000-0000-4000-8000-000000000001','CAT901A','Catalog A','active'),
       ('11000000-0000-4000-8000-000000000002','CAT901B','Catalog B','active');
insert into public.shop_members(profile_id,shop_id,role_key,membership_status) values
 ('01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','shop_owner','active'),
 ('01000000-0000-4000-8000-000000000002','11000000-0000-4000-8000-000000000002','shop_owner','active'),
 ('01000000-0000-4000-8000-000000000003','11000000-0000-4000-8000-000000000001','viewer','active');

insert into public.shop_devices(shop_device_id,shop_id,device_identifier,device_type,display_name,status)
values ('31000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','catalog-device','mobile','Mobile','active');
insert into public.inventory_products(id,owner_user_id,shop_id,barcode,product_name,retail_price)
values ('23000000-0000-4000-8000-000000000001','01000000-0000-4000-8000-000000000001',
        '11000000-0000-4000-8000-000000000001','000123456','Catalog test',1200);
create function pg_temp.apply_price(n integer, revision timestamptz, body jsonb)
returns jsonb language sql as $$
 select public.mobile_catalog_apply_product_v1(
    ('32000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid,
    '01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001',
    '23000000-0000-4000-8000-000000000001','catalog-device',revision,'2026-12-25 01:15:10.123+01',body);
$$;

select ok(not has_function_privilege('anon','public.mobile_catalog_apply_product_v1(uuid,uuid,uuid,uuid,text,timestamptz,timestamptz,jsonb)','execute'),'no anonymous writes');
select ok(not has_table_privilege('authenticated','app_private.mobile_product_receipts_v1','select'),'no direct receipt lookup');
select ok(not has_table_privilege('authenticated','app_private.mobile_applied_prices_v1','insert'),'no direct ledger writes');

set local role authenticated;
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000001","role":"authenticated"}';
create temporary table revisions as select updated_at as v0 from public.inventory_products
  where id='23000000-0000-4000-8000-000000000001';
create temporary table original as select pg_temp.apply_price(1,v0,'{"retail_price":1650,"stock_quantity":4.125}') as receipt from revisions;
select is((select receipt->>'status' from original),'applied','first price accepted');
select is((select receipt#>>'{product,stock_quantity}' from original),'4.125','quantity in receipt');
select is((select pg_temp.apply_price(2,v0,'{"retail_price":1850}')->>'status' from revisions),'stale','stale attempt recorded');
select is((select pg_temp.apply_price(3,(receipt#>>'{product,updated_at}')::timestamptz,'{"retail_price":1850}')->>'status' from original),'applied','new version accepted');
select is((select pg_temp.apply_price(1,v0,'{"stock_quantity":4.125,"retail_price":1650}') from revisions),
          (select receipt from original),'replay returns original result after colleague edit');
select is((select retail_price from public.inventory_products where barcode='000123456'),1850::double precision,'replay preserves later version');
select is((select count(*) from public.inventory_product_prices where product_id='23000000-0000-4000-8000-000000000001'),1::bigint,'legacy projection remains unique');
select is((select effective_at from public.inventory_product_prices where product_id='23000000-0000-4000-8000-000000000001'),'2026-12-25 00:15:10','UTC seconds without shifting');
select is((select array_agg(price order by ordinal) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),
  array[1650,1850]::double precision[],'one entry per accepted change, in order');
select throws_ok($q$select pg_temp.apply_price(1,v0,'{"retail_price":900}') from revisions$q$,
  '22023','mobile_catalog_operation_reused','inconsistent operation rejected');
select throws_ok($q$select pg_temp.apply_price(4,v0,'{"deleted_at":null}') from revisions$q$,
  '22023','mobile_catalog_invalid_field','unrecognized mask rejected');
select throws_ok($q$select pg_temp.apply_price(5,updated_at,'{"retail_price":-1}') from public.inventory_products where barcode='000123456'$q$,
  '22023','mobile_catalog_invalid_price','negative price rejected');
select is((select pg_temp.apply_price(6,updated_at,'{"retail_price":1850}')->>'status'
  from public.inventory_products where barcode='000123456'),'applied','unchanged confirmation has receipt');
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),2::bigint,'unchanged confirmation does not append');
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000002","role":"authenticated"}';
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),0::bigint,'foreign shop invisible');
select throws_ok($q$select pg_temp.apply_price(1,v0,'{"retail_price":1650,"stock_quantity":4.125}') from revisions$q$,
  '42501','mobile_catalog_forbidden','foreign replay rejected');
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000003","role":"authenticated"}';
select throws_ok($q$select pg_temp.apply_price(7,v0,'{"retail_price":1500}') from revisions$q$,
  '42501','mobile_catalog_forbidden','viewer cannot write');
reset role;
select is((select count(*) from app_private.mobile_product_receipts_v1 where product_id='23000000-0000-4000-8000-000000000001'),4::bigint,'exactly four durable decisions');
select is((select count(*) from app_private.mobile_applied_prices_v1 where product_id='23000000-0000-4000-8000-000000000001' and projected),1::bigint,'one legacy link');
select ok(exists(select 1 from public.sync_events where shop_id='11000000-0000-4000-8000-000000000001' and domain='prices'),'price trigger remains active');
set local role authenticated;
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000001","role":"authenticated"}';
select ok(public.mobile_catalog_product_contract_v1('11000000-0000-4000-8000-000000000001','catalog-device'),'contract available for writer');
select ok(not public.mobile_catalog_product_contract_v1('11000000-0000-4000-8000-000000000002','catalog-device'),'no permission for a second shop');
select is((select pg_temp.apply_price(2,v0,'{"retail_price":1850}')->>'status' from revisions),'stale','replay remembers stale result');
select throws_ok($q$select pg_temp.apply_price(1,updated_at,'{"retail_price":1650,"stock_quantity":4.125}')
  from public.inventory_products where barcode='000123456'$q$,
  '22023','mobile_catalog_operation_reused','different expected version rejected');
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device',
  (select max(ordinal) from public.mobile_catalog_applied_prices_v1(
    '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')))),1::bigint,'exclusive history cursor');
reset role;

select is((select array_agg(price) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device',null,true)),
  array[1850]::double precision[],'extra page adds only the same-second entry');

-- Simulate a failure after the product UPDATE and trigger execution.
create function pg_temp.reject_history() returns trigger language plpgsql as $$
begin
  raise exception 'test_history_rejected';
end;
$$;
create trigger reject_history before insert on app_private.mobile_applied_prices_v1
  for each row execute function pg_temp.reject_history();
set local role authenticated;
select throws_ok($q$select pg_temp.apply_price(10,updated_at,'{"retail_price":1950}')
  from public.inventory_products where barcode='000123456'$q$,
  'P0001','test_history_rejected','failure is propagated');
reset role;
select is((select retail_price from public.inventory_products where barcode='000123456'),1850::double precision,'no partial product write');
select ok(not exists (select from app_private.mobile_product_receipts_v1 where operation_id='32000000-0000-4000-8000-000000000010'),'no partial receipt');
drop trigger reject_history on app_private.mobile_applied_prices_v1;
update public.shop_devices set status='revoked', revoked_at=now()
 where shop_device_id='31000000-0000-4000-8000-000000000001';
set local role authenticated;
select ok(not public.mobile_catalog_product_contract_v1('11000000-0000-4000-8000-000000000001','catalog-device'),'device revocation disables contract');
select throws_ok($q$select pg_temp.apply_price(1,v0,'{"retail_price":1650,"stock_quantity":4.125}') from revisions$q$,
  '42501','mobile_catalog_forbidden','revoked device cannot replay');
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),
  0::bigint,'revoked device cannot read history');
reset role;
update public.shop_devices set status='active', revoked_at=null
 where shop_device_id='31000000-0000-4000-8000-000000000001';
update public.shops set shop_status='suspended',suspended_at=now(),
 suspended_by_profile_id='01000000-0000-4000-8000-000000000001' where shop_code='CAT901A';
set local role authenticated;
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),
  0::bigint,'suspended shop cannot read history');
reset role;
update public.shops set shop_status='active',suspended_at=null,suspended_by_profile_id=null
 where shop_code='CAT901A';
update public.profiles set profile_status='disabled',disabled_at=now() where profile_id='01000000-0000-4000-8000-000000000001';
set local role authenticated;
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000001","role":"authenticated"}';
select throws_ok($q$select pg_temp.apply_price(1,v0,'{"retail_price":1650,"stock_quantity":4.125}') from revisions$q$,
  '42501','mobile_catalog_forbidden','revoked account cannot replay');
select is((select count(*) from public.mobile_catalog_applied_prices_v1(
  '11000000-0000-4000-8000-000000000001','23000000-0000-4000-8000-000000000001','catalog-device')),
  0::bigint,'disabled profile cannot read history');
select * from finish();
rollback;
