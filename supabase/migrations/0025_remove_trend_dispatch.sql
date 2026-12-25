-- 0025_remove_trend_dispatch.sql
-- HN · arXiv 를 OpenAI 로 수집하던 예약을 없앤다.
--
-- 0024 가 스위치(app_settings.trend_sources)로 멈춰 두기만 한 것을 지운다. 깨우던
-- 워크플로(sync-trend-openai.yml)도 저장소에서 함께 지웠다. 이미 모은 글은 그대로 남는다.
--
-- ---------------------------------------------------------------------------
-- 이 파일이 하는 일
-- ---------------------------------------------------------------------------
--   1. cron 잡 sync-trend-0710 · sync-trend-1140 을 지운다. 나머지 일곱 개는 그대로다.
--   2. dispatch_sync_workflow 에서 그 워크플로와 스위치를 뺀다.
--   3. 읽는 곳이 없어진 app_settings.trend_sources 를 지운다.
--
-- 여러 번 돌려도 같은 상태가 된다. 0022 를 다시 돌렸다면 0024 · 0025 도 순서대로 다시
-- 돌린다 — 0022 가 지운 잡을 되살리고, 그 함수는 새 워크플로를 모른다.
-- 되돌리려면 git 에서 워크플로를 되살리고 0022 · 0024 를 순서대로 다시 돌린다.
-- ---------------------------------------------------------------------------

select cron.unschedule(jobid)
  from cron.job
 where jobname in ('sync-trend-0710', 'sync-trend-1140');

-- 0024 의 함수를 바꾼다. Vault · net.http_post 를 쓰는 방식은 그대로다.
create or replace function ops.dispatch_sync_workflow(workflow text)
returns bigint
language plpgsql
security invoker
set search_path = ''
as $$
declare
  token      text;
  repo       text;
  request_id bigint;
begin
  -- 이 네 개만 깨운다. 이름을 받는 함수가 아무 워크플로나 돌리게 두지 않는다.
  if workflow is null
     or workflow not in ('sync-geeknews.yml', 'sync-hada-show.yml', 'sync-github.yml',
                         'digest-github.yml') then
    raise exception 'dispatch_sync_workflow: 허용하지 않는 워크플로 %', workflow;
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
  -- inputs 는 보내지 않는다 — 워크플로 파일의 기본값이 쓰인다.
  select net.http_post(
           url                  := format('https://api.github.com/repos/%s/actions/workflows/%s/dispatches',
                                          repo, workflow),
           body                 := jsonb_build_object('ref', 'main'),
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
  '수집 · 정리 워크플로 하나를 workflow_dispatch 로 깨운다 (0022 · 0024 · 0025). 반환값은 net._http_response 의 id.';

revoke all on function ops.dispatch_sync_workflow(text) from public, anon, authenticated;

delete from public.app_settings where key = 'trend_sources';

-- 스스로 확인한다. 예외가 나면 이 파일 전체가 되돌아간다.
do $$
declare
  wrong text;
begin
  -- 1. sync-* 잡은 이 일곱 개뿐이고, 기대한 시각 · 명령으로 켜져 있다.
  with expected(name, schedule, command) as (
    select t.name, t.schedule, format('select ops.dispatch_sync_workflow(%L)', t.workflow)
      from (values
        ('sync-geeknews-0700', '0 22 * * *',  'sync-geeknews.yml'),
        ('sync-github-0710',   '10 22 * * *', 'sync-github.yml'),
        ('sync-showcase-0720', '20 22 * * *', 'sync-hada-show.yml'),
        ('sync-digest-0740',   '40 22 * * *', 'digest-github.yml'),
        ('sync-geeknews-1130', '30 2 * * *',  'sync-geeknews.yml'),
        ('sync-github-1140',   '40 2 * * *',  'sync-github.yml'),
        ('sync-showcase-1150', '50 2 * * *',  'sync-hada-show.yml')
      ) as t(name, schedule, workflow)
  ), actual as (
    select jobname::text as name, schedule::text, command::text
      from cron.job
     where jobname like 'sync-%' and active
  )
  select string_agg(distinct d.name, ', ')
    into wrong
    from ((select * from expected except select * from actual)
          union all
          (select * from actual except select * from expected)) as d;
  if wrong is not null then
    raise exception 'cron 잡이 기대와 다르다: %', wrong;
  end if;

  -- 2. 함수는 anon · authenticated 가 부르지 못한다.
  if has_schema_privilege('anon', 'ops', 'USAGE')
     or has_schema_privilege('authenticated', 'ops', 'USAGE')
     or has_function_privilege('anon', 'ops.dispatch_sync_workflow(text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'ops.dispatch_sync_workflow(text)', 'EXECUTE') then
    raise exception 'ops 스키마나 dispatch_sync_workflow 에 anon · authenticated 권한이 남아 있다';
  end if;
end $$;
