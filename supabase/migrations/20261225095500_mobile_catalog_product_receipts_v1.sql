begin;

-- Keep the existing unique key and second-precision recovery protocol. One legacy
-- row per second can be projected. The ledger also represents concurrent changes
-- which share that second. Never re-date or overwrite a legacy row.
create table app_private.mobile_product_receipts_v1 (
  operation_id uuid primary key,
  owner_user_id uuid not null references auth.users(id) on delete cascade,
  shop_id uuid not null references public.shops(shop_id) on delete cascade,
  product_id uuid not null references public.inventory_products(id) on delete cascade,
  device_id text not null,
  expected_at timestamptz not null,
  effective_at timestamptz not null,
  patch jsonb not null,
  response jsonb not null,
  recorded_at timestamptz not null default clock_timestamp()
);
create index mobile_product_receipts_scope_v1 on app_private.mobile_product_receipts_v1
  (shop_id, product_id, owner_user_id);
create index mobile_product_receipts_product_v1 on app_private.mobile_product_receipts_v1(product_id);
create index mobile_product_receipts_owner_v1 on app_private.mobile_product_receipts_v1(owner_user_id);

create table app_private.mobile_applied_prices_v1 (
  ordinal bigint not null check (ordinal > 0),
  operation_id uuid not null references app_private.mobile_product_receipts_v1(operation_id) on delete cascade,
  id uuid not null unique,
  product_id uuid not null references public.inventory_products(id) on delete cascade,
  type text not null check (type in ('PURCHASE','RETAIL')),
  price double precision not null check (app_private.sync_price_value_is_canonical_v1(price)),
  effective_at timestamptz not null,
  accepted_at timestamptz not null,
  projected boolean not null,
  primary key (product_id, ordinal),
  unique (operation_id, type)
);
create index mobile_applied_prices_extra_v1 on app_private.mobile_applied_prices_v1(product_id, ordinal desc)
  where not projected;

alter table app_private.mobile_product_receipts_v1 enable row level security;
alter table app_private.mobile_applied_prices_v1 enable row level security;
revoke all on app_private.mobile_product_receipts_v1, app_private.mobile_applied_prices_v1
  from public, anon, authenticated, service_role;

-- A read-only probe lets the app retain a proposal on an older backend.
-- Authorization is checked again inside the write transaction.
create function public.mobile_catalog_product_contract_v1(p_shop uuid, p_device text)
returns boolean language sql stable security definer
set search_path = pg_catalog, pg_temp
as $$
  select p_shop is not null and auth.uid() is not null
    and app_private.is_shop_catalog_row_write_allowed(auth.uid(), p_shop)
    and exists (select 1 from public.shop_devices d where d.shop_id=p_shop
      and d.device_identifier=p_device and d.status='active');
$$;
revoke all on function public.mobile_catalog_product_contract_v1(uuid,text)
  from public, anon, authenticated, service_role;
grant execute on function public.mobile_catalog_product_contract_v1(uuid,text) to authenticated;

create function public.mobile_catalog_apply_product_v1(
  p_operation uuid, p_owner uuid, p_shop uuid, p_product uuid,
  p_device text, p_expected timestamptz, p_effective timestamptz, p_patch jsonb
) returns jsonb
language plpgsql volatile security definer
set search_path = pg_catalog, pg_temp
set timezone = 'UTC'
as $$
declare
  previous app_private.mobile_product_receipts_v1;
  before_row public.inventory_products;
  desired public.inventory_products;
  actual public.inventory_products;
  result jsonb;
  changed record;
  price_id uuid;
  projected boolean;
  effective_text text;
  accepted_at timestamptz;
  k text;
begin
  if p_owner is null or auth.uid() is distinct from p_owner or p_shop is null
    or not app_private.is_shop_catalog_row_write_allowed(p_owner, p_shop) then
    raise insufficient_privilege using message = 'mobile_catalog_forbidden';
  end if;
  if p_operation is null or p_product is null or not coalesce(isfinite(p_expected),false)
    or not coalesce(isfinite(p_effective),false)
    or extract(year from p_effective) not between 1 and 9999
    or jsonb_typeof(p_patch) is distinct from 'object' or p_patch = '{}'::jsonb
    or octet_length(p_patch::text) > 32768 then
    raise invalid_parameter_value using message = 'mobile_catalog_invalid_intent';
  end if;
  for k in select jsonb_object_keys(p_patch) loop
    if not (case
      when k in ('stock_quantity','purchase_price','retail_price') then
        jsonb_typeof(p_patch->k) in ('number','null')
      when k = 'barcode' then jsonb_typeof(p_patch->k) = 'string'
      when k in ('product_name','second_product_name','item_number','category_id','supplier_id') then
        jsonb_typeof(p_patch->k) in ('string','null')
      else false end) then
      raise invalid_parameter_value using message = 'mobile_catalog_invalid_field';
    end if;
  end loop;

  -- Pin authorization through commit, including replay. Match the direct
  -- mobile write policy. A previous operation never confers present access.
  perform 1 from public.profiles p
    join public.shop_members m on m.profile_id = p.profile_id
    join public.shops s on s.shop_id = m.shop_id
    join public.shop_devices d on d.shop_id = s.shop_id
    where d.device_identifier = p_device and d.status = 'active'
      and p.profile_id = p_owner and p.profile_status = 'active'
      and m.shop_id = p_shop and m.membership_status = 'active'
      and m.role_key in ('shop_owner','shop_manager') and s.shop_status = 'active'
    for share of p,m,s,d;
  if not found then
    raise insufficient_privilege using message = 'mobile_catalog_forbidden';
  end if;
  perform app_private.lock_catalog_scope_pair_v1(p_shop,p_owner);
  select * into before_row from public.inventory_products
    where id = p_product and shop_id = p_shop and owner_user_id = p_owner for update;
  if not found then
    raise insufficient_privilege using message = 'mobile_catalog_forbidden';
  end if;
  select * into previous from app_private.mobile_product_receipts_v1 where operation_id = p_operation;
  if found then
    if (previous.owner_user_id, previous.shop_id, previous.product_id,
        previous.device_id, previous.expected_at, previous.effective_at, previous.patch)
      is distinct from (p_owner, p_shop, p_product, p_device, p_expected, p_effective, p_patch) then
      raise invalid_parameter_value using message = 'mobile_catalog_operation_reused';
    end if;
    return previous.response;
  end if;

  result := jsonb_build_object('operation_id',p_operation,'owner_user_id',p_owner,
    'shop_id',p_shop,'product_id',p_product,'device_id',p_device,'expected_at',p_expected,
    'effective_at',p_effective,'patch',p_patch);
  if before_row.deleted_at is not null or before_row.updated_at is distinct from p_expected then
    result := result || '{"status":"stale"}'::jsonb;
  else
    desired := jsonb_populate_record(before_row,p_patch);
    foreach k in array array['purchase_price','retail_price'] loop
      if p_patch->>k is not null and (
          not app_private.sync_price_value_is_canonical_v1((p_patch->>k)::double precision)
          or (p_patch->>k)::numeric <> round((p_patch->>k)::numeric,3)) then
        raise invalid_parameter_value using message = 'mobile_catalog_invalid_price';
      end if;
    end loop;
    update public.inventory_products set
      barcode=desired.barcode, item_number=desired.item_number,
      product_name=desired.product_name, second_product_name=desired.second_product_name,
      category_id=desired.category_id, supplier_id=desired.supplier_id,
      purchase_price=desired.purchase_price, retail_price=desired.retail_price,
      stock_quantity=desired.stock_quantity
      where id=p_product and shop_id=p_shop and owner_user_id=p_owner
        and deleted_at is null and updated_at=p_expected
      returning * into strict actual;
    if not (to_jsonb(actual) @> (p_patch - array['category_id','supplier_id']))
        or actual.category_id is distinct from desired.category_id
        or actual.supplier_id is distinct from desired.supplier_id or
        (actual is distinct from before_row and actual.updated_at <= p_expected) then
      raise exception using errcode='40001', message='mobile_catalog_unconfirmed_write';
    end if;
    result := result || jsonb_build_object('status','applied','product',to_jsonb(actual));
  end if;

  insert into app_private.mobile_product_receipts_v1(operation_id,owner_user_id,shop_id,
    product_id,device_id,expected_at,effective_at,patch,response)
    values(p_operation,p_owner,p_shop,p_product,p_device,p_expected,p_effective,p_patch,result);
  if result->>'status' = 'applied' then
    effective_text := to_char(p_effective,'YYYY-MM-DD HH24:MI:SS');
    accepted_at := clock_timestamp();
    for changed in
      select * from (values
        ('PURCHASE',before_row.purchase_price,actual.purchase_price),
        ('RETAIL',before_row.retail_price,actual.retail_price)
      ) as changes(kind,old_price,new_price)
      where new_price is not null and new_price is distinct from old_price
    loop
      price_id := gen_random_uuid();
      select not exists (
        select 1 from public.inventory_product_prices
        where owner_user_id=p_owner and product_id=p_product and type=changed.kind
          and effective_at=effective_text
      ) into projected;
      if projected then
        insert into public.inventory_product_prices
          (id,owner_user_id,shop_id,product_id,type,price,effective_at,source,created_at)
          values(price_id,p_owner,p_shop,p_product,changed.kind,changed.new_price,
            effective_text,'MANUAL',to_char(accepted_at,'YYYY-MM-DD HH24:MI:SS'));
      end if;
      -- The product lock serializes this product only. The cursor reveals
      -- nothing about the activity of other products or shops.
      insert into app_private.mobile_applied_prices_v1
        (ordinal,operation_id,id,product_id,type,price,effective_at,accepted_at,projected)
        values ((select coalesce(max(h.ordinal),0)+1
                 from app_private.mobile_applied_prices_v1 h where h.product_id=p_product),
                p_operation,price_id,p_product,changed.kind,changed.new_price,
                p_effective,accepted_at,projected);
    end loop;
  end if;
  return result;
end;
$$;
revoke all on function public.mobile_catalog_apply_product_v1(uuid,uuid,uuid,uuid,text,timestamptz,timestamptz,jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.mobile_catalog_apply_product_v1(uuid,uuid,uuid,uuid,text,timestamptz,timestamptz,jsonb)
  to authenticated;

-- Page the additional history of a single product. Projected rows carry their
-- original id, so combining this page with the legacy history is lossless.
create function public.mobile_catalog_applied_prices_v1(
  p_shop uuid, p_product uuid, p_device text, p_before bigint default null, p_only_extra boolean default false
) returns table (
  ordinal bigint, operation_id uuid, id uuid, shop_id uuid, product_id uuid, type text,
  price double precision, effective_at timestamptz, accepted_at timestamptz, projected boolean
)
language sql stable security definer
set search_path = pg_catalog, pg_temp
set timezone = 'UTC'
as $$
  select h.ordinal, h.operation_id, h.id, r.shop_id, h.product_id, h.type,
    h.price, h.effective_at, h.accepted_at, h.projected
    from app_private.mobile_applied_prices_v1 h
    join app_private.mobile_product_receipts_v1 r on r.operation_id=h.operation_id
    join public.inventory_products p on p.id=h.product_id
    where p.id=p_product and p.shop_id=p_shop and p.owner_user_id=r.owner_user_id
      and r.product_id=p_product and r.shop_id=p_shop
      and auth.uid() is not null and app_private.is_active_shop_member(p_shop)
      and exists (select 1 from public.profiles u where u.profile_id=auth.uid() and u.profile_status='active')
      and exists (select 1 from public.shops s where s.shop_id=p_shop and s.shop_status='active')
      and exists (select 1 from public.shop_devices d where d.shop_id=p_shop
        and d.device_identifier=p_device and d.status='active')
      and (not p_only_extra or not h.projected)
      and (p_before is null or h.ordinal < p_before)
    order by h.ordinal desc limit 100;
$$;
revoke all on function public.mobile_catalog_applied_prices_v1(uuid,uuid,text,bigint,boolean)
  from public, anon, authenticated, service_role;
grant execute on function public.mobile_catalog_applied_prices_v1(uuid,uuid,text,bigint,boolean)
  to authenticated;

notify pgrst, 'reload schema';
commit;
