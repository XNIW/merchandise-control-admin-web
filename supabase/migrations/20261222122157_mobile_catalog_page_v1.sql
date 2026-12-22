-- A read-only preview. Never writes a watermark, inventory row, receipt or device state.
create function public.mobile_catalog_page_v1(
    p_shop_id uuid,
    p_device_identifier text,
    p_query text default null,
    p_barcode text default null,
    p_after_barcode text default null,
    p_after_id uuid default null
) returns jsonb
language plpgsql volatile security definer
set search_path = pg_catalog
set statement_timeout = '5s'
as $function$
declare
    scope record;
    needle text;
    result jsonb;
begin
    if octet_length(p_query) > 1024
        or (p_after_id is null) <> (p_after_barcode is null)
        or (p_barcode is not null and
            (p_query is not null or p_after_id is not null or btrim(p_barcode) = '')) then
        raise exception 'invalid_catalog_request' using errcode = '22023';
    end if;

    -- Reuse the canonical recovery reader's user, membership, device and inventory fences.
    -- The mapping is resolved on each call, including pagination and exact lookups.
    select * into strict scope
    from app_private.resolve_shop_sync_recovery_read_scope_v1(p_shop_id, p_device_identifier);
    needle := nullif(normalize(lower(btrim(p_query, E' \n\r\t')), NFC), '');

    with matches as materialized (
        select p.id, p.barcode, p.item_number, p.product_name, p.second_product_name,
               s.name as supplier_name, c.name as category_name, p.purchase_price, p.retail_price,
               p.stock_quantity, p.updated_at
        from public.inventory_products p
        left join public.inventory_suppliers s on s.id = p.supplier_id and s.deleted_at is null
            and (s.shop_id = p_shop_id or (s.shop_id is null and s.owner_user_id = scope.mapped_owner_id))
        left join public.inventory_categories c on c.id = p.category_id and c.deleted_at is null
            and (c.shop_id = p_shop_id or (c.shop_id is null and c.owner_user_id = scope.mapped_owner_id))
        where (p.shop_id = p_shop_id or (p.shop_id is null and p.owner_user_id = scope.mapped_owner_id))
          and p.deleted_at is null
          and (p_barcode is null or p.barcode collate "C" = p_barcode collate "C")
          and (p_after_id is null or (p.barcode collate "C", p.id) > (p_after_barcode collate "C", p_after_id))
          and (needle is null or exists (
              select 1 from unnest(array[p.barcode, p.item_number, p.product_name,
                              p.second_product_name, s.name, c.name]) as field(value)
              where strpos(normalize(lower(field.value), NFC), needle) > 0
          ))
        order by p.barcode collate "C", p.id
        limit case when p_barcode is null then 21 else 2 end
    ), page as (
        select * from matches order by barcode collate "C", id limit 20
    )
    select jsonb_build_object(
        'contract_version', 1, 'shop_id', p_shop_id, 'principal_id', auth.uid(),
        'rows', coalesce(jsonb_agg(to_jsonb(page) order by barcode collate "C", id), '[]'::jsonb),
        'next', case when (select count(*) from matches) > 20 then (
            select jsonb_build_object('barcode', last_row.barcode, 'id', last_row.id)
            from page last_row order by last_row.barcode collate "C" desc, last_row.id desc limit 1
        ) end
    ) into result from page;
    if p_barcode is not null and jsonb_array_length(result->'rows') > 1 then
        raise exception 'ambiguous_catalog_identity' using errcode = '55000';
    end if;
    return result;
end
$function$;

revoke all on function public.mobile_catalog_page_v1(uuid,text,text,text,text,uuid)
    from public, anon, authenticated, service_role;
grant execute on function public.mobile_catalog_page_v1(uuid,text,text,text,text,uuid)
    to authenticated;
