select case when
  (
    select count(*) = 1
    from public.customer_orders customer_order
    where customer_order.shop_id = '17000000-0000-4000-8000-000000032101'
  )
  and (
    select count(*) = 1
    from public.customer_order_payments payment
    where payment.shop_id = '17000000-0000-4000-8000-000000032101'
      and payment.method = 'pay_at_pickup'
      and payment.amount_clp = 1100
      and payment.provider_key = 'none'
  )
  and (
    select count(*) = 1
    from public.customer_payment_attempts attempt
    where attempt.shop_id = '17000000-0000-4000-8000-000000032101'
  )
  and (
    select count(*) = 1
    from public.customer_payment_events event
    where event.shop_id = '17000000-0000-4000-8000-000000032101'
      and event.event_type = 'payment_due'
  )
  and (
    select count(*) = 1
    from public.customer_payment_mutations mutation
    where mutation.shop_id = '17000000-0000-4000-8000-000000032101'
  )
  and (
    select count(*) = 0
    from public.pos_sales sale
    where sale.shop_id = '17000000-0000-4000-8000-000000032101'
  )
  and (select count(*) = 2 from public.customer_notification_events)
  and not exists (select from public.customer_notification_deliveries)
  and not exists (select from public.customer_notification_receipts)
  and (
    select count(*) = 1
    from public.customer_orders o
    join public.customer_checkout_quotes q on q.id = o.quote_id and q.shop_id = o.shop_id
    join public.customer_order_status_events e on e.order_id = o.id and e.shop_id = o.shop_id
    join public.customer_order_outbox x on x.order_id = o.id
    join public.customer_order_payments p on p.order_id = o.id and p.shop_id = o.shop_id
    join public.customer_payment_attempts a on a.payment_id = p.id
    join public.customer_payment_mutations u on u.order_id = o.id and u.payment_id = p.id
      and u.user_id = o.user_id and u.shop_id = o.shop_id
    join public.customer_payment_events v on v.payment_id = p.id
    join public.customer_notification_events n on n.order_id = o.id and n.shop_id = o.shop_id
      and n.user_id = o.user_id and n.source_event_id = e.id and n.event_version = e.event_version
    join public.customer_notification_events m on m.order_id = o.id and m.shop_id = o.shop_id
      and m.user_id = o.user_id and m.event_version = v.event_version
    where o.id = :'order_id'::uuid and o.shop_id = '17000000-0000-4000-8000-000000032101'
      and o.status = 'confirmed' and o.status_version = 1 and o.total_clp = 1100
      and o.currency_code = 'CLP' and q.id = :'quote_id'::uuid and q.status = 'consumed'
      and o.slot_id = q.slot_id
      and app_private.storefront_fulfillment_slot_active_uses_v1(o.slot_id, null, statement_timestamp()) = 1
      and o.user_id = '00000000-0000-4000-8000-000000032101'
      and q.user_id = o.user_id and p.user_id = o.user_id and p.currency_code = 'CLP'
      and a.status = 'ready_for_fulfillment' and a.provider_key = 'none'
      and a.idempotency_key = '97000000-0000-4000-8000-000000032104'
      and u.operation = 'create_order' and u.idempotency_key = a.idempotency_key
      and u.request_sha256 = a.request_sha256 and u.response_payload ->> 'status' = 'ok'
      and (u.response_payload ->> 'orderId')::uuid = o.id
      and x.status = 'pending' and x.shop_id = o.shop_id
      and e.status = 'confirmed' and e.event_version = 1 and x.event_type = 'customer_order.confirmed.v1'
      and p.status = 'due_at_fulfillment' and a.attempt_number = 1 and v.event_type = 'payment_due'
      and n.source_kind = 'order_status' and n.event_key = 'confirmed'
      and m.source_kind = 'payment' and m.event_key = 'payment_due'
      and n.shop_slug = 'customer-payment-concurrency' and m.shop_slug = n.shop_slug
  )
then 'PASS' else 'FAIL' end;
