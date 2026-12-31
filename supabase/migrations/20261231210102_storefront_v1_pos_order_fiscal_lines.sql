-- Mantiene firma, privilegi e flusso di ACK di Storefront v1.
-- Verifica le righe solo per un nuovo collegamento fiscale, dopo
-- autorizzazione, replay e controllo della revisione e prima delle scritture.
begin;

create or replace function public.pos_customer_order_ack_v1(
  p_shop_id uuid,
  p_shop_device_id uuid,
  p_staff_id uuid,
  p_pos_session_id uuid,
  p_handoff_id uuid,
  p_lease_token uuid,
  p_outcome text,
  p_expected_status_version bigint,
  p_ack_idempotency_key uuid,
  p_pos_sale_id uuid default null
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = ''
set statement_timeout = '5s'
as $$
declare
  v_now timestamptz := clock_timestamp();
  v_outbox public.customer_order_outbox%rowtype;
  v_order public.customer_orders%rowtype;
  v_previous public.customer_order_pos_receipts%rowtype;
  v_accepted_receipt public.customer_order_pos_receipts%rowtype;
  v_request_sha256 text;
  v_result jsonb;
  v_committed_version bigint;
  v_fiscal_status text := 'not_created';
  v_event_version bigint;
begin
  if p_shop_id is null
    or p_shop_device_id is null
    or p_staff_id is null
    or p_pos_session_id is null
    or p_handoff_id is null
    or p_lease_token is null
    or p_ack_idempotency_key is null
    or coalesce(p_expected_status_version, 0) < 1
    or p_outcome not in ('accepted', 'rejected', 'prepared', 'completed')
    or (p_outcome <> 'completed' and p_pos_sale_id is not null)
  then
    return jsonb_build_object(
      'ok', false,
      'code', 'validation_failed',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  end if;

  if not app_private.pos_runtime_lease_is_valid_v1(
    p_shop_id,
    p_shop_device_id,
    p_staff_id,
    p_pos_session_id
  ) then
    return jsonb_build_object(
      'ok', false,
      'code', 'denied',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  end if;

  v_request_sha256 := encode(extensions.digest(
    convert_to(jsonb_build_array(
      'pos_customer_order_ack_v1', p_shop_id, p_shop_device_id,
      p_staff_id, p_pos_session_id, p_handoff_id, p_lease_token,
      p_outcome, p_expected_status_version, p_ack_idempotency_key,
      p_pos_sale_id
    )::text, 'UTF8'),
    'sha256'
  ), 'hex');

  perform pg_advisory_xact_lock(hashtextextended(
    'pos-order-ack:' || p_shop_id::text || ':' || p_shop_device_id::text || ':'
      || p_ack_idempotency_key::text,
    0
  ));

  select receipt.* into v_previous
  from public.customer_order_pos_receipts receipt
  where receipt.shop_id = p_shop_id
    and receipt.shop_device_id = p_shop_device_id
    and receipt.ack_idempotency_key = p_ack_idempotency_key
  for update;
  if found then
    if v_previous.request_sha256 <> v_request_sha256 then
      return jsonb_build_object(
        'ok', false,
        'code', 'idempotency_conflict',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;
    return jsonb_set(v_previous.response_payload, '{idempotent}', 'true'::jsonb);
  end if;

  perform pg_advisory_xact_lock(hashtextextended(
    'pos-order-handoff:' || p_shop_id::text || ':' || p_handoff_id::text,
    0
  ));

  select outbox.* into v_outbox
  from public.customer_order_outbox outbox
  where outbox.shop_id = p_shop_id
    and outbox.id = p_handoff_id
  for update;
  if not found
    or v_outbox.event_type not in (
      'customer_order.accepted.v1',
      'customer_order.rejected.v1',
      'customer_order.preparing.v1',
      'customer_order.ready.v1',
      'customer_order.out_for_delivery.v1',
      'customer_order.completed.v1',
      'customer_order.cancelled.v1'
    )
    or coalesce(v_outbox.payload->>'statusVersion', '') !~ '^[1-9][0-9]{0,18}$'
  then
    return jsonb_build_object(
      'ok', false,
      'code', 'not_found',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  end if;

  select customer_order.* into v_order
  from public.customer_orders customer_order
  where customer_order.shop_id = p_shop_id
    and customer_order.id = v_outbox.order_id
  for update;
  if not found then
    return jsonb_build_object(
      'ok', false,
      'code', 'not_found',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  end if;

  select receipt.* into v_previous
  from public.customer_order_pos_receipts receipt
  where receipt.handoff_id = p_handoff_id
    and receipt.outcome = p_outcome
  for update;
  if found then
    if v_previous.request_sha256 <> v_request_sha256 then
      return jsonb_build_object(
        'ok', false,
        'code', 'idempotency_conflict',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;
    return jsonb_set(v_previous.response_payload, '{idempotent}', 'true'::jsonb);
  end if;

  if p_outcome = 'accepted' then
    if v_outbox.status <> 'leased'
      or v_outbox.leased_by_device_id <> p_shop_device_id
      or v_outbox.lease_session_id <> p_pos_session_id
      or v_outbox.lease_token <> p_lease_token
      or v_outbox.lease_expires_at <= v_now
      or (v_outbox.payload->>'statusVersion')::bigint <> p_expected_status_version
    then
      return jsonb_build_object(
        'ok', false,
        'code', 'lease_conflict',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;

    update public.customer_order_outbox
    set status = 'delivered',
        delivered_at = v_now,
        lease_expires_at = null,
        lease_token = null,
        leased_by_device_id = null,
        lease_session_id = null,
        last_error_code = null
    where id = p_handoff_id;

    -- The accepted handoff delivers the confirmed order snapshot as well.  This
    -- keeps the pre-accept outbox record observable without sending a customer
    -- order to the POS before Admin acceptance.
    if v_outbox.event_type = 'customer_order.accepted.v1' then
      update public.customer_order_outbox
      set status = 'delivered',
          delivered_at = v_now,
          lease_expires_at = null,
          lease_token = null,
          leased_by_device_id = null,
          lease_session_id = null,
          last_error_code = null
      where shop_id = p_shop_id
        and order_id = v_outbox.order_id
        and event_type = 'customer_order.confirmed.v1'
        and status in ('pending', 'leased');
    end if;

    v_committed_version := v_order.status_version;
  else
    if v_outbox.event_type <> 'customer_order.accepted.v1'
      or v_order.status_version <> p_expected_status_version
    then
      return jsonb_build_object(
        'ok', false,
        'code', 'version_conflict',
        'schemaVersion', 'pos-customer-order-ack-v1',
        'currentStatus', v_order.status,
        'currentStatusVersion', v_order.status_version
      );
    end if;

    select receipt.* into v_accepted_receipt
    from public.customer_order_pos_receipts receipt
    where receipt.handoff_id = p_handoff_id
      and receipt.outcome = 'accepted'
      and receipt.shop_device_id = p_shop_device_id;
    if not found or v_accepted_receipt.lease_token <> p_lease_token then
      return jsonb_build_object(
        'ok', false,
        'code', 'lease_conflict',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;

    if p_outcome = 'rejected' and v_order.status <> 'accepted' then
      return jsonb_build_object(
        'ok', false, 'code', 'invalid_state',
        'schemaVersion', 'pos-customer-order-ack-v1',
        'currentStatus', v_order.status
      );
    elsif p_outcome = 'prepared' and v_order.status <> 'accepted' then
      return jsonb_build_object(
        'ok', false, 'code', 'invalid_state',
        'schemaVersion', 'pos-customer-order-ack-v1',
        'currentStatus', v_order.status
      );
    elsif p_outcome = 'completed' and not (
      (v_order.status = 'ready'
        and v_order.fulfillment_mode in ('pickup', 'reservation'))
      or (v_order.status = 'out_for_delivery'
        and v_order.fulfillment_mode = 'delivery')
    ) then
      return jsonb_build_object(
        'ok', false, 'code', 'invalid_state',
        'schemaVersion', 'pos-customer-order-ack-v1',
        'currentStatus', v_order.status
      );
    end if;

    if p_pos_sale_id is not null and not exists (
      select 1
      from public.pos_sales sale
      where sale.pos_sale_id = p_pos_sale_id
        and sale.shop_id = p_shop_id
        and sale.shop_device_id = p_shop_device_id
        and sale.status = 'accepted'
        and sale.business_kind = 'sale'
        and sale.currency = 'CLP'
        and sale.total = v_order.total_clp::numeric
    ) then
      return jsonb_build_object(
        'ok', false,
        'code', 'fiscal_sale_mismatch',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;

    -- Un ticket già assegnato restituisce il conflict storico prima
    -- di esaminare le righe. L'indice univoco resta il vincolo decisivo
    -- se due richieste concorrenti superano questa lettura.
    if p_pos_sale_id is not null and exists (
      select 1
      from public.customer_order_pos_receipts receipt
      where receipt.pos_sale_id = p_pos_sale_id and receipt.shop_id = p_shop_id
    ) then
      return jsonb_build_object(
        'ok', false,
        'code', 'conflict',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;

    if p_pos_sale_id is not null and not exists (
      select 1
      from public.pos_sales sale
      where sale.pos_sale_id = p_pos_sale_id
        and sale.shop_id = p_shop_id
        and sale.shop_device_id = p_shop_device_id
        -- V1 non identifica spese di consegna o rettifiche sulle righe POS.
        -- unit_price_clp contiene già l'eventuale promozione della riga.
        and v_order.currency_code = 'CLP'
        and v_order.delivery_fee_clp = 0
        and sale.source_schema_version = 'pos-sales-ledger-v2'
        and sale.subtotal = v_order.subtotal_clp
        and sale.gross_amount_clp = v_order.subtotal_clp
        and sale.net_amount_clp = v_order.total_clp
        and sale.discount_total = 0 and sale.discount_amount_clp = 0
        and sale.tax_total = 0 and sale.tax_amount_clp = 0
        and (
          -- La sola identità merce condivisa è il prodotto sorgente.
          -- Sommare solo righe con identità e prezzo uguali. La cassa
          -- può riordinarle o dividerle se gli arrotondamenti CLP per
          -- riga lasciano invariati sia quantità sia importo del gruppo.
          with ordered as (
            select i.source_product_id as product_id, i.unit_price_clp as price,
              sum(i.quantity::numeric) as qty, sum(i.line_total_clp) as amount
            from public.customer_order_items i
            where i.order_id = v_order.id and i.shop_id = p_shop_id
            group by i.source_product_id, i.unit_price_clp
          ), sold as (
            select l.product_id, l.unit_amount_clp as price,
              sum(l.quantity) as qty, sum(l.amount_clp) as amount,
              bool_and((
                l.shop_id = sale.shop_id
                and l.pos_sales_sync_batch_id = sale.pos_sales_sync_batch_id
                and l.line_type = 'item'
                and l.product_id is not null
                and l.quantity > 0
                and l.unit_price = l.unit_amount_clp
                and l.line_total = l.amount_clp
                and l.amount_clp = round(l.quantity * l.unit_amount_clp)
              ) is true) as valid
            from public.pos_sale_lines l
            where l.pos_sale_id = sale.pos_sale_id
            group by l.product_id, l.unit_amount_clp
          )
          -- FULL JOIN rileva anche prodotti aggiunti, omessi o gratuiti.
          -- IS TRUE impedisce che bool_and ignori un confronto incerto.
          select count(*) > 0
            and sum(o.amount) = v_order.subtotal_clp
            and bool_and((
              o.product_id is not null and s.valid
              and o.qty = s.qty and o.amount = s.amount
            ) is true)
          from ordered o full join sold s
            on s.product_id = o.product_id and s.price = o.price
        )
    ) then
      return jsonb_build_object(
        'ok', false,
        'code', 'fiscal_sale_mismatch',
        'schemaVersion', 'pos-customer-order-ack-v1'
      );
    end if;

    if p_outcome = 'rejected' then
      v_committed_version := v_order.status_version + 1;
      update public.customer_orders
      set status = 'rejected',
          status_version = v_committed_version,
          updated_at = v_now
      where id = v_order.id and status_version = v_order.status_version;

      insert into public.customer_order_status_events(
        order_id, shop_id, event_version, status, actor_kind,
        metadata_redacted, created_at
      ) values (
        v_order.id, p_shop_id, v_committed_version, 'rejected', 'pos',
        jsonb_build_object('source', 'win7pos', 'outcome', 'rejected'), v_now
      );

      insert into public.customer_order_outbox(
        order_id, shop_id, event_type, idempotency_key, payload,
        status, available_at, created_at, updated_at
      ) values (
        v_order.id, p_shop_id, 'customer_order.rejected.v1', gen_random_uuid(),
        jsonb_build_object(
          'apiVersion', 'customer-order-outbox.v1',
          'eventType', 'customer_order.rejected.v1',
          'documentKind', 'customer_order',
          'fiscalStatus', 'not_created',
          'orderId', v_order.id,
          'orderCode', v_order.public_order_code,
          'shopId', p_shop_id,
          'status', 'rejected',
          'statusVersion', v_committed_version,
          'source', 'win7pos',
          'occurredAt', v_now
        ),
        'pending', v_now, v_now, v_now
      );
    elsif p_outcome = 'prepared' then
      v_committed_version := v_order.status_version + 2;
      update public.customer_orders
      set status = 'ready',
          status_version = v_committed_version,
          updated_at = v_now
      where id = v_order.id and status_version = v_order.status_version;

      for v_event_version in
        select generate_series(v_order.status_version + 1, v_committed_version)
      loop
        insert into public.customer_order_status_events(
          order_id, shop_id, event_version, status, actor_kind,
          metadata_redacted, created_at
        ) values (
          v_order.id,
          p_shop_id,
          v_event_version,
          case when v_event_version = v_order.status_version + 1
            then 'preparing' else 'ready' end,
          'pos',
          jsonb_build_object(
            'source', 'win7pos',
            'outcome', 'prepared',
            'stage', case when v_event_version = v_order.status_version + 1
              then 'preparing' else 'ready' end
          ),
          v_now
        );

        insert into public.customer_order_outbox(
          order_id, shop_id, event_type, idempotency_key, payload,
          status, available_at, created_at, updated_at
        ) values (
          v_order.id,
          p_shop_id,
          'customer_order.' || case
            when v_event_version = v_order.status_version + 1
              then 'preparing' else 'ready' end || '.v1',
          gen_random_uuid(),
          jsonb_build_object(
            'apiVersion', 'customer-order-outbox.v1',
            'eventType', 'customer_order.' || case
              when v_event_version = v_order.status_version + 1
                then 'preparing' else 'ready' end || '.v1',
            'documentKind', 'customer_order',
            'fiscalStatus', 'not_created',
            'orderId', v_order.id,
            'orderCode', v_order.public_order_code,
            'shopId', p_shop_id,
            'status', case
              when v_event_version = v_order.status_version + 1
                then 'preparing' else 'ready' end,
            'statusVersion', v_event_version,
            'source', 'win7pos',
            'occurredAt', v_now
          ),
          'pending', v_now, v_now, v_now
        );
      end loop;
    else
      v_committed_version := v_order.status_version + 1;
      v_fiscal_status := case when p_pos_sale_id is null
        then 'not_created' else 'linked' end;

      update public.customer_orders
      set status = 'completed',
          status_version = v_committed_version,
          updated_at = v_now
      where id = v_order.id and status_version = v_order.status_version;

      insert into public.customer_order_status_events(
        order_id, shop_id, event_version, status, actor_kind,
        metadata_redacted, created_at
      ) values (
        v_order.id, p_shop_id, v_committed_version, 'completed', 'pos',
        jsonb_strip_nulls(jsonb_build_object(
          'source', 'win7pos',
          'outcome', 'completed',
          'fiscalStatus', v_fiscal_status
        )),
        v_now
      );

      insert into public.customer_order_outbox(
        order_id, shop_id, event_type, idempotency_key, payload,
        status, available_at, created_at, updated_at
      ) values (
        v_order.id, p_shop_id, 'customer_order.completed.v1', gen_random_uuid(),
        jsonb_strip_nulls(jsonb_build_object(
          'apiVersion', 'customer-order-outbox.v1',
          'eventType', 'customer_order.completed.v1',
          'documentKind', 'customer_order',
          'fiscalStatus', v_fiscal_status,
          'orderId', v_order.id,
          'orderCode', v_order.public_order_code,
          'shopId', p_shop_id,
          'status', 'completed',
          'statusVersion', v_committed_version,
          'source', 'win7pos',
          'occurredAt', v_now
        )),
        'pending', v_now, v_now, v_now
      );
    end if;

    if p_outcome in ('rejected', 'completed') then
      perform app_private.storefront_reservation_refresh_availability_v1(
        affected.source_product_id,
        v_now
      )
      from (
        select distinct item.source_product_id
        from public.customer_order_items item
        where item.shop_id = p_shop_id and item.order_id = v_order.id
      ) affected;
    end if;

    insert into public.audit_logs(
      actor_staff_id, scope, shop_id, event_key, severity, result,
      target_type, target_id, metadata_redacted
    ) values (
      p_staff_id,
      'shop',
      p_shop_id,
      'shop.storefront.order.pos.' || p_outcome || '.success',
      'info',
      'success',
      'customer_order',
      v_order.id::text,
      jsonb_build_object(
        'source', 'win7pos',
        'outcome', p_outcome,
        'fromStatus', v_order.status,
        'expectedStatusVersion', p_expected_status_version,
        'committedStatusVersion', v_committed_version,
        'fiscalStatus', v_fiscal_status,
        'requestId', p_ack_idempotency_key
      )
    );
  end if;

  if not app_private.pos_runtime_lease_is_valid_v1(
    p_shop_id,
    p_shop_device_id,
    p_staff_id,
    p_pos_session_id
  ) then
    raise exception 'POS runtime lease expired before order acknowledgement publication'
      using errcode = '42501';
  end if;

  v_result := jsonb_strip_nulls(jsonb_build_object(
    'ok', true,
    'code', 'success',
    'schemaVersion', 'pos-customer-order-ack-v1',
    'handoffId', p_handoff_id,
    'orderId', v_order.id,
    'outcome', p_outcome,
    'orderStatus', case p_outcome
      when 'rejected' then 'rejected'
      when 'prepared' then 'ready'
      when 'completed' then 'completed'
      else v_order.status
    end,
    'orderStatusVersion', v_committed_version,
    'fiscalStatus', v_fiscal_status,
    'posSaleId', p_pos_sale_id,
    'idempotent', false,
    'serverTime', v_now
  ));

  insert into public.customer_order_pos_receipts(
    handoff_id, order_id, shop_id, shop_device_id, staff_id, pos_session_id,
    outcome, ack_idempotency_key, lease_token, expected_status_version,
    committed_status_version, request_sha256, pos_sale_id, response_payload,
    created_at
  ) values (
    p_handoff_id, v_order.id, p_shop_id, p_shop_device_id, p_staff_id,
    p_pos_session_id, p_outcome, p_ack_idempotency_key, p_lease_token,
    p_expected_status_version, v_committed_version, v_request_sha256,
    p_pos_sale_id, v_result, v_now
  );

  return v_result;
exception
  when insufficient_privilege then
    return jsonb_build_object(
      'ok', false,
      'code', 'denied',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  when unique_violation then
    return jsonb_build_object(
      'ok', false,
      'code', 'conflict',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
  when check_violation or foreign_key_violation or not_null_violation then
    return jsonb_build_object(
      'ok', false,
      'code', 'validation_failed',
      'schemaVersion', 'pos-customer-order-ack-v1'
    );
end;
$$;

commit;
