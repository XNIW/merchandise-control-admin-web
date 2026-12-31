-- Only new stock decisions are affected. Keep the existing function, ACL,
-- checked sales boundary, immutable movements and prior receipts in place.
begin;

create or replace function public.pos_apply_sale_stock_movement(
  p_shop_id uuid,
  p_pos_sale_id uuid,
  p_pos_sale_line_id uuid,
  p_product_id uuid,
  p_movement_key text,
  p_quantity_delta numeric,
  p_movement_kind text,
  p_metadata_redacted jsonb default '{}'::jsonb
)
returns table(
  status text,
  issue_code text,
  stock_before numeric,
  stock_after numeric
)
language plpgsql
security definer
set search_path = public
as $$
declare
  existing_row public.pos_sale_stock_movements%rowtype;
  product_row record;
  original_line record;
  debit_count bigint;
  debited numeric;
  replenished numeric;
  prior_unproven boolean;
  next_stock numeric(12,3);
  movement_status text;
  movement_issue text;
  record_key text := p_movement_key;
begin
  if coalesce(trim(p_movement_key), '') = '' then
    raise exception 'movement_key is required';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_movement_key, 0));

  select *
    into existing_row
  from public.pos_sale_stock_movements
  where movement_key = p_movement_key;

  -- Client sale and line IDs can each contain ':'. Their concatenation
  -- alone does not establish that an existing movement belongs to this line.
  if found and p_quantity_delta > 0
     and p_movement_kind in ('refund_increment', 'void_reverse')
     and (existing_row.shop_id, existing_row.pos_sale_id, existing_row.pos_sale_line_id,
          existing_row.product_id, existing_row.quantity_delta)
       is distinct from (p_shop_id, p_pos_sale_id, p_pos_sale_line_id, p_product_id, p_quantity_delta) then
    -- The sales RPC's keys always begin with a shop UUID. Use a disjoint
    -- server key to record the warning, never to apply a second movement.
    movement_issue := 'movement_key_conflict';
    record_key := 'pos-return-conflict:' || p_shop_id::text || ':'
                  || p_pos_sale_id::text || ':' || p_pos_sale_line_id::text;
    perform pg_advisory_xact_lock(hashtextextended(record_key, 0));
    select * into existing_row from public.pos_sale_stock_movements
    where movement_key = record_key;
    if found then
      status := 'stock_conflict';
      issue_code := movement_issue;
      if existing_row.status = status and existing_row.issue_code = movement_issue
         and existing_row.shop_id = p_shop_id and existing_row.pos_sale_id = p_pos_sale_id
         and existing_row.pos_sale_line_id = p_pos_sale_line_id
         and existing_row.product_id = p_product_id and existing_row.quantity_delta = p_quantity_delta then
        stock_before := existing_row.stock_before;
        stock_after := existing_row.stock_after;
      end if;
      return next;
      return;
    end if;
  elsif found then
    status := existing_row.status;
    issue_code := existing_row.issue_code;
    stock_before := existing_row.stock_before;
    stock_after := existing_row.stock_after;
    return next;
    return;
  end if;

  if p_quantity_delta = 0 or p_movement_kind = 'no_stock' then
    insert into public.pos_sale_stock_movements (
      movement_key,
      pos_sale_id,
      pos_sale_line_id,
      shop_id,
      product_id,
      movement_kind,
      quantity_delta,
      status,
      issue_code,
      metadata_redacted
    ) values (
      record_key,
      p_pos_sale_id,
      p_pos_sale_line_id,
      p_shop_id,
      p_product_id,
      'no_stock',
      p_quantity_delta,
      'not_applicable',
      null,
      coalesce(p_metadata_redacted, '{}'::jsonb)
    );

    status := 'not_applicable';
    issue_code := null;
    stock_before := null;
    stock_after := null;
    return next;
    return;
  end if;

  if p_product_id is null then
    insert into public.pos_sale_stock_movements (
      movement_key,
      pos_sale_id,
      pos_sale_line_id,
      shop_id,
      product_id,
      movement_kind,
      quantity_delta,
      status,
      issue_code,
      metadata_redacted
    ) values (
      record_key,
      p_pos_sale_id,
      p_pos_sale_line_id,
      p_shop_id,
      null,
      'unresolved_product',
      p_quantity_delta,
      'unresolved_product',
      'missing_product_id',
      coalesce(p_metadata_redacted, '{}'::jsonb)
    );

    status := 'unresolved_product';
    issue_code := 'missing_product_id';
    stock_before := null;
    stock_after := null;
    return next;
    return;
  end if;

  select product.id, product.stock_quantity
    into product_row
  from public.inventory_products product
  where product.id = p_product_id
    and product.deleted_at is null
    and (
      product.shop_id = p_shop_id
      or (
        product.shop_id is null
        and exists (
          select 1
          from public.shop_inventory_sources source
          where source.shop_id = p_shop_id
            and source.owner_user_id = product.owner_user_id
            and source.mapping_state = 'mapped'
            and source.disabled_at is null
        )
      )
    )
  for update;

  if not found then
    insert into public.pos_sale_stock_movements (
      movement_key,
      pos_sale_id,
      pos_sale_line_id,
      shop_id,
      product_id,
      movement_kind,
      quantity_delta,
      status,
      issue_code,
      metadata_redacted
    ) values (
      record_key,
      p_pos_sale_id,
      p_pos_sale_line_id,
      p_shop_id,
      p_product_id,
      'unresolved_product',
      p_quantity_delta,
      'unresolved_product',
      'product_not_found_or_out_of_scope',
      coalesce(p_metadata_redacted, '{}'::jsonb)
    );

    status := 'unresolved_product';
    issue_code := 'product_not_found_or_out_of_scope';
    stock_before := null;
    stock_after := null;
    return next;
    return;
  end if;

  -- A mobile replenishment can exceed the precision of the movement ledger.
  -- Leave its balance fields unknown if the opening balance itself cannot fit.
  if p_quantity_delta > 0 and abs(round(coalesce(product_row.stock_quantity, 0)::numeric, 3)) > 999999999.999 then
    movement_issue := coalesce(movement_issue, 'return_stock_overflow');
    stock_before := null;
  else
    stock_before := coalesce(product_row.stock_quantity, 0)::numeric(12,3);
  end if;

  -- An accepted refund/void proves the financial entitlement only. The sales
  -- RPC has already locked products and original lines in stable order. Keep
  -- that order here too, and read the ledger *after* obtaining the line lock.
  if p_quantity_delta > 0 and movement_issue is null then
    select original.pos_sale_id, sold.pos_sale_line_id, sold.quantity
      into original_line
    from public.pos_sales reversal
    join public.pos_sale_lines returned
      on returned.pos_sale_id = reversal.pos_sale_id
     and returned.shop_id = reversal.shop_id
    join public.pos_sales original
      on original.pos_sale_id = reversal.original_pos_sale_id
     and original.shop_id = reversal.shop_id
     and original.shop_device_id = reversal.shop_device_id
    join public.pos_sale_lines sold
      on sold.pos_sale_line_id = returned.original_pos_sale_line_id
     and sold.pos_sale_id = original.pos_sale_id
     and sold.shop_id = original.shop_id
    where reversal.shop_id = p_shop_id
      and reversal.pos_sale_id = p_pos_sale_id
      and reversal.status = 'accepted'
      and ((reversal.business_kind = 'refund' and p_movement_kind = 'refund_increment')
        or (reversal.business_kind = 'void' and p_movement_kind = 'void_reverse'))
      and original.business_kind = 'sale' and original.status = 'accepted'
      and returned.pos_sale_line_id = p_pos_sale_line_id
      and returned.line_type = 'item' and sold.line_type = 'item'
      and returned.product_id = p_product_id and sold.product_id = p_product_id
      and returned.quantity = p_quantity_delta
      and returned.stock_quantity_delta = p_quantity_delta
    for update of sold;

    if not found then
      movement_issue := 'original_stock_unproven';
    else
      -- A signed request, a ticket-wide status and a manual adjustment are
      -- not evidence of an applied debit for this particular product line.
      select count(*), max(-m.quantity_delta) filter (
        where m.status = 'applied' and m.movement_kind = 'sale_decrement'
          and m.pos_sale_id = original_line.pos_sale_id
          and m.shop_id = p_shop_id and m.product_id = p_product_id
          and m.quantity_delta < 0 and -m.quantity_delta <= original_line.quantity
          and m.stock_before - m.stock_after = -m.quantity_delta
      )
        into debit_count, debited
      from public.pos_sale_stock_movements m
      where m.pos_sale_line_id = original_line.pos_sale_line_id;

      if debit_count <> 1 then
        movement_issue := 'original_stock_unproven';
      elsif debited is null then
        movement_issue := 'original_stock_not_applied';
      else
        -- A previous return without the historical line FK can only be
        -- attributed when the original sale has one line for this product.
        -- Include the current line if a different key already moved it.
        select coalesce(sum(m.quantity_delta) filter (where m.status = 'applied'), 0),
               count(*) <> count(distinct l.pos_sale_line_id)
               or coalesce(bool_or((
                 l.pos_sale_line_id <> p_pos_sale_line_id
                 and s.shop_id = p_shop_id and l.shop_id = p_shop_id
                 and l.product_id = p_product_id and m.product_id = p_product_id
                 and m.pos_sale_id = s.pos_sale_id and m.shop_id = p_shop_id
                 and (l.original_pos_sale_line_id is not null or 1 = (
                   select count(*) from public.pos_sale_lines candidate
                   where candidate.pos_sale_id = original_line.pos_sale_id
                     and candidate.line_type = 'item' and candidate.product_id = p_product_id
                 ))
                 and (
                   (m.status = 'applied'
                     and m.movement_kind = case s.business_kind
                       when 'refund' then 'refund_increment' else 'void_reverse' end
                     and m.quantity_delta > 0 and m.quantity_delta <= l.quantity
                     and m.stock_after - m.stock_before = m.quantity_delta)
                   or (m.status = 'stock_conflict' and m.stock_before = m.stock_after)
                   or m.status in ('not_applicable', 'unresolved_product')
                 )
               ) is not true), false)
          into replenished, prior_unproven
        from public.pos_sales s
        join public.pos_sale_lines l on l.pos_sale_id = s.pos_sale_id
        left join public.pos_sale_stock_movements m on m.pos_sale_line_id = l.pos_sale_line_id
        where s.original_pos_sale_id = original_line.pos_sale_id
          and s.status = 'accepted' and s.business_kind in ('refund', 'void')
          and l.line_type = 'item'
          and (l.original_pos_sale_line_id = original_line.pos_sale_line_id
            or (l.original_pos_sale_line_id is null and l.product_id = p_product_id))
          and (l.pos_sale_line_id <> p_pos_sale_line_id or m.pos_sale_stock_movement_id is not null);

        if prior_unproven then
          movement_issue := 'return_stock_unproven';
        elsif p_quantity_delta > debited - replenished then
          movement_issue := 'return_stock_exceeds_residual';
        elsif stock_before + p_quantity_delta > 999999999.999 then
          movement_issue := 'return_stock_overflow';
        end if;
      end if;
    end if;
  end if;

  if movement_issue is null then
    next_stock := (stock_before + p_quantity_delta)::numeric(12,3);
    if p_quantity_delta < 0 and next_stock < 0 then
      movement_issue := 'negative_stock_blocked';
    end if;
  end if;

  if movement_issue is not null then
    insert into public.pos_sale_stock_movements (
      movement_key,
      pos_sale_id,
      pos_sale_line_id,
      shop_id,
      product_id,
      movement_kind,
      quantity_delta,
      status,
      issue_code,
      stock_before,
      stock_after,
      metadata_redacted
    ) values (
      record_key,
      p_pos_sale_id,
      p_pos_sale_line_id,
      p_shop_id,
      p_product_id,
      'stock_conflict',
      p_quantity_delta,
      'stock_conflict',
      movement_issue,
      stock_before,
      stock_before,
      coalesce(p_metadata_redacted, '{}'::jsonb)
    );

    status := 'stock_conflict';
    issue_code := movement_issue;
    stock_after := stock_before;
    return next;
    return;
  end if;

  update public.inventory_products
     set stock_quantity = next_stock,
         updated_at = now()
   where id = p_product_id;

  movement_status := 'applied';
  movement_issue := null;

  insert into public.pos_sale_stock_movements (
    movement_key,
    pos_sale_id,
    pos_sale_line_id,
    shop_id,
    product_id,
    movement_kind,
    quantity_delta,
    status,
    issue_code,
    stock_before,
    stock_after,
    metadata_redacted
  ) values (
    record_key,
    p_pos_sale_id,
    p_pos_sale_line_id,
    p_shop_id,
    p_product_id,
    p_movement_kind,
    p_quantity_delta,
    movement_status,
    movement_issue,
    stock_before,
    next_stock,
    coalesce(p_metadata_redacted, '{}'::jsonb)
  );

  status := movement_status;
  issue_code := movement_issue;
  stock_after := next_stock;
  return next;
end;
$$;

commit;
