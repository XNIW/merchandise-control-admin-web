-- Image upload and removal can operate on a product in a mapped legacy catalog.
-- Cleanup must honor the same mapping, including archived products, while the
-- version remains bound to the exact shop and product recorded at upload.
begin;

create or replace function public.product_image_record_cleanup(
  p_actor_profile_id uuid,
  p_actor_kind text,
  p_shop_id uuid,
  p_product_id uuid,
  p_version_id uuid,
  p_success boolean,
  p_error_code text default null,
  p_source text default 'admin_script'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_audit_code text;
  v_audit_event_key text;
  v_audit_id uuid;
  v_audit_result text;
  v_audit_severity text;
  v_cleanup_status text;
  v_error_code text := lower(coalesce(
    p_error_code,
    'storage_delete_failed'
  ));
  v_product public.inventory_products%rowtype;
  v_server_timestamp timestamptz := clock_timestamp();
  v_version public.inventory_product_image_versions%rowtype;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    return jsonb_build_object('ok', false, 'code', 'permission_denied');
  end if;

  if v_error_code !~ '^[a-z0-9_]{1,64}$' then
    v_error_code := 'storage_delete_failed';
  end if;

  select product.* into v_product
  from public.inventory_products product
  where product.id = p_product_id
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

  if v_product.id is null
    or v_product.primary_image_version_id = p_version_id then
    return jsonb_build_object(
      'ok', false,
      'code', 'invalid_state_or_not_found'
    );
  end if;

  select version.* into v_version
  from public.inventory_product_image_versions version
  where version.id = p_version_id
    and version.shop_id = p_shop_id
    and version.product_id = p_product_id
    and version.status in ('failed', 'superseded', 'removed')
  for update;

  if v_version.id is null then
    return jsonb_build_object(
      'ok', false,
      'code', 'invalid_state_or_not_found'
    );
  end if;

  if p_success is not true then
    v_cleanup_status := case
      when v_version.actor_kind = 'pos_staff' then 'pending'
      else 'failed'
    end;
    v_audit_code := v_error_code;
    v_audit_event_key := 'shop.product_image.cleanup_failed';
    v_audit_result := 'blocked';
    v_audit_severity := 'warning';
  elsif v_version.actor_kind = 'pos_staff'
    and (
      v_version.pos_upload_capability_expires_at is null
      or v_version.pos_upload_capability_expires_at >
        v_server_timestamp
    ) then
    v_cleanup_status := 'pending';
    v_audit_code := 'signed_upload_capability_active';
    v_audit_event_key := 'shop.product_image.cleanup_deferred';
    v_audit_result := 'blocked';
    v_audit_severity := 'warning';
  else
    v_cleanup_status := 'complete';
    v_audit_code := 'cleanup_complete';
    v_audit_event_key := 'shop.product_image.cleanup_completed';
    v_audit_result := 'success';
    v_audit_severity := 'info';
  end if;

  update public.inventory_product_image_versions
  set cleanup_status = v_cleanup_status,
      cleanup_attempts = cleanup_attempts + 1,
      cleanup_last_error_code = case
        when v_cleanup_status = 'complete' then null
        else v_audit_code
      end,
      cleanup_updated_at = v_server_timestamp
  where id = p_version_id
    and shop_id = p_shop_id
    and product_id = p_product_id;

  v_audit_id := app_private.write_product_image_audit(
    p_actor_profile_id,
    p_shop_id,
    v_audit_event_key,
    v_audit_severity,
    v_audit_result,
    p_product_id,
    p_version_id,
    v_audit_code,
    case
      when p_actor_kind in ('personal_account', 'platform_admin')
        then p_actor_kind
      else 'platform_admin'
    end,
    jsonb_build_object(
      'cleanup_source',
      case
        when p_source in ('api_remove', 'admin_script') then p_source
        else 'admin_script'
      end
    )
  );

  return jsonb_build_object(
    'ok', true,
    'code', case
      when v_cleanup_status = 'complete' then 'cleanup_complete'
      when p_success then 'cleanup_pending'
      else 'cleanup_failed'
    end,
    'cleanup_status', v_cleanup_status,
    'audit_event_id', v_audit_id
  );
end;
$$;

commit;
