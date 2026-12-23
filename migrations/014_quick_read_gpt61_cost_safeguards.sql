begin;
create or replace function public.quick_read_actual_spend_reserve(
  p_job_id text,
  p_token uuid,
  p_day date,
  p_api_key_id text,
  p_actual_usd numeric,
  p_hold_usd numeric
) returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog', 'public', 'quick_read_ops'
as $function$
declare
  v_actual numeric(12,8);
  v_held numeric(12,8);
  h record;
begin
  if p_job_id is null or p_job_id !~ '^[1-9][0-9]{0,18}$' or p_token is null
     or p_day is distinct from (now() at time zone 'UTC')::date
     or p_api_key_id is null or length(p_api_key_id) not between 1 and 200
     or p_actual_usd is null or p_actual_usd < 0 or p_actual_usd > 100000
     or p_hold_usd is distinct from 0.20::numeric then
    return jsonb_build_object('status','invalid');
  end if;

  insert into quick_read_ops.quick_read_actual_daily_spend(spend_day,api_key_id,actual_usd)
    values(p_day,p_api_key_id,p_actual_usd)
    on conflict(spend_day) do nothing;

  select actual_usd,held_usd into v_actual,v_held
  from quick_read_ops.quick_read_actual_daily_spend
  where spend_day=p_day and api_key_id=p_api_key_id
  for update;
  if not found then
    return jsonb_build_object('status','spend_key_mismatch');
  end if;

  if exists(select 1 from quick_read_ops.quick_read_actual_spend_holds
            where token=p_token and spend_day=p_day and job_id=p_job_id) then
    return jsonb_build_object('status','reserved','actual_usd',v_actual,'held_usd',v_held);
  end if;

  -- Costs are daily aggregates. A positive change proves at least one earlier
  -- Quick Read call has appeared in actual spend; release one matching hold.
  -- If several calls land in the same aggregate update, extra holds remain safe.
  if p_actual_usd>v_actual then
    select token,hold_usd into h
    from quick_read_ops.quick_read_actual_spend_holds
    where spend_day=p_day and hold_usd>0
    order by created_at,token limit 1 for update;
    if found then
      update quick_read_ops.quick_read_actual_spend_holds set hold_usd=0 where token=h.token;
      v_held:=greatest(0,v_held-h.hold_usd);
    end if;
  end if;

  v_actual:=greatest(v_actual,p_actual_usd);
  update quick_read_ops.quick_read_actual_daily_spend
    set actual_usd=v_actual,held_usd=v_held,updated_at=now()
    where spend_day=p_day;

  if v_actual+v_held+0.20::numeric>0.30::numeric then
    return jsonb_build_object('status','spending_stopped','actual_usd',v_actual,'held_usd',v_held,'limit_usd',0.30);
  end if;

  insert into quick_read_ops.quick_read_actual_spend_holds(token,spend_day,job_id,hold_usd)
    values(p_token,p_day,p_job_id,0.20);
  update quick_read_ops.quick_read_actual_daily_spend
    set held_usd=held_usd+0.20,updated_at=now() where spend_day=p_day;

  return jsonb_build_object('status','reserved','actual_usd',v_actual,'held_usd',v_held+0.20,'limit_usd',0.30);
end
$function$;

create or replace function public.quick_read_monthly_dispatch(p_job_id text, p_token uuid)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_month date := date_trunc('month', statement_timestamp() at time zone 'UTC')::date;
  v_baseline numeric;
  v_committed numeric;
  v_hash text;
  v_reserved constant numeric := 0.20;
begin
  perform 1 from public.quick_read_rollout_stop where id and enabled for share;
  if not found then return 'rollout_disabled'; end if;
  if v_month >= date '2026-12-01' then
    insert into quick_read_ops.monthly_request_baselines (month_start, opening_committed_usd, evidence)
      values (v_month, 0, 'Automatic UTC monthly opening for the guarded replacement Quick Reads pipeline.')
      on conflict (month_start) do nothing;
  end if;
  select opening_committed_usd into v_baseline from quick_read_ops.monthly_request_baselines
    where month_start=v_month for update;
  if not found then return 'spend_unavailable'; end if;
  select source_hash into v_hash from public.job_quick_reads
    where job_id=p_job_id and claim_token=p_token and status='running'
      and lease_until > clock_timestamp() for update;
  if not found then return 'busy'; end if;
  if exists (select 1 from quick_read_ops.monthly_paid_requests
    where token=p_token or (job_id=p_job_id and source_hash=v_hash)) then
    return 'paid_attempt_exists';
  end if;
  select coalesce(sum(coalesce(settled_usd,reserved_usd)),0) into v_committed
    from quick_read_ops.monthly_paid_requests where month_start=v_month;
  if v_baseline + v_committed + v_reserved > 10 then return 'spending_stopped'; end if;
  insert into quick_read_ops.monthly_paid_requests
    (token, month_start, job_id, source_hash, reserved_usd)
    values (p_token, v_month, p_job_id, v_hash, v_reserved)
    on conflict do nothing;
  if not found then return 'paid_attempt_exists'; end if;
  return 'dispatch';
end;
$function$;

create or replace function public.quick_read_monthly_settle(
  p_token uuid, p_input integer, p_cached integer, p_output integer, p_request_id text
) returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_cost numeric;
begin
  if p_input is null or p_cached is null or p_output is null
    or p_input not between 1 and 100000 or p_cached not between 0 and p_input
    or p_output not between 0 and 16000 or nullif(btrim(p_request_id),'') is null then
    return false;
  end if;
  v_cost := (p_input-p_cached)*0.000001 + p_cached*0.00000005 + p_output*0.000005;
  update quick_read_ops.monthly_paid_requests set settled_usd=v_cost, provider_request_id=p_request_id
    where token=p_token and settled_usd is null;
  if found then return true; end if;
  return exists (select 1 from quick_read_ops.monthly_paid_requests
    where token=p_token and settled_usd=v_cost and provider_request_id=p_request_id);
end;
$function$;
commit;