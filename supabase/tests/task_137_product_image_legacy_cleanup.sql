begin;

set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(12);

insert into auth.users (
  instance_id, id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
  created_at, updated_at
)
values
  ('00000000-0000-0000-0000-000000000000', '71000000-0000-4000-8000-000000000137',
   'authenticated', 'authenticated', 'image-legacy-cleanup-owner@example.invalid', '{}', '{}', now(), now()),
  ('00000000-0000-0000-0000-000000000000', '71000000-0000-4000-8000-000000000237',
   'authenticated', 'authenticated', 'image-legacy-cleanup-outside@example.invalid', '{}', '{}', now(), now());

insert into public.profiles (profile_id, display_name, profile_status)
values
  ('71000000-0000-4000-8000-000000000137', 'Mapped image cleanup owner', 'active'),
  ('71000000-0000-4000-8000-000000000237', 'Outside image cleanup owner', 'active')
on conflict (profile_id) do update
set profile_status = excluded.profile_status;

insert into public.shops (shop_id, shop_code, shop_name, shop_status)
values
  ('72000000-0000-4000-8000-000000000137', 'IMAGECLEANUP137A', 'Mapped image cleanup shop', 'active'),
  ('72000000-0000-4000-8000-000000000237', 'IMAGECLEANUP137B', 'Other image cleanup shop', 'active');

insert into public.shop_members (profile_id, shop_id, role_key, membership_status)
values
  ('71000000-0000-4000-8000-000000000137', '72000000-0000-4000-8000-000000000137', 'shop_owner', 'active'),
  ('71000000-0000-4000-8000-000000000237', '72000000-0000-4000-8000-000000000237', 'shop_owner', 'active');

insert into public.shop_inventory_sources (
  shop_id, owner_user_id, mapping_state, verified_at, verified_by_profile_id
)
values (
  '72000000-0000-4000-8000-000000000137', '71000000-0000-4000-8000-000000000137',
  'mapped', now(), '71000000-0000-4000-8000-000000000137'
);

insert into public.inventory_products (id, owner_user_id, item_number, barcode, product_name)
values (
  '73000000-0000-4000-8000-000000000137', '71000000-0000-4000-8000-000000000137',
  'IMAGECLEANUP137', 'IMAGECLEANUP137', 'Mapped legacy without a shop column'
);

insert into public.inventory_product_image_versions (
  id, shop_id, product_id, status, main_path, thumb_path,
  expected_main_sha256, expected_main_bytes, expected_main_width, expected_main_height,
  expected_thumb_sha256, expected_thumb_bytes, expected_thumb_width, expected_thumb_height,
  requested_by_profile_id, actor_kind, cleanup_status
)
select fixture.id, fixture.shop_id, fixture.product_id, 'failed',
  format('shops/%s/products/%s/primary/%s/main.jpg', fixture.shop_id, fixture.product_id, fixture.id),
  format('shops/%s/products/%s/primary/%s/thumb.jpg', fixture.shop_id, fixture.product_id, fixture.id),
  repeat('a',64), 1000, 100, 100, repeat('b',64), 600, 40, 40,
  '71000000-0000-4000-8000-000000000137', 'personal_account', 'pending'
from (
  select version_id::uuid as id, '72000000-0000-4000-8000-000000000137'::uuid as shop_id,
    '73000000-0000-4000-8000-000000000137'::uuid as product_id
  from unnest(array[
    '74000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000237',
    '74000000-0000-4000-8000-000000000337'
  ]) as ids(version_id)
) fixture;

select ok(
  has_function_privilege('service_role', 'public.product_image_record_cleanup(uuid,text,uuid,uuid,uuid,boolean,text,text)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public.product_image_record_cleanup(uuid,text,uuid,uuid,uuid,boolean,text,text)', 'EXECUTE')
    and not has_function_privilege('anon', 'public.product_image_record_cleanup(uuid,text,uuid,uuid,uuid,boolean,text,text)', 'EXECUTE'),
  'cleanup recording remains server-only'
);

select throws_ok(
  $$update public.shop_inventory_sources
    set verified_at = null where shop_id = '72000000-0000-4000-8000-000000000137'$$,
  '22023', 'active catalog mapping must be verified',
  'an active image cleanup mapping cannot be made unverified'
);
select throws_ok(
  $$insert into public.shop_inventory_sources (shop_id, mapping_state)
    values ('72000000-0000-4000-8000-000000000137', 'not_configured')$$,
  '55000', 'unresolved source cannot coexist with verified catalog mapping',
  'an unresolved source cannot be added alongside the cleanup mapping'
);

set local role authenticated;
select set_config('request.jwt.claims', '{"role":"authenticated","sub":"71000000-0000-4000-8000-000000000237"}', true);
select is(
  (select count(*) from public.inventory_products where id = '73000000-0000-4000-8000-000000000137'),
  0::bigint, 'another shop owner cannot read the mapped legacy product through RLS'
);
select set_config('request.jwt.claims', '{"role":"authenticated","sub":"71000000-0000-4000-8000-000000000137"}', true);
select is(
  (select count(*) from public.inventory_products where id = '73000000-0000-4000-8000-000000000137'),
  1::bigint, 'the authorized owner can read the legacy product through RLS'
);

set local role service_role;
select set_config('request.jwt.claims', '{"role":"service_role"}', true);

select is(
  public.product_image_record_cleanup(
    '71000000-0000-4000-8000-000000000237', 'personal_account',
    '72000000-0000-4000-8000-000000000237', '73000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000137', true
  )->>'code',
  'invalid_state_or_not_found', 'service caller cannot record another shop version'
);
select is(
  public.product_image_record_cleanup(
    '71000000-0000-4000-8000-000000000137', 'personal_account',
    '72000000-0000-4000-8000-000000000137', '73000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000437', true
  )->>'code',
  'invalid_state_or_not_found', 'valid shop mapping does not authorize an unknown version'
);
select is(
  public.product_image_record_cleanup(
    '71000000-0000-4000-8000-000000000137', 'personal_account',
    '72000000-0000-4000-8000-000000000137', '73000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000137', true
  )->>'cleanup_status',
  'complete', 'mapped legacy row records successful cleanup without a shop column'
);

set local role postgres;
update public.inventory_products
set deleted_at = now()
where id = '73000000-0000-4000-8000-000000000137';

set local role service_role;
select is(
  public.product_image_record_cleanup(
    '71000000-0000-4000-8000-000000000137', 'personal_account',
    '72000000-0000-4000-8000-000000000137', '73000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000237', true
  )->>'cleanup_status',
  'complete', 'a tombstoned mapped product can still record cleanup of its existing version'
);

set local role postgres;
update public.shop_inventory_sources
set disabled_at = now()
where shop_id = '72000000-0000-4000-8000-000000000137';

set local role service_role;
select is(
  public.product_image_record_cleanup(
    '71000000-0000-4000-8000-000000000137', 'personal_account',
    '72000000-0000-4000-8000-000000000137', '73000000-0000-4000-8000-000000000137',
    '74000000-0000-4000-8000-000000000337', true
  )->>'code',
  'invalid_state_or_not_found', 'disabled mapping cannot record cleanup'
);

set local role postgres;
select is(
  (select count(*) from public.inventory_product_image_versions
    where product_id = '73000000-0000-4000-8000-000000000137'
      and cleanup_status = 'complete' and cleanup_attempts = 1),
  2::bigint, 'only in-scope cleanups recorded their attempts'
);
select ok(
  (select cleanup_status = 'pending' and cleanup_attempts = 0
    from public.inventory_product_image_versions
    where id = '74000000-0000-4000-8000-000000000337'),
  'rejected cleanup does not mutate the version'
);

select * from finish();
rollback;
