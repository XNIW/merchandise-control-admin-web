-- Keep the existing keyset, amount and actor checks in a single private reader.
alter function public.payment_history_movements_v1(uuid,text,jsonb,uuid,uuid,text,integer) set schema app_private;
revoke all on function app_private.payment_history_movements_v1(uuid,text,jsonb,uuid,uuid,text,integer)
  from public, anon, authenticated, service_role;

create function public.payment_history_movements_v1(p_shop_id uuid,p_operation text,p_payload jsonb,
 p_staff_id uuid default null,p_staff_web_session_id uuid default null,p_session_token_hash text default null,
 p_credential_version integer default null) returns jsonb
language plpgsql volatile security definer set search_path='' as $$
declare
  technical boolean := p_operation in ('master_read','master_export');
  operation text;
  page jsonb;
  rows jsonb;
  has_receipts boolean;
  has_history boolean;
begin
  operation := case p_operation when 'master_read' then 'read' when 'master_export' then 'export' else p_operation end;
  if technical and (p_staff_id is not null or app_private.payment_history_master_actor_v1(p_shop_id) is null) then
    raise exception using errcode='42501',message='payment_history_permission_denied';
  end if;
  page := app_private.payment_history_movements_v1(p_shop_id,operation,p_payload,p_staff_id,
    p_staff_web_session_id,p_session_token_hash,p_credential_version);
  if technical then
    select exists(select 1 from public.pos_sales s where s.shop_id=p_shop_id and s.status='accepted'
      and (p_payload->>'from_date' is null or s.business_date >= (p_payload->>'from_date')::date)
      and (p_payload->>'to_date' is null or s.business_date <= (p_payload->>'to_date')::date)) into has_receipts;
    has_history := (page#>>'{result,totals,matched_count}')::bigint > 0;
    page := jsonb_set(page,'{result,source_mix}',to_jsonb(case when has_history and has_receipts then 'combined'
      when has_history then 'imported' when has_receipts then 'pos_receipt' else 'none' end));
    if app_private.payment_history_master_actor_v1(p_shop_id) is null then
      raise exception using errcode='42501',message='payment_history_permission_denied';
    end if;
  else
    select coalesce(jsonb_agg(jsonb_build_object(
      'id',item->'id','merchant_label',item->'merchant_label','active',item->'active',
      'business_ticks',item->'business_ticks','business_datetime',item->'business_datetime',
      'gross_clp',item->'gross_clp','fee_clp',item->'fee_clp','fee_vat_clp',item->'fee_vat_clp','net_clp',item->'net_clp',
      'movement_kind',item->'movement_kind','transaction_state',item->'transaction_state','external_id',item->'external_id'
    ) order by ord),'[]'::jsonb) into rows from jsonb_array_elements(page#>'{result,rows}') with ordinality as x(item,ord);
    page := jsonb_set(page,'{result,rows}',rows);
  end if;
  if not app_private.payment_history_publishable_v1() then
    raise exception using errcode='42501',message='payment_history_lease_expired';
  end if;
  return page;
end;$$;
revoke all on function public.payment_history_movements_v1(uuid,text,jsonb,uuid,uuid,text,integer) from public,anon;
grant execute on function public.payment_history_movements_v1(uuid,text,jsonb,uuid,uuid,text,integer) to authenticated,service_role;

-- The batch list supports undo by id and state. Its origin is already available in the Master reader.
alter function public.payment_history_request_v1(uuid,text,jsonb,uuid,uuid,text,integer) set schema app_private;
revoke all on function app_private.payment_history_request_v1(uuid,text,jsonb,uuid,uuid,text,integer)
  from public, anon, authenticated, service_role;
create function public.payment_history_request_v1(p_shop_id uuid,p_operation text,p_payload jsonb default '{}',
 p_staff_id uuid default null,p_staff_web_session_id uuid default null,p_session_token_hash text default null,
 p_credential_version integer default null) returns jsonb
language plpgsql volatile security definer set search_path='' as $$
declare reply jsonb; batches jsonb;
begin
  reply := app_private.payment_history_request_v1(p_shop_id,p_operation,p_payload,p_staff_id,
    p_staff_web_session_id,p_session_token_hash,p_credential_version);
  if p_operation in ('read','export') and jsonb_typeof(reply#>'{result,batches}')='array' then
    select coalesce(jsonb_agg(jsonb_build_object('batch_id',b->'batch_id','state',b->'state',
      'created_revision',b->'created_revision','cancelled_revision',b->'cancelled_revision',
      'created_at',b->'created_at') order by ord),'[]'::jsonb) into batches
    from jsonb_array_elements(reply#>'{result,batches}') with ordinality as x(b,ord);
    reply := jsonb_set(reply,'{result,batches}',batches);
  end if;
  return reply;
end;$$;
revoke all on function public.payment_history_request_v1(uuid,text,jsonb,uuid,uuid,text,integer) from public,anon;
grant execute on function public.payment_history_request_v1(uuid,text,jsonb,uuid,uuid,text,integer) to authenticated,service_role;
