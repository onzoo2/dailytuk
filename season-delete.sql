-- 매일툭챌린지 · 시즌 삭제 기능 추가분 (기존 데이터는 그대로 두고, 함수 두 개만 새로 만들어요)
-- Supabase → SQL Editor 에 통째로 붙여넣고 Run 을 한 번 누르세요. 여러 번 눌러도 안전해요.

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
        'settled', (select count(*) from weekly_settlements where season_id = s.id)) end,
    'seasons', v_seasons, 'participants', v_parts, 'weeks', coalesce(v_weeks, '[]'::json));
end $$;

-- 시즌 삭제: 시즌 번호를 직접 입력해야 하고, 정산이 확정된 주가 있으면 막는다.
-- 참가 기록·인증·응원·다음 시즌 응답이 함께 지워지고, 참가자 계정과 캐릭터는 남는다.
create or replace function public.admin_delete_season(p_token text, p_season_id int, p_confirm_number int) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare s seasons;
begin
  perform _admin(p_token);
  select * into s from seasons where id = p_season_id;
  if not found then raise exception '시즌을 찾지 못했어요. 새로고침 후 다시 시도해 주세요.'; end if;
  if p_confirm_number is distinct from s.number then raise exception '삭제할 시즌 번호를 정확히 적어 주세요.'; end if;
  if exists (select 1 from weekly_settlements where season_id = s.id) then
    raise exception '정산이 확정된 주가 있어서 지울 수 없어요. 주간 정산에서 확정을 먼저 풀어 주세요.';
  end if;
  delete from enrollments where season_id = s.id;       -- 인증(posts)과 응원(cheers)도 함께 삭제
  delete from seasons where id = s.id;                  -- 다음 시즌 응답(season_intents)도 함께 삭제
end $$;

grant execute on function public.admin_data(text, int) to anon, authenticated;
grant execute on function public.admin_delete_season(text, int, int) to anon, authenticated;

notify pgrst, 'reload schema';
