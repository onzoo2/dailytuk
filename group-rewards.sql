-- 그룹별(주 1·3·5회) 상금 정산 마이그레이션 — 여러 번 실행해도 안전해요.
alter table public.seasons add column if not exists group_rewards boolean not null default false;
update public.seasons set group_rewards = true where number >= 2 and not exists (select 1 from public.weekly_settlements w where w.season_id = seasons.id);

create table if not exists public.weekly_group_pools (
  season_id         int not null,
  week_no           int not null,
  goal              int not null,
  members           int not null,
  achievers         int not null,
  pool              int not null,
  reward_per_person int not null,
  primary key (season_id, week_no, goal),
  foreign key (season_id, week_no) references public.weekly_settlements(season_id, week_no) on delete cascade
);
alter table public.weekly_group_pools enable row level security;
revoke all on public.weekly_group_pools from anon, authenticated;

create or replace function public._settle_calc(p_season int, p_week int)
returns table (eid bigint, pid uuid, name text, goal int, cnt int, deduction int, ok boolean, reward int, grp int)
language sql stable security definer set search_path = public, extensions as $$
  with g as (
    select case when (select group_rewards from seasons where id = p_season) then r.goal else 0 end as grp, r.*
    from _settle_rows(p_season, p_week) r
  ), pl as (
    select grp, sum(deduction)::int as pool, (count(*) filter (where ok))::int as n from g group by grp
  )
  select g.eid, g.pid, g.name, g.goal, g.cnt, g.deduction, g.ok,
         case when g.ok and pl.n > 0 then pl.pool / pl.n else 0 end, g.grp
  from g join pl on pl.grp = g.grp
$$;

create or replace function public._week_json(p_season int, p_week int) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
declare s seasons; ws weekly_settlements; v_lines json; v_groups json; v_pool int; v_n int;
begin
  select * into s from seasons where id = p_season;
  select * into ws from weekly_settlements where season_id = p_season and week_no = p_week;
  if found then
    select coalesce(json_agg(json_build_object('eid', l.enrollment_id, 'name', p.name, 'goal', l.goal,
             'count', l.challenge_count, 'deduction', l.deduction, 'ok', l.challenge_count >= l.goal,
             'reward', l.reward, 'paid', l.paid) order by p.name), '[]'::json) into v_lines
    from settlement_lines l
    join enrollments e on e.id = l.enrollment_id
    join participants p on p.id = e.participant_id
    where l.season_id = p_season and l.week_no = p_week;
    select coalesce(json_agg(json_build_object('goal', g.goal, 'members', g.members, 'achievers', g.achievers,
             'pool', g.pool, 'reward', g.reward_per_person) order by g.goal), '[]'::json) into v_groups
    from weekly_group_pools g where g.season_id = p_season and g.week_no = p_week;
    return json_build_object('week', p_week, 'final', true, 'closed', true, 'started', true, 'grouped', s.group_rewards,
      'finalized_at', ws.finalized_at, 'pool', ws.pool, 'achievers', ws.achiever_count,
      'reward', ws.reward_per_person, 'groups', v_groups, 'lines', v_lines);
  end if;
  select coalesce(sum(r.deduction), 0)::int, (count(*) filter (where r.ok))::int into v_pool, v_n
  from _settle_calc(p_season, p_week) r;
  select coalesce(json_agg(json_build_object('eid', r.eid, 'name', r.name, 'goal', r.goal, 'count', r.cnt,
           'deduction', r.deduction, 'ok', r.ok, 'reward', r.reward, 'paid', false)
           order by r.name), '[]'::json) into v_lines
  from _settle_calc(p_season, p_week) r;
  select coalesce(json_agg(x order by (x->>'goal')::int), '[]'::json) into v_groups from (
    select json_build_object('goal', r.goal, 'members', count(*), 'achievers', (count(*) filter (where r.ok))::int,
             'pool', sum(r.deduction)::int,
             'reward', case when count(*) filter (where r.ok) > 0 then sum(r.deduction)::int / (count(*) filter (where r.ok))::int else 0 end) as x
    from _settle_calc(p_season, p_week) r where s.group_rewards group by r.goal) q;
  return json_build_object('week', p_week, 'final', false, 'grouped', s.group_rewards,
    'closed', now() >= _deadline(s.starts_on, p_week),
    'started', _today() >= s.starts_on + (p_week - 1) * 7,
    'pool', v_pool, 'achievers', v_n,
    'reward', case when not s.group_rewards and v_n > 0 then v_pool / v_n else 0 end,
    'groups', v_groups, 'lines', v_lines);
end $$;

create or replace function public.admin_finalize(p_token text, p_season_id int, p_week_no int) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare s seasons; v_pool int; v_n int; v_reward int;
begin
  perform _admin(p_token);
  select * into s from seasons where id = p_season_id;
  if not found or p_week_no < 1 or p_week_no > (s.ends_on - s.starts_on + 1) / 7 then
    raise exception '주차를 다시 확인해 주세요.';
  end if;
  if now() < _deadline(s.starts_on, p_week_no) then
    raise exception '아직 마감 전이에요. 그 주가 끝난 다음 날 낮 12시 이후에 확정할 수 있어요.';
  end if;
  if exists (select 1 from weekly_settlements where season_id = p_season_id and week_no = p_week_no) then
    raise exception '이미 확정된 주예요. 다시 계산하려면 먼저 확정을 풀어 주세요.';
  end if;
  select coalesce(sum(deduction), 0)::int, (count(*) filter (where ok))::int into v_pool, v_n
  from _settle_calc(p_season_id, p_week_no);
  -- 한 풀로 나누는 시즌만 1인 리워드가 하나로 정해진다(그룹 정산 시즌은 그룹별 값을 따로 저장)
  v_reward := case when not s.group_rewards and v_n > 0 then v_pool / v_n else 0 end;
  insert into weekly_settlements (season_id, week_no, pool, achiever_count, reward_per_person)
  values (p_season_id, p_week_no, v_pool, v_n, v_reward);
  insert into settlement_lines (season_id, week_no, enrollment_id, goal, challenge_count, deduction, reward)
  select p_season_id, p_week_no, r.eid, r.goal, r.cnt, r.deduction, r.reward
  from _settle_calc(p_season_id, p_week_no) r;
  if s.group_rewards then
    insert into weekly_group_pools (season_id, week_no, goal, members, achievers, pool, reward_per_person)
    select p_season_id, p_week_no, r.goal, count(*)::int, (count(*) filter (where r.ok))::int, sum(r.deduction)::int,
           case when count(*) filter (where r.ok) > 0 then sum(r.deduction)::int / (count(*) filter (where r.ok))::int else 0 end
    from _settle_calc(p_season_id, p_week_no) r group by r.goal;
  end if;
end $$;

create or replace function public.get_state(p_token text default null) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  me participants; has_me boolean := false; expired boolean := false; s seasons;
  v_people json := '[]'; v_posts json := '[]'; v_settled json := '[]'; v_me json; v_mine json := '[]';
  v_seasons json; v_season json; v_rejoin json;
begin
  if coalesce(p_token, '') <> '' then
    select p.* into me from sessions x join participants p on p.id = x.participant_id
    where x.token = p_token and x.expires_at > now();
    has_me := found; expired := not found;
  end if;
  s := _current_season();
  select coalesce(json_agg(json_build_object('id', id, 'number', number, 'starts_on', starts_on, 'ends_on', ends_on)
         order by number), '[]'::json) into v_seasons from seasons;

  if s.id is not null then
    v_season := json_build_object('id', s.id, 'number', s.number, 'starts_on', s.starts_on,
                                  'ends_on', s.ends_on, 'weekly_deposit', s.weekly_deposit, 'group_rewards', s.group_rewards);
    select coalesce(json_agg(json_build_object('id', p.id, 'name', p.name, 'avatar', p.avatar, 'eid', e.id, 'types', e.goal_types,
             'goal', e.weekly_goal, 'channel', e.main_channel_url,
             'total', (select count(*) from posts po where po.participant_id = p.id),
             'rally', r.cur, 'best', r.best) order by p.name), '[]'::json) into v_people
    from enrollments e join participants p on p.id = e.participant_id
    cross join lateral _rally(p.id) r
    where e.season_id = s.id;

    select coalesce(json_agg(json_build_object('id', po.id, 'pid', po.participant_id, 'url', po.url,
             'type', po.content_type, 'on', po.published_on, 'week', po.week_no, 'counts', po.counts_for_challenge,
             'at', extract(epoch from po.created_at) * 1000,
             'cheers', (select count(*) from cheers c where c.post_id = po.id),
             'cheered', has_me and exists (select 1 from cheers c where c.post_id = po.id and c.participant_id = me.id))
             order by po.created_at desc), '[]'::json) into v_posts
    from posts po join enrollments e on e.id = po.enrollment_id
    where e.season_id = s.id;

    select coalesce(json_agg(json_build_object('week', ws.week_no, 'pool', ws.pool, 'achievers', ws.achiever_count,
             'reward', ws.reward_per_person,
             'groups', (select coalesce(json_agg(json_build_object('goal', g.goal, 'members', g.members, 'achievers', g.achievers,
                          'pool', g.pool, 'reward', g.reward_per_person) order by g.goal), '[]'::json)
                        from weekly_group_pools g where g.season_id = ws.season_id and g.week_no = ws.week_no))
             order by ws.week_no), '[]'::json) into v_settled
    from weekly_settlements ws where ws.season_id = s.id;

    if has_me then
      select coalesce(json_agg(json_build_object('week', l.week_no, 'goal', l.goal, 'count', l.challenge_count,
               'deduction', l.deduction, 'reward', l.reward, 'paid', l.paid) order by l.week_no), '[]'::json) into v_mine
      from settlement_lines l join enrollments e on e.id = l.enrollment_id
      where l.season_id = s.id and e.participant_id = me.id;
    end if;
  end if;

  if has_me then
    v_me := json_build_object('id', me.id, 'name', me.name, 'avatar', me.avatar, 'is_admin', me.is_admin,
      'enrolled', s.id is not null and exists (select 1 from enrollments where participant_id = me.id and season_id = s.id),
      'prev', (select json_build_object('types', e.goal_types, 'goal', e.weekly_goal, 'channel', e.main_channel_url)
               from enrollments e join seasons se on se.id = e.season_id
               where e.participant_id = me.id order by se.number desc limit 1));
    if s.id is not null and s.rejoin_from is not null
       and exists (select 1 from enrollments where participant_id = me.id and season_id = s.id) then
      v_rejoin := json_build_object('from', s.rejoin_from, 'until', s.rejoin_until, 'fee', s.rejoin_fee,
        'pay_info', s.pay_info, 'pay_due', s.pay_due, 'refund_on', s.refund_on,
        'open', _today() between s.rejoin_from and s.rejoin_until,
        'answer', (select answer from season_intents where participant_id = me.id and season_id = s.id));
    end if;
  end if;

  return json_build_object('now_ms', extract(epoch from now()) * 1000, 'today', _today(),
    'season', v_season, 'seasons', v_seasons, 'people', v_people, 'posts', v_posts,
    'settled', v_settled, 'me', v_me, 'mine', v_mine, 'rejoin', v_rejoin, 'expired', expired);
end $$;

create or replace function public.admin_data(p_token text, p_season_id int default null) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
declare me participants; s seasons; v_parts json; v_weeks json; v_seasons json;
begin
  me := _admin(p_token);
  if p_season_id is null then s := _current_season(); else select * into s from seasons where id = p_season_id; end if;
  select coalesce(json_agg(json_build_object('id', id, 'number', number, 'starts_on', starts_on, 'ends_on', ends_on)
         order by number), '[]'::json) into v_seasons from seasons;
  select coalesce(json_agg(json_build_object('id', p.id, 'name', p.name, 'avatar', p.avatar, 'is_admin', p.is_admin,
           'has_pin', p.pin_hash is not null,
           'intent', (select i.answer from season_intents i where i.participant_id = p.id and i.season_id = s.id),
           'e', (select json_build_object('id', e.id, 'types', e.goal_types, 'goal', e.weekly_goal, 'channel', e.main_channel_url)
                 from enrollments e where e.participant_id = p.id and e.season_id = s.id)) order by p.name), '[]'::json)
    into v_parts from participants p;
  if s.id is not null then
    select coalesce(json_agg(_week_json(s.id, g.w) order by g.w), '[]'::json) into v_weeks
    from generate_series(1, (s.ends_on - s.starts_on + 1) / 7) g(w);
  end if;
  return json_build_object('season', case when s.id is null then null else
      json_build_object('id', s.id, 'number', s.number, 'starts_on', s.starts_on, 'ends_on', s.ends_on, 'weekly_deposit', s.weekly_deposit,
        'rejoin_from', s.rejoin_from, 'rejoin_until', s.rejoin_until, 'rejoin_fee', s.rejoin_fee,
        'pay_info', s.pay_info, 'pay_due', s.pay_due, 'refund_on', s.refund_on,
        'enrolled', (select count(*) from enrollments where season_id = s.id),
        'posts', (select count(*) from posts po join enrollments en on en.id = po.enrollment_id where en.season_id = s.id),
        'settled', (select count(*) from weekly_settlements where season_id = s.id),
        'group_rewards', s.group_rewards) end,
    'seasons', v_seasons, 'participants', v_parts, 'weeks', coalesce(v_weeks, '[]'::json));
end $$;

create or replace function public.enroll(p_token text, p_goal_types text[], p_weekly_goal int, p_main_channel_url text default null)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare me participants; s seasons; e enrollments; v_ch text := nullif(btrim(coalesce(p_main_channel_url, '')), '');
begin
  me := _auth(p_token);
  s := _current_season();
  if s.id is null then raise exception '열려 있는 시즌이 없어요. 운영자에게 문의해 주세요.'; end if;
  if _today() > s.ends_on then raise exception '이번 시즌은 끝났어요. 다음 시즌에서 만나요.'; end if;
  perform _check_goal(p_goal_types, p_weekly_goal);
  if s.group_rewards and p_weekly_goal not in (1, 3, 5) then raise exception '이번 시즌은 주 1회, 3회, 5회 중에서 골라 주세요.'; end if;
  if v_ch is not null and (v_ch !~* '^https?://\S+$' or char_length(v_ch) > 300) then
    raise exception '대표 채널 주소는 https:// 로 시작하게 적어 주세요. 비워 둬도 돼요.';
  end if;
  select * into e from enrollments where participant_id = me.id and season_id = s.id;
  if found then
    if _today() >= s.starts_on then
      raise exception '시즌이 시작된 뒤에는 목표를 바꿀 수 없어요. 변경이 필요하면 운영자에게 알려 주세요.';
    end if;
    update enrollments set goal_types = p_goal_types, weekly_goal = p_weekly_goal, main_channel_url = v_ch where id = e.id;
  else
    insert into enrollments (participant_id, season_id, goal_types, weekly_goal, main_channel_url)
    values (me.id, s.id, p_goal_types, p_weekly_goal, v_ch);
  end if;
  return json_build_object('ok', true);
end $$;

create or replace function public.admin_set_enrollment(p_token text, p_participant uuid, p_season_id int,
  p_goal_types text[], p_weekly_goal int, p_main_channel_url text default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_eid bigint;
begin
  perform _admin(p_token);
  perform _check_goal(p_goal_types, p_weekly_goal);
  if (select group_rewards from seasons where id = p_season_id) and p_weekly_goal not in (1, 3, 5) then
    raise exception '이 시즌은 주 1회, 3회, 5회 중에서 골라 주세요.';
  end if;
  insert into enrollments (participant_id, season_id, goal_types, weekly_goal, main_channel_url)
  values (p_participant, p_season_id, p_goal_types, p_weekly_goal, nullif(btrim(coalesce(p_main_channel_url, '')), ''))
  on conflict (participant_id, season_id) do update
    set goal_types = excluded.goal_types, weekly_goal = excluded.weekly_goal, main_channel_url = excluded.main_channel_url
  returning id into v_eid;
  update posts set counts_for_challenge = content_type = any(p_goal_types) where enrollment_id = v_eid;
end $$;

create or replace function public.admin_create_season(p_token text, p_number int, p_starts_on date, p_ends_on date) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _admin(p_token);
  if p_number is null or p_starts_on is null or p_ends_on is null then raise exception '번호, 시작일, 종료일을 모두 채워 주세요.'; end if;
  if p_ends_on < p_starts_on or (p_ends_on - p_starts_on + 1) % 7 <> 0 then
    raise exception '기간은 7일 단위로 떨어져야 해요. (예: 4주면 시작일부터 28일째 되는 날이 종료일이에요)';
  end if;
  if exists (select 1 from seasons where number = p_number) then raise exception '이미 있는 시즌 번호예요.'; end if;
  if exists (select 1 from seasons where p_starts_on <= ends_on and p_ends_on >= starts_on) then
    raise exception '다른 시즌과 기간이 겹쳐요. 날짜를 다시 확인해 주세요.';
  end if;
  insert into seasons (number, starts_on, ends_on, group_rewards) values (p_number, p_starts_on, p_ends_on, p_number >= 2);
end $$;

revoke execute on function public._settle_calc(int, int) from public, anon, authenticated;
