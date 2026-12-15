begin;
set local role postgres;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(12);
create temp table fixture140f as select gen_random_uuid() shop,gen_random_uuid() other_shop,
  gen_random_uuid() actor,gen_random_uuid() target,gen_random_uuid() suspended,
  gen_random_uuid() protected_target,gen_random_uuid() actor_session,gen_random_uuid() foreign_staff,
  'T140F_'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12)) code,
  'sha256:'||encode(extensions.gen_random_bytes(32),'hex') token_hash,
  '$scrypt-v1$n=16384,r=8,p=1,l=64$'||encode(extensions.gen_random_bytes(16),'hex')||'$'||encode(extensions.gen_random_bytes(64),'hex') hash;
grant select on fixture140f to service_role;
insert into public.shops(shop_id,shop_code,shop_name,shop_status)
select shop,code,'TASK140F owned rollback fixture','active' from fixture140f
union all select other_shop,code||'_B','TASK140F owned other shop','active' from fixture140f;
insert into public.staff_role_permissions(shop_id,role_key,permission_key,enabled)
select shop,'manager',permission,true from fixture140f,unnest(array['staff.read','staff.write']) permission;
insert into public.staff_accounts(staff_id,shop_id,staff_code,display_name,role_key,status,
 credential_kind,credential_hash,credential_updated_at,credential_status,credential_version,must_change_credential)
select actor,shop,'ACTOR','TASK140F actor','manager','active','pin',hash,now(),'active',1,false from fixture140f
union all select target,shop,'TARGET','TASK140F target','manager','active','pin',hash,now(),'active',1,false from fixture140f
union all select suspended,shop,'SUSPENDED','TASK140F suspended','manager','suspended','pin',hash,now(),'active',1,false from fixture140f
union all select protected_target,shop,'PROTECTED','TASK140F protected','pos_admin','active','pin',hash,now(),'active',1,false from fixture140f
union all select foreign_staff,other_shop,'FOREIGN','TASK140F foreign shop','manager','active','pin',hash,now(),'active',1,false from fixture140f;
insert into public.staff_web_sessions(staff_web_session_id,shop_id,staff_id,session_token_hash,staff_credential_version,status,issued_at,expires_at)
select actor_session,shop,actor,token_hash,1,'active',now()-interval '1 minute',now()+interval '1 hour' from fixture140f;
set local request.jwt.claim.role = 'service_role';
set local request.jwt.claims = '{"role":"service_role"}';
select ok(to_regprocedure('public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)') is not null,'lease-bound staff list exists');
-- Below calls exercise the actual DB boundary, never stub its authorization.
set local role service_role;
create temp table read140f as select public.staff_web_staff_read_v1(shop,actor,actor_session,token_hash,1) result from fixture140f;
select is((select result->>'code' from read140f),'success','real lease-bound staff read admitted');
select is((select jsonb_array_length(result->'staff_accounts') from read140f),4,'bounded read includes only owned shop staff');
select ok((select not exists(select 1 from jsonb_array_elements(result->'staff_accounts') row where row ?| array['credential_hash','session_token_hash']) from read140f),'read payload never includes credential or token hashes');
select ok((select result->'owner_only_role_keys' @> '["pos_admin","courier"]'::jsonb and not (result->'owner_only_role_keys' ? 'manager') from read140f),'protected roles preserve ordinary manager reset capability');
select is((select public.staff_web_staff_read_v1(other_shop,actor,actor_session,token_hash,1)->>'code' from fixture140f),'permission_denied','cross-shop read denied');
select is((select public.staff_web_staff_read_v1(shop,actor,actor_session,null,1)->>'code' from fixture140f),'permission_denied','null token binding denied');
select is((select public.staff_web_staff_read_v1(shop,actor,actor_session,token_hash,2)->>'code' from fixture140f),'permission_denied','stale credential version denied');
select is((select public.staff_web_staff_read_v1(shop,actor,actor_session,'sha256:'||repeat('0',64),1)->>'code' from fixture140f),'permission_denied','wrong token binding denied');
set local role postgres;
select ok(not has_function_privilege('anon','public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)','EXECUTE') and not has_function_privilege('authenticated','public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)','EXECUTE') and has_function_privilege('service_role','public.staff_web_staff_read_v1(uuid,uuid,uuid,text,integer)','EXECUTE'),'RPC is service-only, no new browser grant');
update public.staff_role_permissions set enabled=false where shop_id=(select shop from fixture140f) and role_key='manager' and permission_key='staff.read';
set local role service_role;
select is((select public.staff_web_staff_read_v1(shop,actor,actor_session,token_hash,1)->>'code' from fixture140f),'permission_denied','revoked read permission denied');
set local role postgres;
update public.staff_role_permissions set enabled=true where shop_id=(select shop from fixture140f) and role_key='manager' and permission_key='staff.read';
update public.staff_web_sessions set status='revoked',revoked_at=now(),revoked_reason='TASK140F owned negative' where staff_web_session_id=(select actor_session from fixture140f);
set local role service_role;
select is((select public.staff_web_staff_read_v1(shop,actor,actor_session,token_hash,1)->>'code' from fixture140f),'permission_denied','revoked session read denied');
select * from finish();
rollback;
