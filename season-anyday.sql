-- 매일툭챌린지 · 시즌 시작 요일 제한 해제 (함수 세 개의 검사와 안내 문구만 바꿔요. 데이터는 그대로예요)

create or replace function public._put_post(
  p_admin boolean, p_pid uuid, p_post bigint, p_url text, p_on date, p_type text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  o posts; s seasons; e enrollments;
  v_owner uuid := p_pid; v_url text; v_norm text; v_type text; v_week int; v_counts boolean;
  v_id bigint; v_total int; v_lvl int; v_seen int; v_wc int; v_other uuid;
begin
  if p_post is not null then
    select * into o from posts where id = p_post;
    if not found then raise exception '인증 기록을 찾지 못했어요. 새로고침 후 다시 시도해 주세요.'; end if;
    if not p_admin and o.participant_id <> p_pid then raise exception '본인의 인증만 고칠 수 있어요.'; end if;
    v_owner := o.participant_id;
    if not p_admin then
      select se.* into s from enrollments en join seasons se on se.id = en.season_id where en.id = o.enrollment_id;
      if now() >= _deadline(s.starts_on, o.week_no) then
        raise exception '이미 마감된 주의 인증이에요. 수정이 필요하면 운영자에게 알려 주세요.';
      end if;
    end if;
  end if;

  v_url := btrim(coalesce(nullif(btrim(coalesce(p_url, '')), ''), o.url, ''));
  v_norm := _norm_url(v_url);
  if v_norm is null or char_length(v_url) > 500 then
    raise exception '링크를 확인해 주세요. https:// 로 시작하는 게시물 주소를 붙여넣으면 돼요.';
  end if;

  p_on := coalesce(p_on, o.published_on, _today());
  if p_on > _today() then raise exception '발행일은 오늘까지만 고를 수 있어요.'; end if;
  select * into s from seasons where p_on between starts_on and ends_on;
  if not found then raise exception '챌린지 기간 밖의 날짜예요. 발행일을 다시 골라 주세요.'; end if;
  v_week := (p_on - s.starts_on) / 7 + 1;
  if not p_admin and now() >= _deadline(s.starts_on, v_week) then
    raise exception '그 주의 인증은 마감됐어요(그 주가 끝난 다음 날 낮 12시). 빠진 인증은 운영자에게 알려 주세요.';
  end if;

  select * into e from enrollments where participant_id = v_owner and season_id = s.id;
  if not found then raise exception '먼저 시즌 참가 설정을 해 주세요.'; end if;

  v_type := coalesce(nullif(p_type, ''),
                     case when p_post is not null and v_norm = o.url_normalized then o.content_type end,
                     _classify(v_norm));
  if not (v_type = any(_types())) then raise exception '콘텐츠 유형을 다시 골라 주세요.'; end if;

  select participant_id into v_other from posts
  where url_normalized = v_norm and (p_post is null or id <> p_post);
  if found then
    if v_other = v_owner then
      raise exception '이미 인증한 링크예요. 새로 발행한 콘텐츠의 링크를 넣어 주세요.';
    else
      raise exception '다른 참가자가 이미 인증한 링크예요. 링크를 다시 확인해 주세요.';
    end if;
  end if;

  v_counts := v_type = any(e.goal_types);
  if p_post is null then
    insert into posts (participant_id, enrollment_id, url, url_normalized, content_type, published_on, week_no, counts_for_challenge)
    values (v_owner, e.id, v_url, v_norm, v_type, p_on, v_week, v_counts) returning id into v_id;
  else
    update posts set enrollment_id = e.id, url = v_url, url_normalized = v_norm, content_type = v_type,
      published_on = p_on, week_no = v_week, counts_for_challenge = v_counts where id = p_post;
    v_id := p_post;
  end if;

  select count(*) into v_wc from posts where enrollment_id = e.id and week_no = v_week and counts_for_challenge;
  select count(*) into v_total from posts where participant_id = v_owner;
  v_lvl := _level(v_total);
  select level_seen into v_seen from participants where id = v_owner;
  if v_lvl > v_seen then update participants set level_seen = v_lvl where id = v_owner; end if;

  return json_build_object('id', v_id, 'week', v_week, 'counts', v_counts, 'type', v_type,
    'week_count', v_wc, 'goal', e.weekly_goal, 'total', v_total, 'level', v_lvl,
    'level_up', (v_lvl > v_seen) and not p_admin and p_post is null);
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
  insert into seasons (number, starts_on, ends_on) values (p_number, p_starts_on, p_ends_on);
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
  from _settle_rows(p_season_id, p_week_no);
  v_reward := case when v_n > 0 then v_pool / v_n else 0 end;       -- 1원 미만 버림
  insert into weekly_settlements (season_id, week_no, pool, achiever_count, reward_per_person)
  values (p_season_id, p_week_no, v_pool, v_n, v_reward);
  insert into settlement_lines (season_id, week_no, enrollment_id, goal, challenge_count, deduction, reward)
  select p_season_id, p_week_no, r.eid, r.goal, r.cnt, r.deduction, case when r.ok then v_reward else 0 end
  from _settle_rows(p_season_id, p_week_no) r;
end $$;

notify pgrst, 'reload schema';
