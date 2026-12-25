-- 0024_github_dispatch.sql
-- 전환 스위치. GitHub 은 AI 없이 매일 수집하고, HN · arXiv 수집은 멈춘다.
--
-- **0023 을 적용하고, 새 워크플로(sync-github.yml · digest-github.yml)가 main 에 올라간
-- 뒤에 실행한다.** 먼저 실행하면 GitHub 이 422(그런 워크플로가 없다)를 돌려준다.
--
-- ---------------------------------------------------------------------------
-- 이 파일이 하는 일
-- ---------------------------------------------------------------------------
--   1. app_settings.trend_sources — HN/arXiv 수집 스위치. 기본은 빈 배열(멈춤)이다.
--      다시 켜기:  update public.app_settings set value = '["hn","arxiv"]' where key = 'trend_sources';
--      다시 끄기:  update public.app_settings set value = '[]'             where key = 'trend_sources';
--      이 값 하나를 cron(아래 함수)과 워치독(sync-watchdog.yml)이 함께 읽는다.
--   2. 0023 의 저장소 옮겨 심기를 한 번 더 — 그 사이 예전 수집기가 넣은 행을 데려온다.
--   3. dispatch_sync_workflow 가 새 워크플로 둘을 깨우고, 스위치를 읽게 한다.
--   4. cron 잡 셋을 더한다. 0022 의 여섯 개는 그대로 둔다. sync-trend-* 도 지우지 않는다 —
--      스위치가 꺼져 있으면 함수가 아무것도 보내지 않는다. 지우면 다시 켤 때 손이 여러
--      번 가고, 0022 의 자가 확인도 실패한다.
--
-- 0022 만 따로 다시 돌렸다면 이 파일도 다시 돌린다. 0022 의 함수는 새 워크플로를 모른다.
-- ---------------------------------------------------------------------------

insert into public.app_settings (key, value)
values ('trend_sources', '[]'::jsonb)
on conflict (key) do nothing;

insert into public.github_repos as r
  (url, full_name, description, language, stars,
   first_seen_at, first_seen_date, last_seen_at, last_seen_date)
select t.source_url,
       coalesce(nullif(btrim(t.raw_title), ''),
                regexp_replace(t.source_url, '^https://github\.com/', '')),
       nullif(btrim(coalesce(t.raw_excerpt, '')), ''),
       nullif(btrim(coalesce(t.metrics ->> 'language', '')), ''),
       case when jsonb_typeof(t.metrics -> 'stars') = 'number'
            then round((t.metrics ->> 'stars')::numeric)::int end,
       t.collected_at, t.collected_date, t.collected_at, t.collected_date
  from public.trend_items t
 where t.source = 'github'
   and t.source_url ~ '^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
on conflict (url) do update set
  first_seen_at   = least(r.first_seen_at,   excluded.first_seen_at),
  first_seen_date = least(r.first_seen_date, excluded.first_seen_date);

-- 0022 의 함수를 바꾼다. Vault · net.http_post 를 쓰는 방식은 그대로다.
create or replace function ops.dispatch_sync_workflow(workflow text)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
  token      text;
  repo       text;
  sources    text;
  payload    jsonb := jsonb_build_object('ref', 'main');
  request_id bigint;
begin
  -- 이 다섯 개만 깨운다. 이름을 받는 함수가 아무 워크플로나 돌리게 두지 않는다.
  if workflow is null
     or workflow not in ('sync-geeknews.yml', 'sync-hada-show.yml', 'sync-github.yml',
                         'digest-github.yml', 'sync-trend-openai.yml') then
    raise exception 'dispatch_sync_workflow: 허용하지 않는 워크플로 %', workflow;
  end if;

  -- HN/arXiv 는 스위치가 켜져 있을 때만 깨우고, 켜진 출처만 넘긴다. hn · arxiv 밖의 값을
  -- 버리는 이유: 이 문자열은 워크플로의 셸 줄까지 간다.
  if workflow = 'sync-trend-openai.yml' then
    select string_agg(distinct e.value, ',')
      into sources
      from public.app_settings a
     cross join lateral jsonb_array_elements_text(
             case when jsonb_typeof(a.value) = 'array' then a.value else '[]'::jsonb end) as e(value)
     where a.key = 'trend_sources'
       and e.value in ('hn', 'arxiv');
    if sources is null then
      return null;
    end if;
    payload := payload || jsonb_build_object('inputs', jsonb_build_object('only', sources));
  end if;

  select s.decrypted_secret into token
    from vault.decrypted_secrets s
   where s.name = 'github_dispatch_token';
  select s.decrypted_secret into repo
    from vault.decrypted_secrets s
   where s.name = 'github_dispatch_repo';

  -- notice 는 cron 잡 안에서 어디에도 남지 않는다. warning 은 Postgres 로그에 남는다.
  if coalesce(token, '') = '' or coalesce(repo, '') = '' then
    raise warning 'dispatch_sync_workflow: Vault 에 github_dispatch_token · github_dispatch_repo 가 없어 % 를 건너뛴다', workflow;
    return null;
  end if;

  -- User-Agent 는 pg_net 이 붙이고(GitHub API 가 요구한다), Content-Type 도
  -- http_post 가 application/json 으로 채운다. 여기서 또 넣으면 헤더가 겹친다.
  -- trend 밖의 워크플로에는 inputs 를 보내지 않는다 — 파일의 기본값이 쓰인다.
  select net.http_post(
           url                  := format('https://api.github.com/repos/%s/actions/workflows/%s/dispatches',
                                          repo, workflow),
           body                 := payload,
           headers              := jsonb_build_object(
                                     'Authorization',        'Bearer ' || token,
                                     'Accept',               'application/vnd.github+json',
                                     'X-GitHub-Api-Version', '2022-11-28'),
           timeout_milliseconds := 10000)
    into request_id;

  return request_id;
end;
$$;

comment on function ops.dispatch_sync_workflow(text) is
  '수집 · 정리 워크플로 하나를 workflow_dispatch 로 깨운다 (0022 · 0024). 반환값은 net._http_response 의 id. HN/arXiv 는 app_settings.trend_sources 가 비어 있으면 null.';

revoke all on function ops.dispatch_sync_workflow(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 잡 등록 (UTC). 0022 의 여섯 개에 셋을 더해 모두 아홉 개다.
--
--   잡 이름                  KST     UTC cron       워크플로
--   sync-github-0710         07:10   10 22 * * *    sync-github.yml
--   sync-github-1140         11:40   40 2 * * *     sync-github.yml
--   sync-digest-0740         07:40   40 22 * * *    digest-github.yml
--
-- 멈춘 트렌드와 같은 분이다. HN/arXiv 를 다시 켜도 서로 다른 곳에서 받으므로 겹쳐도 된다.
-- 정리는 하루 한 번이면 된다 — 새 저장소는 하루 평균 5개이고 점심 회차에 새로 뜨는 일이
-- 드물다. GEMINI_API_KEY 가 없으면 워크플로가 아무것도 하지 않고 초록으로 끝난다.
-- ---------------------------------------------------------------------------
do $$
declare
  j record;
begin
  for j in
    select *
      from (values
        ('sync-github-0710', '10 22 * * *', 'sync-github.yml'),
        ('sync-github-1140', '40 2 * * *',  'sync-github.yml'),
        ('sync-digest-0740', '40 22 * * *', 'digest-github.yml')
      ) as t(name, schedule, workflow)
  loop
    perform cron.schedule(
      j.name,
      j.schedule,
      format('select ops.dispatch_sync_workflow(%L)', j.workflow));
  end loop;
end $$;

-- 스스로 확인한다. 예외가 나면 이 파일 전체가 되돌아간다.
do $$
declare
  missing text;
begin
  -- 1. 잡 아홉 개가 기대한 시각 · 명령으로 켜져 있다.
  select string_agg(e.name, ', ')
    into missing
    from (values
      ('sync-geeknews-0700', '0 22 * * *',  'sync-geeknews.yml'),
      ('sync-trend-0710',    '10 22 * * *', 'sync-trend-openai.yml'),
      ('sync-showcase-0720', '20 22 * * *', 'sync-hada-show.yml'),
      ('sync-geeknews-1130', '30 2 * * *',  'sync-geeknews.yml'),
      ('sync-trend-1140',    '40 2 * * *',  'sync-trend-openai.yml'),
      ('sync-showcase-1150', '50 2 * * *',  'sync-hada-show.yml'),
      ('sync-github-0710',   '10 22 * * *', 'sync-github.yml'),
      ('sync-github-1140',   '40 2 * * *',  'sync-github.yml'),
      ('sync-digest-0740',   '40 22 * * *', 'digest-github.yml')
    ) as e(name, schedule, workflow)
   where not exists (
     select 1
       from cron.job c
      where c.jobname  = e.name
        and c.schedule = e.schedule
        and c.active
        and c.command  = format('select ops.dispatch_sync_workflow(%L)', e.workflow));
  if missing is not null then
    raise exception 'cron 잡이 기대와 다르다: %', missing;
  end if;

  -- 2. 함수는 anon · authenticated 가 부르지 못한다.
  if has_schema_privilege('anon', 'ops', 'USAGE')
     or has_schema_privilege('authenticated', 'ops', 'USAGE')
     or has_function_privilege('anon', 'ops.dispatch_sync_workflow(text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'ops.dispatch_sync_workflow(text)', 'EXECUTE') then
    raise exception 'ops 스키마나 dispatch_sync_workflow 에 anon · authenticated 권한이 남아 있다';
  end if;

  -- 3. 스위치가 있다.
  if not exists (select 1 from public.app_settings
                  where key = 'trend_sources' and jsonb_typeof(value) = 'array') then
    raise exception 'app_settings.trend_sources 가 없거나 배열이 아니다';
  end if;
end $$;
