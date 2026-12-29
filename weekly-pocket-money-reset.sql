-- Weekly cash reset; Supabase Cron uses GMT/UTC.
create extension if not exists pg_cron with schema pg_catalog;
grant usage on schema cron to postgres;
grant all privileges on all tables in schema cron to postgres;

create table if not exists chorechamp_private.weekly_reset_settings(
 family_id uuid primary key references public.families(id) on delete cascade,
 enabled boolean not null default true
);
create table if not exists chorechamp_private.weekly_reset_log(
 family_id uuid not null references public.families(id) on delete cascade,
 week_start date not null,
 reset_at timestamptz not null,
 previous_balances jsonb not null,
 primary key(family_id,week_start)
);
alter table chorechamp_private.weekly_reset_settings enable row level security;
alter table chorechamp_private.weekly_reset_log enable row level security;
revoke all on chorechamp_private.weekly_reset_settings,chorechamp_private.weekly_reset_log from public,anon,authenticated;

create or replace function chorechamp_private.reset_weekly_pocket_money(p_at timestamptz default now())
returns integer language plpgsql security invoker set search_path='' as $$
declare local_time timestamp:=p_at at time zone 'Australia/Brisbane'; monday date; f uuid; prev jsonb; claimed int; total int:=0;
begin
 if extract(isodow from local_time)<>1 or local_time::time<time '09:00' then return 0;end if;
 monday:=local_time::date;
 for f in select family_id from chorechamp_private.weekly_reset_settings where enabled order by family_id loop
  -- Lock balances before recording and resetting; approvals serialize on the same rows.
  perform 1 from public.family_child_state where family_id=f order by profile_id for update;
  select jsonb_object_agg(profile_id,coalesce(data->'cash','0'::jsonb)) into prev from public.family_child_state where family_id=f;
  if prev is null then continue;end if;
  insert into chorechamp_private.weekly_reset_log(family_id,week_start,reset_at,previous_balances)
  values(f,monday,p_at,prev) on conflict(family_id,week_start) do nothing;
  get diagnostics claimed=row_count;
  if claimed=1 then
   update public.family_child_state set data=jsonb_set(data,'{cash}','0'::jsonb),updated_at=p_at where family_id=f;
   total:=total+1;
  end if;
 end loop;
 return total;
end;$$;
revoke all on function chorechamp_private.reset_weekly_pocket_money(timestamptz) from public,anon,authenticated;
grant execute on function chorechamp_private.reset_weekly_pocket_money(timestamptz) to postgres;

-- Enable the appropriate family in weekly_reset_settings privately before scheduling.
select cron.schedule('chorechamp-monday-pocket-money','0 23 * * 0','select chorechamp_private.reset_weekly_pocket_money();');
