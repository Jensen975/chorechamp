-- ChoreChamp family sharing actions. Applied to the existing Supabase schema.
-- Backup data is intentionally excluded from this public repository.

-- Parents review one submitted chore atomically; children cannot award cash.
create or replace function public.parent_review_chore(p_submission_id uuid,p_decision text) returns void language plpgsql security definer set search_path='' as $$
declare sub public.chore_submissions%rowtype; d jsonb; item jsonb; newchores jsonb; n int; total numeric;
begin
 if auth.uid() is null or p_decision not in ('approved','rejected') then raise exception 'Invalid review'; end if;
 select * into sub from public.chore_submissions where id=p_submission_id for update;
 if not found or not public.is_family_parent(sub.family_id) then raise exception 'Parent access required'; end if;
 if sub.status<>'pending' then raise exception 'Already reviewed'; end if;
 select data into d from public.family_child_state where family_id=sub.family_id and profile_id=sub.profile_id for update;
 select count(*),max((v->>'amount')::numeric) into n,total from jsonb_array_elements(d->'chores') v where v->>'name'=sub.chore_name and v->>'date'=sub.chore_date::text and v->>'status'='pending';
 if n<>1 or total is null or total<0 or total>100 then raise exception 'Matching saved chore invalid'; end if;
 select jsonb_agg(case when v->>'name'=sub.chore_name and v->>'date'=sub.chore_date::text and v->>'status'='pending' then v||jsonb_build_object('status',case when p_decision='approved' then 'approved' else 'todo' end) else v end order by ord) into newchores from jsonb_array_elements(d->'chores') with ordinality t(v,ord);
 d:=jsonb_set(d,'{chores}',newchores);
 if p_decision='approved' then d:=jsonb_set(d,'{cash}',to_jsonb(round(coalesce((d->>'cash')::numeric,0)+total,2)));end if;
 update public.family_child_state set data=d,updated_at=now() where family_id=sub.family_id and profile_id=sub.profile_id;
 update public.chore_submissions set status=p_decision where id=p_submission_id;
end; $$;
revoke all on function public.parent_review_chore(uuid,text) from public,anon,authenticated;
grant execute on function public.parent_review_chore(uuid,text) to authenticated;

-- No direct submission-table writes: authenticated RPCs enforce the transitions.
revoke insert,update,delete on public.chore_submissions,public.treat_requests from anon,authenticated;
revoke delete on public.family_child_state from anon,authenticated;
revoke all on function public.child_submit_chore(uuid,text,text,date) from public,anon;
grant execute on function public.child_submit_chore(uuid,text,text,date) to authenticated;
revoke execute on function public.is_family_member(uuid),public.is_family_parent(uuid),public.is_family_child(uuid,text),public.create_family(text) from public,anon;
grant execute on function public.is_family_member(uuid),public.is_family_parent(uuid),public.is_family_child(uuid,text),public.create_family(text) to authenticated;

create or replace function public.cc_profile_action(p_family_id uuid,p_profile_id text,p_action text,p_payload jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare d jsonb; chores jsonb; reqs jsonb; t jsonb; nm text; emoji text; amt numeric; cost int; today date:=(now() at time zone 'Australia/Brisbane')::date; weekend boolean; limitn int; isparent boolean; i int; prices jsonb; priceval jsonb; idx int; rid uuid;
begin
 if auth.uid() is null then raise exception 'Sign in required'; end if;
 isparent:=public.is_family_parent(p_family_id);
 if not isparent and not public.is_family_child(p_family_id,p_profile_id) then raise exception 'Not your profile';end if;
 if p_action='settings' then
  if not isparent then raise exception 'Parent access required';end if;
  if jsonb_typeof(p_payload->'prices')<>'object' then raise exception 'Invalid prices';end if;
  for priceval in select value from jsonb_each(p_payload->'prices') loop
   if jsonb_typeof(priceval)<>'number' or priceval::numeric<0 or priceval::numeric>100 then raise exception 'Invalid price';end if;
  end loop;
  insert into public.family_app_state(family_id,data) values (p_family_id,jsonb_build_object('prices',p_payload->'prices')) on conflict(family_id) do update set data=public.family_app_state.data||excluded.data,updated_at=now();
  return p_payload->'prices';
 end if;
 if p_action='reset_cash' then
  if not isparent then raise exception 'Parent access required';end if;
  update public.family_child_state set data=jsonb_set(data,'{cash}','0'::jsonb),updated_at=now() where family_id=p_family_id;
  return '{}'::jsonb;
 end if;
 select data into d from public.family_child_state where family_id=p_family_id and profile_id=p_profile_id for update;
 if not found then raise exception 'Child information not found';end if;
 chores:=coalesce(d->'chores','[]'::jsonb);reqs:=coalesce(d->'treatRequests','[]'::jsonb);
 weekend:=extract(isodow from today) in (6,7);limitn:=case when weekend then 2 else 1 end;
 if p_action in ('daily','choose') then
  for nm,emoji in select * from (values ('Going to bed on time','🌙'),('Being ready to leave on time','🎒')) fixed(n,e) where n='Going to bed on time' or not weekend loop
   if not exists(select 1 from jsonb_array_elements(chores) v where v->>'date'=today::text and v->>'name'=nm) then chores:=chores||jsonb_build_array(jsonb_build_object('name',nm,'emoji',emoji,'amount',3.33,'status','todo','date',today::text,'fixed',true));end if;
  end loop;
  if d->>'dailyGameDate' is distinct from today::text then d:=d||jsonb_build_object('dailyGameDate',today::text,'dailyGamePoints',0);end if;
  if p_action='choose' then
   nm:=trim(p_payload->>'name'); if nm is null or length(nm)=0 or length(nm)>100 then raise exception 'Invalid chore';end if;
   if (select count(*) from jsonb_array_elements(chores) v where v->>'date'=today::text and not coalesce((v->>'fixed')::boolean,false))>=limitn then raise exception 'Daily choice limit reached';end if;
   if exists(select 1 from jsonb_array_elements(chores) v where v->>'date'=today::text and lower(v->>'name')=lower(nm)) then raise exception 'Already selected';end if;
   if nm='Tidy your room' and exists(select 1 from jsonb_array_elements(chores) v where lower(v->>'name')=lower(nm) and v->>'date'>=(today-(extract(isodow from today)::int-1))::text and v->>'date'<=today::text and not coalesce((v->>'fixed')::boolean,false)) then raise exception 'Available again next week';end if;
   select data->'prices' into prices from public.family_app_state where family_id=p_family_id;
   emoji:=case nm when 'Tidy your room' then '🛏️' when 'Feed the dogs' then '🐶' when 'Vacuum the lounge' then '🧹' when 'Take out the rubbish' then '🗑️' when 'Pack the dishwasher' then '🍽️' when 'Unpack the dishwasher' then '🍴' else null end;
   if emoji is null then
    if not isparent then raise exception 'Only a parent can add custom chores';end if;
    emoji:='⭐';amt:=(p_payload->>'amount')::numeric;
   else amt:=coalesce((prices->>nm)::numeric,3.33);end if;
   if amt is null or amt<0 or amt>100 then raise exception 'Invalid amount';end if;
   chores:=chores||jsonb_build_array(jsonb_build_object('name',nm,'emoji',emoji,'amount',round(amt,2),'status','todo','date',today::text,'fixed',false));
  end if;
  d:=jsonb_set(d,'{chores}',chores);
 elsif p_action='request_treat' then
  if isparent then raise exception 'Child account required';end if;
  nm:=p_payload->>'name';cost:=case nm when 'Small Chocolate' then 20 when 'Bag of chips' then 30 else null end;
  if cost is null then raise exception 'Invalid treat';end if;
  if coalesce((d->>'points')::int,0)<cost then raise exception 'Not enough points';end if;
  if exists(select 1 from jsonb_array_elements(reqs) v where v->>'name'=nm and v->>'status'='pending') then raise exception 'Already requested';end if;
  insert into public.treat_requests(family_id,profile_id,treat_name,points_cost,requested_by) values(p_family_id,p_profile_id,nm,cost,auth.uid()) returning id into rid;
  d:=jsonb_set(d,'{treatRequests}',reqs||jsonb_build_array(jsonb_build_object('id',rid,'name',nm,'cost',cost,'status','pending','date',today::text)));
 elsif p_action='review_treat' then
  if not isparent then raise exception 'Parent access required';end if;idx:=(p_payload->>'index')::int;
  if idx is null or idx<0 or idx>=jsonb_array_length(reqs) then raise exception 'Invalid request';end if;
  t:=reqs->idx;if t->>'status'<>'pending' or t->>'name' is distinct from p_payload->>'name' or t->>'date' is distinct from p_payload->>'date' then raise exception 'Request has changed';end if;
  if p_payload->>'decision' not in ('approved','rejected') then raise exception 'Invalid review';end if;
  cost:=(t->>'cost')::int;
  if p_payload->>'decision'='approved' then
   if cost is null or cost<=0 or (d->>'points')::int<cost then raise exception 'Not enough points';end if;
   d:=jsonb_set(d,'{points}',to_jsonb((d->>'points')::int-cost));
   d:=jsonb_set(d,'{treatHistory}',jsonb_build_array(jsonb_build_object('name',t->>'name','cost',cost,'date',today::text))||coalesce(d->'treatHistory','[]'::jsonb));
  end if;
  reqs:=jsonb_set(reqs,array[idx::text,'status'],to_jsonb(case when p_payload->>'decision'='approved' then 'approved' else 'declined' end));
  d:=jsonb_set(d,'{treatRequests}',reqs);
  if t ? 'id' then update public.treat_requests set status=p_payload->>'decision' where id=(t->>'id')::uuid and family_id=p_family_id and profile_id=p_profile_id and status='pending';end if;
 else raise exception 'Unknown action';end if;
 update public.family_child_state set data=d,updated_at=now() where family_id=p_family_id and profile_id=p_profile_id;
 return d;
end;$$;
revoke all on function public.cc_profile_action(uuid,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.cc_profile_action(uuid,text,text,jsonb) to authenticated;

create or replace function public.cc_get_prices(p_family_id uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare p jsonb;begin if auth.uid() is null or not public.is_family_member(p_family_id) then raise exception 'Family access required';end if;
 select data->'prices' into p from public.family_app_state where family_id=p_family_id;return coalesce(p,'{}'::jsonb);end;$$;
revoke all on function public.cc_get_prices(uuid) from public,anon,authenticated;
grant execute on function public.cc_get_prices(uuid) to authenticated;


create schema if not exists chorechamp_private;
revoke all on schema chorechamp_private from public,anon,authenticated;
create table if not exists chorechamp_private.game_challenges(
 id uuid primary key default gen_random_uuid(), family_id uuid not null references public.families(id), profile_id text not null, user_id uuid not null references auth.users(id), answer text not null, numeric_answer boolean not null default false, created_at timestamptz not null default now(), used boolean not null default false);
alter table chorechamp_private.game_challenges enable row level security;
revoke all on chorechamp_private.game_challenges from public,anon,authenticated;
create or replace function public.cc_game_start(p_family_id uuid,p_profile_id text,p_game text,p_level text) returns jsonb language plpgsql security definer set search_path='' as $$
declare q text;a text;w text;x int;y int;z int;rid uuid;isnum boolean:=false;
begin
 if auth.uid() is null or not public.is_family_child(p_family_id,p_profile_id) then raise exception 'Child access required';end if;
 if p_level not in ('easy','medium','hard') then raise exception 'Invalid difficulty';end if;
 if not exists(select 1 from public.family_child_state where family_id=p_family_id and profile_id=p_profile_id) then raise exception 'Profile not found';end if;
 if p_game='math' then
  isnum:=true;x:=3+floor(random()*case p_level when 'easy' then 12 else 24 end)::int;y:=3+floor(random()*12)::int;z:=5+floor(random()*20)::int;
  if p_level='easy' then q:='What is '||x||' × '||y||'?';a:=(x*y)::text;
  elsif p_level='medium' then q:='Solve for x: 3x + '||z||' = '||(3*x+z);a:=x::text;
  else q:='What is ('||x||' × '||y||') ÷ '||y||' + '||(2*x)||'?';a:=(3*x)::text;end if;
 elsif p_game='trivia' then
  select question,answer into q,a from (values 
  ('easy','Which planet is known as the Red Planet?','mars'),('easy','What is the chemical symbol for water?','h2o'),('easy','What is the largest ocean on Earth?','pacific'),('easy','How many sides does a hexagon have?','6'),('easy','What gas do plants absorb?','carbon dioxide'),
  ('medium','What is the chemical symbol for gold?','au'),('medium','Which part of a cell contains most of its genetic material?','nucleus'),('medium','What is the capital city of Japan?','tokyo'),('medium','What is the square root of 196?','14'),('medium','Which layer of Earth lies between the crust and core?','mantle'),
  ('hard','What is the powerhouse of the cell commonly called?','mitochondria'),('hard','What is the process by which plants lose water vapour through leaves?','transpiration'),('hard','Which scientist proposed the three laws of motion?','newton'),('hard','What is the term for a word that reads the same forwards and backwards?','palindrome'),('hard','What is the smallest prime number greater than 50?','53')) bank(level,question,answer) where level=p_level order by random() limit 1;
 elsif p_game='word' then
  select word into a from (values ('easy','planet'),('easy','journey'),('easy','library'),('easy','picture'),('easy','diamond'),('medium','astronomy'),('medium','ecosystem'),('medium','velocity'),('medium','microscope'),('medium','algorithm'),('hard','photosynthesis'),('hard','consequence'),('hard','hypothesis'),('hard','architecture'),('hard','conscientious')) bank(level,word) where level=p_level order by random() limit 1;
  select string_agg(substr(a,i,1),'' order by random()) into w from generate_series(1,length(a)) i;if w=a then w:=reverse(a);end if;q:='Unscramble this word: '||w;
 else raise exception 'Invalid game';end if;
 delete from chorechamp_private.game_challenges where user_id=auth.uid() and created_at<now()-interval '1 day';
 insert into chorechamp_private.game_challenges(family_id,profile_id,user_id,answer,numeric_answer) values(p_family_id,p_profile_id,auth.uid(),a,isnum) returning id into rid;
 return jsonb_build_object('id',rid,'question',q);
end;$$;
create or replace function public.cc_game_answer(p_challenge_id uuid,p_answer text) returns jsonb language plpgsql security definer set search_path='' as $$
declare c chorechamp_private.game_challenges%rowtype;d jsonb;today date:=(now() at time zone 'Australia/Brisbane')::date;correct boolean:=false;earned int:=0;n int;
begin
 if auth.uid() is null then raise exception 'Sign in required';end if;
 select * into c from chorechamp_private.game_challenges where id=p_challenge_id and user_id=auth.uid() for update;
 if not found or not public.is_family_child(c.family_id,c.profile_id) or c.used or c.created_at<now()-interval '10 minutes' then raise exception 'Challenge unavailable';end if;
 update chorechamp_private.game_challenges set used=true where id=c.id;
 if c.numeric_answer then begin correct:=trim(p_answer)::numeric=c.answer::numeric;exception when invalid_text_representation or numeric_value_out_of_range then correct:=false;end;else correct:=lower(trim(p_answer))=c.answer;end if;
 if correct then
 select data into d from public.family_child_state where family_id=c.family_id and profile_id=c.profile_id for update;
 if not found then raise exception 'Profile unavailable';end if;
 n:=case when d->>'dailyGameDate'=today::text then coalesce((d->>'dailyGamePoints')::int,0) else 0 end;
 earned:=greatest(0,least(5,60-n));
 d:=d||jsonb_build_object('points',coalesce((d->>'points')::int,0)+earned,'dailyGameDate',today::text,'dailyGamePoints',n+earned);
 update public.family_child_state set data=d,updated_at=now() where family_id=c.family_id and profile_id=c.profile_id;
 end if;
 return jsonb_build_object('correct',coalesce(correct,false),'earned',earned,'answer',c.answer);
end;$$;
revoke all on function public.cc_game_start(uuid,text,text,text),public.cc_game_answer(uuid,text) from public,anon,authenticated;
grant execute on function public.cc_game_start(uuid,text,text,text),public.cc_game_answer(uuid,text) to authenticated;

alter policy "Members can view their family members" on public.family_members to authenticated using (user_id=(select auth.uid()) or public.is_family_parent(family_id));revoke execute on function public.rls_auto_enable() from public,anon,authenticated;