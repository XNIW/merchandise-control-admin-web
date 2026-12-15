-- Restore the service-only reader used by the Staff page on fresh installations.
-- TASK-140F originally installed this body in TEST under migration 20261014205635.
-- Keep an existing verified definition untouched and halt on contract drift.
do $migration$
declare
  reader regprocedure := to_regprocedure('public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)');
begin
  if reader is null then
    execute $definition$
create function public.staff_web_staff_read_v1(
  p_shop_id uuid,
  p_staff_id uuid,
  p_staff_web_session_id uuid,
  p_session_token_hash text,
  p_expected_credential_version integer
)
returns jsonb
language plpgsql volatile security definer
set search_path = ''
as $$
declare
  v_rows jsonb;
  v_owner_roles jsonb;
begin
  if (coalesce(auth.role(),'')<>'service_role' and coalesce(current_setting('role',true),'')<>'service_role')
    or p_shop_id is null or p_staff_id is null or p_staff_web_session_id is null
    or p_session_token_hash is null or p_session_token_hash !~ '^sha256:[0-9a-f]{64}$'
    or p_expected_credential_version is null or p_expected_credential_version<1 then
    return pg_catalog.jsonb_build_object('ok',false,'code','permission_denied');
  end if;
  if app_private.staff_web_runtime_lease_is_valid_v1(
    p_shop_id,p_staff_id,p_staff_web_session_id,p_session_token_hash,
    p_expected_credential_version,'staff.read'
  ) is not true then
    return pg_catalog.jsonb_build_object('ok',false,'code','permission_denied');
  end if;
  -- Courier Mode never acquires the staff administration surface.
  if not exists(select 1 from public.staff_accounts actor
    where actor.staff_id=p_staff_id and actor.shop_id=p_shop_id
      and actor.role_key in ('manager','pos_admin')) then
    return pg_catalog.jsonb_build_object('ok',false,'code','permission_denied');
  end if;

  select coalesce(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(safe) order by safe.staff_code,safe.staff_id),'[]'::jsonb)
  into v_rows from (
    select staff_id,shop_id,staff_code,display_name,role_key,status,
      credential_kind,credential_status,credential_updated_at,credential_expires_at,
      credential_version,must_change_credential,failed_attempts,locked_until,
      last_login_at,session_invalidated_at,web_access_revoked_at,created_at,updated_at
    from public.staff_accounts_safe where shop_id=p_shop_id
    order by staff_code,staff_id limit 100
  ) safe;
  select pg_catalog.jsonb_agg(role_key order by role_key) into v_owner_roles from (
    select 'pos_admin'::text role_key union select 'courier'::text
    union select permission.role_key from public.staff_role_permissions permission
      join app_private.task140_owner_only_staff_web_permissions() protected
        on protected.permission_key=permission.permission_key
      where permission.shop_id=p_shop_id and permission.enabled
  ) roles;
  if app_private.staff_web_runtime_lease_is_valid_v1(
    p_shop_id,p_staff_id,p_staff_web_session_id,p_session_token_hash,
    p_expected_credential_version,'staff.read'
  ) is not true or app_private.staff_web_runtime_lease_publishable_v1() is not true then
    raise exception 'TASK140F staff read lease expired before publication' using errcode='42501';
  end if;
  return pg_catalog.jsonb_build_object('ok',true,'code','success',
    'shop_id',p_shop_id,'actor_staff_id',p_staff_id,
    'staff_web_session_id',p_staff_web_session_id,'credential_version',p_expected_credential_version,
    'staff_accounts',v_rows,'owner_only_role_keys',v_owner_roles);
end;
$$;
$definition$;
    revoke all on function public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)
      from public, anon, authenticated, service_role;
    grant execute on function public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)
      to service_role;
    reader := 'public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)'::regprocedure;
  end if;
  if not exists (
    select 1 from pg_proc
    where oid = reader
      and md5(prosrc) = 'fcdb20fbb3d87cf31e3117ffb1e59ba4'
      and proargnames = array['p_shop_id','p_staff_id','p_staff_web_session_id','p_session_token_hash','p_expected_credential_version']
      and prorettype = 'jsonb'::regtype
      and prokind = 'f'
      and prolang = (select oid from pg_language where lanname = 'plpgsql')
      and not proretset
      and not proisstrict
      and pronargdefaults = 0
      and prosecdef
      and provolatile = 'v'
      and proparallel = 'u'
      and proconfig = array['search_path=""']
      and pg_get_userbyid(proowner) = 'postgres'
      and cardinality(proacl) = 2
      and proacl @> array['postgres=X/postgres'::aclitem, 'service_role=X/postgres'::aclitem]
  ) then
    raise exception 'Unexpected staff web reader definition or execute authority';
  end if;
end;
$migration$;
