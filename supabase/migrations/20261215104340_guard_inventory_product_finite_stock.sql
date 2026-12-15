begin;

create or replace function app_private.guard_inventory_product_finite_stock_v1()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  -- Existing legacy rows can still be edited, archived or corrected to a finite value.
  if new.stock_quantity in (
    'NaN'::double precision,
    'Infinity'::double precision,
    '-Infinity'::double precision
  ) and (tg_op = 'INSERT' or new.stock_quantity is distinct from old.stock_quantity) then
    raise exception using
      errcode = '23514',
      message = 'product stock_quantity must be finite';
  end if;

  return new;
end;
$$;

revoke all on function app_private.guard_inventory_product_finite_stock_v1()
  from public, anon, authenticated;

create or replace trigger inventory_products_guard_finite_stock
before insert or update of stock_quantity on public.inventory_products
for each row execute function app_private.guard_inventory_product_finite_stock_v1();

commit;
