begin;
set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(36);
select has_function('public','mobile_catalog_page_v1',
    array['uuid','text','text','text','text','uuid'], 'mobile catalog page v1');
select ok(not has_function_privilege('anon','public.mobile_catalog_page_v1(uuid,text,text,text,text,uuid)','execute'),'no anonymous read');
select ok(has_function_privilege('authenticated','public.mobile_catalog_page_v1(uuid,text,text,text,text,uuid)','execute'),'mobile authenticated grant');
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
insert into public.shop_inventory_sources(shop_inventory_source_id,shop_id,owner_user_id,mapping_state,verified_at)
values ('41000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','01000000-0000-4000-8000-000000000001','mapped',now());
insert into public.inventory_suppliers(id,owner_user_id,shop_id,name)
values ('21000000-0000-4000-8000-000000000001','01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','Terra 876');
insert into public.inventory_categories(id,owner_user_id,shop_id,name)
values ('22000000-0000-4000-8000-000000000001','01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','茶具 765');
insert into public.inventory_products(id,owner_user_id,shop_id,barcode,item_number,product_name,second_product_name,supplier_id,category_id,retail_price)
select ('23000000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,
 '01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001',
 lpad(n::text,6,'0'), case when n=41 then 'LOT-99' end, case when n=41 then U&'CAFE\0301 70%_X' else 'Prodotto' end,
 case when n=41 then '青柠' end,
 case when n=41 then '21000000-0000-4000-8000-000000000001'::uuid end,
 case when n=41 then '22000000-0000-4000-8000-000000000001'::uuid end, 19.5
from generate_series(41,1,-1) n;
insert into public.inventory_products(id,owner_user_id,shop_id,barcode,product_name,deleted_at)
values ('23000000-0000-4000-8000-000000000099','01000000-0000-4000-8000-000000000001','11000000-0000-4000-8000-000000000001','000099','Retired',now()),
       ('23000000-0000-4000-8000-000000000098','01000000-0000-4000-8000-000000000002','11000000-0000-4000-8000-000000000002','000098','Other shop',null);

create function pg_temp.read_page(term text default null, barcode text default null, cursor_code text default null, cursor_id uuid default null)
returns jsonb language sql as $$
 select public.mobile_catalog_page_v1('11000000-0000-4000-8000-000000000001','catalog-device',term,barcode,cursor_code,cursor_id);
$$;
set local role authenticated;
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000001","role":"authenticated"}';
select is(jsonb_array_length(pg_temp.read_page()->'rows'),20,'first page of 20');
select is(pg_temp.read_page()#>>'{rows,0,barcode}','000001','barcode order');
select is(pg_temp.read_page()#>>'{next,barcode}','000020','boundary excludes sentinel');
select is(pg_temp.read_page(null,null,'000020','23000000-0000-4000-8000-000000000020')#>>'{rows,0,barcode}','000021','exclusive cursor');
select is(pg_temp.read_page(null,null,'000040','23000000-0000-4000-8000-000000000040')#>>'{rows,0,barcode}','000041','last row');
select is(pg_temp.read_page(null,'000041')#>>'{rows,0,barcode}','000041','exact outside page');
select is(pg_temp.read_page(null,'41')->'rows','[]'::jsonb,'leading zeroes retained');
select is(pg_temp.read_page(null,'000098')->'rows','[]'::jsonb,'other shop hidden');
select is(pg_temp.read_page(null,'000099')->'rows','[]'::jsonb,'tombstone hidden');
select is(pg_temp.read_page(' café ')#>>'{rows,0,barcode}','000041','NFC');
select is(pg_temp.read_page('cafe')->'rows','[]'::jsonb,'accent meaningful');
select is(pg_temp.read_page('%_')#>>'{rows,0,barcode}','000041','literal symbols');
select is(pg_temp.read_page('青柠')#>>'{rows,0,barcode}','000041','second name');
select is(pg_temp.read_page('lot-99')#>>'{rows,0,barcode}','000041','item');
select is(pg_temp.read_page('876')#>>'{rows,0,barcode}','000041','supplier');
select is(pg_temp.read_page('765')#>>'{rows,0,barcode}','000041','category');
select ok(not (pg_temp.read_page()#>'{rows,0}' ? 'owner_user_id'),'no ownership field');
select throws_ok($$ select pg_temp.read_page(null,null,'000020') $$,'22023',null,'partial cursor refused');
select throws_ok($$ select public.mobile_catalog_page_v1('11000000-0000-4000-8000-000000000001','unknown') $$,'42501',null,'device must be admitted');
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000003","role":"authenticated"}';
select throws_ok($$ select pg_temp.read_page() $$,'42501',null,'viewer refused');
set local request.jwt.claims = '{"sub":"01000000-0000-4000-8000-000000000001","role":"authenticated"}';
select is(pg_temp.read_page('')#>>'{rows,0,barcode}','000001','clear restores first page');
select is(pg_temp.read_page(null,null,'000040','23000000-0000-4000-8000-000000000040')->'next','null'::jsonb,'no cursor after last row');
select is(pg_temp.read_page('茶具')#>>'{rows,0,barcode}','000041','Chinese category');
select is(pg_temp.read_page('青柠')#>'{rows,0,retail_price}',to_jsonb(19.5::numeric),'current price');
select is(pg_temp.read_page()->>'principal_id',auth.uid()::text,'identity of current session');
select throws_ok($$ select pg_temp.read_page('a','000041') $$,'22023',null,'no ambiguous search');
select throws_ok($$ select pg_temp.read_page(repeat('x',1025)) $$,'22023',null,'query bytes bounded');
select throws_ok($$ select public.mobile_catalog_page_v1('11000000-0000-4000-8000-000000000002','catalog-device') $$,'42501',null,'wrong shop rejected');
reset role;
-- A previously admitted long code can be the last item of a page.
insert into public.inventory_products(id,owner_user_id,shop_id,barcode,product_name)
values ('23000000-0000-4000-8000-000000000075','01000000-0000-4000-8000-000000000001',
        '11000000-0000-4000-8000-000000000001','000019'||repeat('茶',90),'Long');
set local role authenticated;
select is(pg_temp.read_page()#>>'{next,barcode}','000019'||repeat('茶',90),'96 UTF-16 units at boundary');
select is(pg_temp.read_page(null,null,pg_temp.read_page()#>>'{next,barcode}',
        (pg_temp.read_page()#>>'{next,id}')::uuid)#>>'{rows,0,barcode}','000020','reuse returned cursor');
select is(pg_temp.read_page(null,'000019'||repeat('茶',90))#>>'{rows,0,product_name}','Long','exact maximum-length code');
reset role;
update public.shop_devices set status='revoked', revoked_at=now() where shop_device_id='31000000-0000-4000-8000-000000000001';
set local role authenticated;
select throws_ok($$ select pg_temp.read_page(null,'000041') $$,'42501',null,'revoked between first page and scan');
select throws_ok($$ select pg_temp.read_page(null,null,'000020','23000000-0000-4000-8000-000000000020') $$,'42501',null,'revoked cursor');
select * from finish();
rollback;
