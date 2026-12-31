begin;
set local statement_timeout = '25s';
set local application_name = :'worker';
-- B attende il segnale di A, senza contendere l'advisory lock.
\if :second
do $$
begin
  while not exists (
    select from pg_locks where locktype = 'advisory'
      and classid = 32101 and objid = 32102 and granted
  ) loop
    perform pg_sleep(0.05);
  end loop;
end;
$$;
\endif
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
select concat_ws(
  '|',
  result.payload ->> 'status',
  result.payload ->> 'orderId',
  result.payload #>> '{payment,method}',
  result.payload ->> 'idempotent'
)
from (
  select public.customer_order_create_v2(
    :'quote_id'::uuid,
    2,
    'pay_at_pickup',
    '97000000-0000-4000-8000-000000032104'
  ) as payload
) result;
reset role;
\if :second
\else
-- Solo il blocco effettivo di B nella RPC consente ad A di concludere.
do $$
begin
  perform pg_advisory_xact_lock(32101, 32102);
  loop
    perform pg_stat_clear_snapshot();
    exit when exists (
      select from pg_stat_activity
      where application_name = 'task032-b' and datname = current_database()
        and state = 'active' and pg_backend_pid() = any(pg_blocking_pids(pid))
    );
    perform pg_sleep(0.05);
  end loop;
end;
$$;
\endif
commit;
