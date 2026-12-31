begin;
insert into auth.users(
  instance_id, id, aud, role, email, raw_app_meta_data, raw_user_meta_data,
  created_at, updated_at
) values
  (
    '00000000-0000-0000-0000-000000000000',
    '00000000-0000-4000-8000-000000032100',
    'authenticated', 'authenticated', 'task032-concurrency-merchant@example.invalid',
    '{"provider":"google","providers":["google"]}'::jsonb, '{}'::jsonb,
    now(), now()
  ),
  (
    '00000000-0000-0000-0000-000000000000',
    '00000000-0000-4000-8000-000000032101',
    'authenticated', 'authenticated', 'task032-concurrency-customer@example.invalid',
    '{"provider":"google","providers":["google"]}'::jsonb, '{}'::jsonb,
    now(), now()
  );

insert into public.shops(shop_id, shop_code, shop_name, shop_status)
values (
  '17000000-0000-4000-8000-000000032101',
  'SF32C', 'Customer payment concurrency fixture', 'active'
);

insert into public.inventory_categories(
  id, owner_user_id, shop_id, name, updated_at
) values (
  '37000000-0000-4000-8000-000000032101',
  '00000000-0000-4000-8000-000000032100',
  '17000000-0000-4000-8000-000000032101',
  'Payment concurrency', now()
);

insert into public.inventory_products(
  id, owner_user_id, shop_id, barcode, product_name, category_id,
  retail_price, stock_quantity, updated_at
) values (
  '27000000-0000-4000-8000-000000032101',
  '00000000-0000-4000-8000-000000032100',
  '17000000-0000-4000-8000-000000032101',
  'SF32-7101', 'Payment concurrency product',
  '37000000-0000-4000-8000-000000032101', 1100, 5, now()
);

insert into public.storefront_settings(
  shop_id, public_slug, storefront_enabled, pickup_enabled,
  delivery_enabled, reservation_enabled, require_product_image
) values (
  '17000000-0000-4000-8000-000000032101',
  'customer-payment-concurrency', true, true, false, false, false
);

insert into public.storefront_payment_settings(
  shop_id, pay_at_pickup_enabled, cash_on_delivery_enabled,
  online_payment_enabled, online_provider
) values (
  '17000000-0000-4000-8000-000000032101', true, false, false, 'none'
);

insert into public.storefront_categories(
  id, shop_id, source_category_id, slug, public_name, publication_status
) values (
  '47000000-0000-4000-8000-000000032101',
  '17000000-0000-4000-8000-000000032101',
  '37000000-0000-4000-8000-000000032101',
  'payment-concurrency', 'Payment concurrency', 'published'
);

insert into public.storefront_product_publications(
  id, shop_id, source_product_id, publication_status, public_name,
  public_category_id, retail_price_clp, pickup_enabled, delivery_enabled,
  reservation_enabled, availability_mode, published_at
) values (
  '57000000-0000-4000-8000-000000032101',
  '17000000-0000-4000-8000-000000032101',
  '27000000-0000-4000-8000-000000032101',
  'published', 'Producto pago concurrente',
  '47000000-0000-4000-8000-000000032101',
  1100, true, false, false, 'available', now()
);

insert into public.storefront_pickup_points(
  id, shop_id, public_name, address_line_1, commune, region, enabled
) values (
  '67000000-0000-4000-8000-000000032101',
  '17000000-0000-4000-8000-000000032101',
  'Retiro concurrente', 'Av. Prueba 321', 'Ñuñoa', 'Metropolitana', true
);

insert into public.storefront_fulfillment_slots(
  id, shop_id, fulfillment_mode, pickup_point_id, public_label,
  starts_at, ends_at, capacity, enabled
) values (
  '77000000-0000-4000-8000-000000032101',
  '17000000-0000-4000-8000-000000032101',
  'pickup', '67000000-0000-4000-8000-000000032101',
  'Retiro concurrente', now() + interval '1 hour', now() + interval '3 hours',
  1, true
);

set local role authenticated;
select set_config(
  'request.jwt.claims',
  '{"sub":"00000000-0000-4000-8000-000000032101","role":"authenticated","is_anonymous":false}',
  true
);
select set_config(
  'request.jwt.claim.sub',
  '00000000-0000-4000-8000-000000032101',
  true
);
select public.customer_cart_mutate_v1(
  'customer-payment-concurrency', 'set',
  '57000000-0000-4000-8000-000000032101', 1, 0,
  '97000000-0000-4000-8000-000000032101'
);
select public.customer_checkout_quote_create_v1(
  'customer-payment-concurrency', 1, 'pickup', null,
  '67000000-0000-4000-8000-000000032101',
  '77000000-0000-4000-8000-000000032101',
  '97000000-0000-4000-8000-000000032102'
) ->> 'quoteId' as qid \gset
select public.customer_checkout_quote_confirm_v1(
  :'qid'::uuid, 1, '97000000-0000-4000-8000-000000032103'
);
commit;
select :'qid'::uuid;
