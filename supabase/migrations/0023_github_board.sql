-- 0023_github_board.sql
-- GitHub 트렌딩을 AI 없이 저장한다. 한글 정리는 나중에 덧붙이는 별도 단계가 된다.
--
-- ---------------------------------------------------------------------------
-- 무엇이 문제였나
-- ---------------------------------------------------------------------------
-- 지금까지 GitHub 저장소는 AI 가 글을 써야만 trend_items 에 들어왔다. AI 를 끄면
-- GitHub 이 통째로 사라지고, 매일 긁어 온 순위는 처음 본 저장소를 고르는 데만 쓰고
-- 버렸다.
--
-- ---------------------------------------------------------------------------
-- 이 파일이 하는 일 (전부 추가다 — 지금 도는 수집과 배포된 앱은 영향이 없다)
-- ---------------------------------------------------------------------------
--   1. github_repos      저장소 하나 = 한 행. 설명 · 별 · 토픽 · README 원문.
--   2. github_trending   날짜 · 기간(daily/weekly/monthly)별 순위.
--   3. save_github_board 그날 보드를 한 트랜잭션으로 갈아 끼운다.
--   4. digest_queue      한글 정리를 기다리는 저장소와 글쓰기 재료.
--   5. digest_save       한글 정리를 trend_items 에 넣는 하나뿐인 문. 스킬(Claude) ·
--                        Gemini · OpenAI 가 모두 이 함수로만 쓴다.
--   6. 앱 · 웹이 읽는 뷰 셋(mobile_github_board · mobile_github_repo · mobile_stream)과
--      mobile_issue 의 열 둘.
--
-- 정리된 글은 지금처럼 trend_items(source = 'github') 한 행이다. 그래서 배포된 앱과
-- 웹의 mobile_feed · mobile_trend_detail 은 고칠 것이 없다.
--
-- 새 뷰는 **기본 표만** 읽는다. 0013 · 0016 · 0017 이 mobile_* 뷰를 cascade 없이 지우고
-- 다시 만들어서, 그 위에 뷰를 얹으면 ALL_MIGRATIONS.sql 을 다시 돌릴 때 멈춘다.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- 1. 저장소
--
--   url 은 trend_items.source_url 과 글자까지 같은 값이다(대소문자 포함). 이 값으로
--   정리글과 이어지고, 앱 보관함의 key 이기도 하다.
-- ---------------------------------------------------------------------------
create table if not exists public.github_repos (
  url               text primary key
                    check (url ~ '^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'),
  public_id         text generated always as (substr(md5(url), 1, 12)) stored,  -- trend_items 와 같은 규칙

  full_name         text not null,             -- owner/name
  description       text,                      -- 영어 원문
  language          text,
  stars             integer,                   -- 못 읽었으면 null. 0 으로 채우지 않는다.

  -- GitHub API 로 받는 것 (받기 전에는 비어 있다)
  topics            text[] not null default '{}',
  homepage          text,
  meta_fetched_at   timestamptz,
  gone_at           timestamptz,               -- 저장소가 404 · 451 로 사라졌다

  readme_md         text not null default '',
  readme_chars      integer not null default 0,
  readme_truncated  boolean not null default false,
  --   pending  아직 받지 않았다
  --   ok       받았다
  --   none     README 가 없는 저장소다
  --   failed   받다가 실패했다 (readme_attempts 가 3 이면 그만둔다)
  readme_status     text not null default 'pending'
                    check (readme_status in ('pending', 'ok', 'none', 'failed')),
  readme_attempts   integer not null default 0,
  readme_error      text,
  readme_fetched_at timestamptz,

  is_hidden         boolean not null default false,

  first_seen_at     timestamptz not null default now(),
  first_seen_date   date not null default (timezone('Asia/Seoul', now()))::date,
  last_seen_at      timestamptz not null default now(),
  last_seen_date    date not null default (timezone('Asia/Seoul', now()))::date,
  updated_at        timestamptz not null default now()
);

comment on table  public.github_repos               is 'GitHub 트렌딩에 오른 저장소. AI 없이 채운다. PK = 저장소 URL (trend_items.source_url 과 같은 값).';
comment on column public.github_repos.readme_md     is 'README 를 마크다운으로 바꾼 것. 이미지는 빼고 20,000자까지.';
comment on column public.github_repos.readme_status is 'pending | ok | none | failed';
comment on column public.github_repos.is_hidden     is '새 뷰(보드 · 상세 · 오늘 · 검색)에서 감춘다. 이미 정리된 글을 예전 앱에서도 감추려면 trend_items.status 를 hidden 으로 — 그쪽은 새 뷰에도 함께 걸린다.';

create unique index if not exists github_repos_public_id_idx
  on public.github_repos (public_id);

-- README 를 아직 못 받은 것만 훑는다.
create index if not exists github_repos_readme_todo_idx
  on public.github_repos (last_seen_at desc)
  where readme_status in ('pending', 'failed');

drop trigger if exists github_repos_touch_updated_at on public.github_repos;
create trigger github_repos_touch_updated_at
  before update on public.github_repos
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------------
-- 2. 순위
--
--   하루에 두 번(07:10 · 11:40 KST) 받지만 날짜 · 기간마다 보드는 하나다. 나중 것이 앞의
--   것을 통째로 갈아 끼운다. 순위 변화는 「이전 수집일의 마지막 보드」와 비교한다 —
--   같은 날 아침 보드와 비교하면 하루의 움직임이 보이지 않는다.
-- ---------------------------------------------------------------------------
create table if not exists public.github_trending (
  period          text not null check (period in ('daily', 'weekly', 'monthly')),
  snapshot_date   date not null,
  rank            integer not null check (rank between 1 and 100),
  repo_url        text not null references public.github_repos (url) on delete cascade,
  stars_in_period integer,          -- 페이지가 적지 않으면 null. 누적 별 수로 대신하지 않는다.
  stars           integer,
  captured_at     timestamptz not null default now(),
  primary key (period, snapshot_date, rank),
  unique (period, snapshot_date, repo_url)
);

comment on table public.github_trending is 'GitHub 트렌딩 순위. (기간, 날짜 KST) 마다 보드 하나 — save_github_board 로만 쓴다.';

create index if not exists github_trending_repo_idx
  on public.github_trending (repo_url, snapshot_date desc);

-- RLS — 0007 의 방침 그대로 켜고 정책은 두지 않는다. 앱은 아래 뷰로만 읽는다.
alter table public.github_repos    enable row level security;
alter table public.github_trending enable row level security;
revoke all on public.github_repos, public.github_trending from anon, authenticated;

-- ---------------------------------------------------------------------------
-- CHECK 넓히기
--   'fabrix' 는 운영 DB 에 이미 들어 있다 (LIVE_ONLY.md B). 빼면 기존 행에서 멈춘다.
-- ---------------------------------------------------------------------------
alter table public.sync_runs drop constraint if exists sync_runs_kind_check;
alter table public.sync_runs add constraint sync_runs_kind_check
  check (kind in ('geeknews', 'trend', 'showcase', 'github'));
comment on column public.sync_runs.kind is 'geeknews | trend | showcase | github — 수집 파이프라인 종류';

alter table public.trend_items drop constraint if exists trend_items_llm_provider_check;
alter table public.trend_items add constraint trend_items_llm_provider_check
  check (llm_provider in ('gemini', 'openai', 'fabrix', 'claude'));

-- ---------------------------------------------------------------------------
-- 지금까지 정리한 저장소를 옮겨 심는다
--
--   새 뷰의 NEW 표시가 첫날부터 맞고(처음 본 날을 안다), 예전 글도 저장소 상세와 검색에
--   나온다. 순위는 trend_items 에 없어서 옮길 것이 없다. 0024 가 같은 문장을 한 번 더
--   돌린다 — 그 사이에 예전 수집기가 넣은 행을 데려오려고.
-- ---------------------------------------------------------------------------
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

-- ---------------------------------------------------------------------------
-- 3. 보드 저장
--
--   지우고 넣기를 REST 로 하면 요청이 둘이라 그 사이에 보드가 비고, 두 번째가 실패하면
--   빈 채로 남는다. 그래서 함수 하나로 묶는다.
-- ---------------------------------------------------------------------------
create or replace function public.save_github_board(p_period text, p_rows jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_today date := (timezone('Asia/Seoul', now()))::date;
  v_fresh text[];
  v_count integer;
begin
  if p_period is null or p_period not in ('daily', 'weekly', 'monthly') then
    raise exception 'save_github_board: 기간 이름이 아니다 — %', p_period;
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'save_github_board: 행 배열이 아니다 (%)', p_period;
  end if;

  -- 몇 줄만 읽혔다면 페이지 구조가 바뀐 것이다. 멀쩡한 보드를 그걸로 덮지 않는다.
  -- 지금까지의 실측 최소는 8줄이다.
  select count(distinct x.url) into v_count
    from jsonb_to_recordset(p_rows) as x(url text);
  if v_count < 5 then
    raise exception 'save_github_board: %건뿐이라 저장하지 않는다 (%)', v_count, p_period;
  end if;

  -- 정기 실행과 워치독 실행이 겹쳐도 한 번에 하나씩 갈아 끼운다.
  perform pg_advisory_xact_lock(hashtext('github_board:' || p_period));

  with input as (
    select distinct on (x.url) x.*
      from jsonb_to_recordset(p_rows) as x(
        rank integer, url text, full_name text, description text, language text, stars integer)
     order by x.url, x.rank
  ), up as (
    insert into public.github_repos as r
      (url, full_name, description, language, stars,
       first_seen_at, first_seen_date, last_seen_at, last_seen_date)
    select i.url, i.full_name,
           nullif(btrim(coalesce(i.description, '')), ''),
           nullif(btrim(coalesce(i.language, '')), ''),
           i.stars,
           coalesce(t.collected_at, now()), coalesce(t.collected_date, v_today),
           now(), v_today
      from input i
      left join public.trend_items t on t.source_url = i.url and t.source = 'github'
    on conflict (url) do update set
      -- 못 읽은 값(null)이 알던 값을 지우지 않게 한다.
      description    = coalesce(excluded.description, r.description),
      language       = coalesce(excluded.language, r.language),
      stars          = coalesce(excluded.stars, r.stars),
      last_seen_at   = excluded.last_seen_at,
      last_seen_date = excluded.last_seen_date
    returning r.url, (r.xmax = 0) as is_new
  )
  select coalesce(array_agg(u.url order by u.url) filter (where u.is_new), '{}')
    into v_fresh
    from up u;

  delete from public.github_trending
   where period = p_period and snapshot_date = v_today;

  insert into public.github_trending
    (period, snapshot_date, rank, repo_url, stars_in_period, stars)
  select distinct on (x.url)
         p_period, v_today, x.rank, x.url, x.stars_in_period, x.stars
    from jsonb_to_recordset(p_rows) as x(
      rank integer, url text, stars integer, stars_in_period integer)
   order by x.url, x.rank;
  get diagnostics v_count = row_count;

  return jsonb_build_object(
    'period', p_period, 'snapshot_date', v_today, 'saved', v_count, 'fresh', to_jsonb(v_fresh));
end;
$$;

comment on function public.save_github_board(text, jsonb) is
  'GitHub 트렌딩 보드 하나를 오늘(KST) 날짜로 갈아 끼운다. 5행 미만이면 예외. service_role 전용.';

-- ---------------------------------------------------------------------------
-- 4. 한글 정리 대기 목록
--
--   ready    글을 쓸 재료가 갖춰졌다. README 를 아직 받지 못한 저장소는 뺀다 — 설명 한
--            줄로 쓴 글은 「이미 정리됨」이 되어 다시 큐에 돌아오지 않기 때문이다.
--            세 번 실패한 것은 설명만으로 쓴다.
--   pending  ready 이고 아직 정리글이 없다. trend_items 에 행이 있으면 숨긴 글이어도
--            pending 이 아니다 — 숨긴 글을 다시 쓰지 않는다.
--
--   부르는 쪽 정렬: order by last_seen desc nulls last, priority
-- ---------------------------------------------------------------------------
drop view if exists public.digest_queue;
create view public.digest_queue with (security_invoker = true) as
select
    r.url,
    r.full_name,
    r.description,
    r.language,
    r.stars,
    b.snapshot_date                                as last_seen,
    b.period,
    b.rank,
    b.stars_in_period,
    case b.period when 'daily' then 0 when 'weekly' then 100 when 'monthly' then 200 else 300 end
      + coalesce(b.rank, 0)                        as priority,
    r.readme_status,
    r.readme_chars,
    f.ready,
    f.ready and t.source_url is null               as pending,
    t.llm_provider                                 as digest_provider,
    t.llm_model                                    as digest_model,
    t.title                                        as digest_title,
    t.deck                                         as digest_deck,
    t.collected_at                                 as digested_at,
    r.first_seen_at,
    -- 글쓴이가 읽는 재료. 별 수는 일부러 뺀다 — 화면이 매일 새 값으로 그리는데 글에
    -- 박히면 낡는다.
    concat_ws(E'\n',
      '저장소: '  || r.full_name,
      '주 언어: ' || r.language,
      '토픽: '    || nullif(array_to_string(r.topics, ', '), ''),
      '설명: '    || r.description,
      'README:' || E'\n' || nullif(left(r.readme_md, 8000), ''))  as material
  from public.github_repos r
  -- 가장 최근에 오른 보드 하나. 같은 날이면 daily → weekly → monthly.
  left join lateral (
    select g.snapshot_date, g.period, g.rank, g.stars_in_period
      from public.github_trending g
     where g.repo_url = r.url
     order by g.snapshot_date desc,
              case g.period when 'daily' then 0 when 'weekly' then 1 else 2 end
     limit 1
  ) b on true
  left join public.trend_items t on t.source_url = r.url
  cross join lateral (
    select r.is_hidden = false
           and r.gone_at is null
           and (r.readme_status in ('ok', 'none') or r.readme_attempts >= 3)
           and (coalesce(r.description, '') <> '' or r.readme_md <> '')
           and coalesce(t.status, 'published') = 'published' as ready
  ) f;

comment on view public.digest_queue is
  'GitHub 한글 정리 대기 목록과 재료(material). pending = 아직 정리되지 않음. service_role 전용.';

-- ---------------------------------------------------------------------------
-- 5. 한글 정리 저장
--
--   스킬(Claude) · Gemini · OpenAI 가 모두 이 함수로만 쓴다. 넘기는 것은 URL 과 글뿐이고
--   저장소 이름 · 수치는 DB 에서 읽는다 — 없는 저장소나 틀린 숫자를 지어낼 수 없다.
--
--   먼저 쓴 글이 남는다. p_overwrite 는 글과 쓴이만 바꾼다. 올라온 시각 · public_id ·
--   상태 · 수치는 그대로라 보관함과 주소가 유지되고, 숨긴 글이 되살아나지 않는다.
--
--   함수가 public 에 있는 이유: 스크립트는 PostgREST 로 부르는데 ops 는 노출되지 않는다.
-- ---------------------------------------------------------------------------
create or replace function public.digest_save(
  p_url       text,
  p_draft     jsonb,
  p_provider  text,
  p_model     text,
  p_overwrite boolean default false)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_repo   public.github_repos%rowtype;
  v_board  record;
  v_prior  public.trend_items%rowtype;
  v_title  text := btrim(coalesce(p_draft ->> 'title', ''), E' \t\r\n');
  v_deck   text := btrim(coalesce(p_draft ->> 'deck', ''), E' \t\r\n');
  v_body   jsonb;
  v_tags   text[];
  v_bad    text;
  v_new    boolean;
  v_pid    text;
  -- now() 는 한 트랜잭션 안에서 같은 값이다. 여러 건을 한 번에 저장하면 시각이 겹쳐
  -- published_at 하나로 넘기는 예전 앱의 목록에서 뒤엣것이 빠진다.
  v_now    timestamptz := clock_timestamp();
begin
  if p_provider is null or p_provider not in ('claude', 'gemini', 'openai') then
    raise exception 'digest_save: provider 는 claude · gemini · openai 중 하나다 (%)', p_provider;
  end if;
  if coalesce(p_model, '') !~ '\S' or length(p_model) > 80 then
    raise exception 'digest_save: model 을 80자 안으로 적는다';
  end if;

  select * into v_repo from public.github_repos where url = p_url;
  if not found then
    raise exception 'digest_save: 수집한 적 없는 저장소다 — %', p_url;
  end if;
  if v_repo.is_hidden then
    raise exception 'digest_save: 숨긴 저장소다 — %', p_url;
  end if;

  if v_title = '' or length(v_title) > 120 or v_title !~ '[가-힣]' or v_title ~ 'https?://' then
    raise exception 'digest_save: title 은 한글이 든 120자 이내, URL 없이 쓴다';
  end if;
  if v_deck = '' or length(v_deck) > 200 or v_deck !~ '[가-힣]' or v_deck ~ 'https?://' then
    raise exception 'digest_save: deck 은 한글이 든 200자 이내, URL 없이 쓴다';
  end if;
  if jsonb_typeof(p_draft -> 'body') is distinct from 'array' then
    raise exception 'digest_save: body 는 블록 배열이다';
  end if;
  if jsonb_array_length(p_draft -> 'body') not between 2 and 20 then
    raise exception 'digest_save: body 는 2~20블록이다';
  end if;

  -- README 를 읽는 글쓴이가 속아서 환경변수를 글에 옮겨 적는 경우를 막는 마지막 문이다.
  -- 영문자 바로 뒤의 sk- 는 뺀다(flask-… · task-… 같은 이름). 다만 여기는 JSON 글자라
  -- 줄바꿈이 \n 두 글자이므로, 줄 첫머리의 키를 놓치지 않게 그 경우를 따로 받는다.
  if p_draft::text ~ 'eyJ[A-Za-z0-9_-]{20,}|sb_secret_|([^A-Za-z]|\\[nrt])sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_|AIza[A-Za-z0-9_-]{20,}' then
    raise exception 'digest_save: 키처럼 보이는 문자열이 들어 있다';
  end if;

  select string_agg(format('%s번 블록 — %s', e.ord, e.why), ' / ' order by e.ord)
    into v_bad
    from (
      select b.ord,
             case
               when jsonb_typeof(b.v) <> 'object' then '객체가 아니다'
               when jsonb_typeof(b.v -> 't') is distinct from 'string' then 't 가 문자열이 아니다'
               when coalesce(b.v ->> 'type', '') not in ('text', 'head', 'quote', 'list') then '모르는 type 이다'
               when b.v ->> 't' !~ '\S' then '비어 있다'
               when length(b.v ->> 't') > 1000 then '1000자를 넘는다'
               when b.v ->> 'type' = 'head' and length(b.v ->> 't') > 40 then '소제목이 40자를 넘는다'
               when b.v ->> 'type' = 'list'
                    and b.v ->> 't' ~ '(^|\n)\s*([-*•·]|\d{1,2}[.)])\s' then '목록 항목에 글머리 기호가 있다'
             end as why
        from jsonb_array_elements(p_draft -> 'body') with ordinality as b(v, ord)
    ) e
   where e.why is not null;
  if v_bad is not null then
    raise exception 'digest_save: %', v_bad;
  end if;

  -- type · t 만 남긴다.
  select jsonb_agg(jsonb_build_object('type', b.v ->> 'type',
                                      't', btrim(b.v ->> 't', E' \t\r\n')) order by b.ord)
    into v_body
    from jsonb_array_elements(p_draft -> 'body') with ordinality as b(v, ord);

  select coalesce(array_agg(x.tag order by x.ord), '{}')
    into v_tags
    from (
      select lower(btrim(a.v)) as tag, a.ord
        from jsonb_array_elements_text(
               case when jsonb_typeof(p_draft -> 'tags') = 'array'
                    then p_draft -> 'tags' else '[]'::jsonb end) with ordinality as a(v, ord)
       where a.v ~ '\S' and length(a.v) <= 40
       order by a.ord
       limit 4
    ) x;

  select g.period, g.stars, g.stars_in_period
    into v_board
    from public.github_trending g
   where g.repo_url = p_url
   order by g.snapshot_date desc,
            case g.period when 'daily' then 0 when 'weekly' then 1 else 2 end
   limit 1;

  select * into v_prior from public.trend_items where source_url = p_url;

  insert into public.trend_items as t
    (source_url, source, source_variant, raw_title, raw_excerpt, metrics,
     title, deck, body, tags, llm_provider, llm_model, status, collected_at, collected_date)
  values (
     p_url, 'github', v_board.period, v_repo.full_name, v_repo.description,
     -- 기간 별 수를 모르면 누적 별 수도 넣지 않는다. mobile_feed 는 기간 값이 없으면
     -- 누적을 「★ 45,678 today」로 적는다.
     jsonb_strip_nulls(jsonb_build_object(
       'stars', case when v_board.stars_in_period is not null
                     then coalesce(v_board.stars, v_repo.stars) end,
       'stars_in_period', v_board.stars_in_period,
       'language', v_repo.language)),
     v_title, v_deck, v_body, v_tags, p_provider, btrim(p_model), 'published',
     v_now, (timezone('Asia/Seoul', v_now))::date)
  on conflict (source_url) do update
     set title = excluded.title, deck = excluded.deck, body = excluded.body, tags = excluded.tags,
         llm_provider = excluded.llm_provider, llm_model = excluded.llm_model
   where p_overwrite and t.source = 'github'
  returning (t.xmax = 0), t.public_id into v_new, v_pid;

  if not found then
    return jsonb_build_object('saved', false, 'reason', 'exists', 'url', p_url,
                              'provider', v_prior.llm_provider, 'title', v_prior.title);
  end if;
  return jsonb_build_object('saved', true, 'action', case when v_new then 'inserted' else 'updated' end,
                            'url', p_url, 'public_id', v_pid,
                            'previous_provider', v_prior.llm_provider, 'previous_title', v_prior.title);
end;
$$;

comment on function public.digest_save(text, jsonb, text, text, boolean) is
  'GitHub 저장소의 한글 정리를 trend_items 에 저장한다. 이미 있으면 p_overwrite 일 때만 글을 바꾼다. service_role 전용.';

-- ---------------------------------------------------------------------------
-- 6-1. mobile_github_board : 기간별 최신 보드
--
--   앞 12열은 mobile_feed 와 같은 모양이라 앱의 목록 항목으로 그대로 읽힌다. title 은
--   null 이 되지 않는다 — 한글 제목이 없으면 영어 설명, 그것도 없으면 저장소 이름이다.
--
--   is_new     오늘 처음 본 저장소. 「지난 보드에 없었다」가 아니다 — 돌아온 저장소를
--              새것이라고 하지 않는다.
--   prev_rank  이전 수집일 보드의 순위. null 은 「모름」이다.
-- ---------------------------------------------------------------------------
drop view if exists public.mobile_github_board;
create view public.mobile_github_board as
select
    'trend'::text                                  as type,
    r.url                                          as key,
    'github'::text                                 as source,
    r.full_name                                    as repo,
    coalesce(t.title, r.description, r.full_name)  as title,
    coalesce(t.deck, '')                           as lede,
    concat_ws(' · ',
      '★ ' || btrim(to_char(nullif(b.stars_in_period, 0), 'FM999,999,999,999'))
           || case b.period when 'weekly' then ' this week'
                            when 'monthly' then ' this month' else ' today' end,
      r.language)                                  as meta,
    b.captured_at                                  as published_at,
    r.url                                          as open_url,
    'github.com'::text                             as host,
    r.public_id                                    as public_id,
    b.period                                       as source_variant,
    b.period                                       as period,
    b.rank                                         as rank,
    o.rank                                         as prev_rank,
    r.first_seen_date = b.snapshot_date            as is_new,
    b.snapshot_date                                as snapshot_date,
    prv.d                                          as prev_snapshot_date,
    b.captured_at                                  as captured_at,
    b.stars_in_period                              as stars_in_period,
    coalesce(b.stars, r.stars)                     as stars,
    r.description                                  as description,
    r.language                                     as language,
    r.topics                                       as topics,
    t.source_url is not null                       as has_digest,
    r.first_seen_at                                as first_seen_at
  from (values ('daily'), ('weekly'), ('monthly')) as p(period)
 cross join lateral (
    select g.snapshot_date as d
      from public.github_trending g
     where g.period = p.period
     order by g.snapshot_date desc
     limit 1
  ) cur
  left join lateral (
    select g.snapshot_date as d
      from public.github_trending g
     where g.period = p.period and g.snapshot_date < cur.d
     order by g.snapshot_date desc
     limit 1
  ) prv on true
  join public.github_trending b
    on b.period = p.period and b.snapshot_date = cur.d
  join public.github_repos r
    on r.url = b.repo_url and r.is_hidden = false
  left join public.github_trending o
    on o.period = p.period and o.snapshot_date = prv.d and o.repo_url = b.repo_url
  left join public.trend_items t
    on t.source_url = r.url
 where coalesce(t.status, 'published') = 'published';

comment on view public.mobile_github_board is
  '앱 · 웹 GitHub 순위 — 기간(daily/weekly/monthly)별 최신 보드. 정리 전 저장소도 나온다. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 6-2. mobile_github_repo : 저장소 하나 (README 원문 포함)
-- ---------------------------------------------------------------------------
drop view if exists public.mobile_github_repo;
create view public.mobile_github_repo as
select
    r.url                                          as key,
    r.public_id                                    as public_id,
    r.full_name                                    as repo,
    r.url                                          as open_url,
    'github.com'::text                             as host,
    r.description                                  as description,
    r.homepage                                     as homepage,
    r.language                                     as language,
    r.topics                                       as topics,
    r.stars                                        as stars,
    r.readme_md                                    as readme_md,
    r.readme_truncated                             as readme_truncated,
    r.readme_fetched_at                            as readme_fetched_at,
    r.first_seen_at                                as first_seen_at,
    (select jsonb_agg(jsonb_build_object(
              'period', g.period, 'rank', g.rank,
              'stars_in_period', g.stars_in_period, 'snapshot_date', g.snapshot_date)
              order by g.period)
       from public.github_trending g
      where g.repo_url = r.url
        and g.snapshot_date = (select max(m.snapshot_date)
                                 from public.github_trending m
                                where m.period = g.period)) as boards,
    t.source_url is not null                       as has_digest,
    t.title                                        as title,
    t.deck                                         as deck,
    t.body                                         as body,
    coalesce(t.tags, '{}')                         as tags,
    t.collected_at                                 as digested_at
  from public.github_repos r
  left join public.trend_items t on t.source_url = r.url
 where r.is_hidden = false
   and coalesce(t.status, 'published') = 'published';

comment on view public.mobile_github_repo is
  '앱 저장소 상세 — README 원문과 있으면 한글 정리. boards 는 최신 보드에 올라 있을 때만. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 6-3. mobile_stream : 오늘 · 검색
--
--   긱뉴스 + 쇼케이스 + GitHub(정리 전 포함). 앞 16열은 mobile_feed 와 같은 순서다.
--   Hacker News · arXiv 는 없다 — 수집을 멈췄고(0024), 예전 글은 mobile_feed 에 남아
--   보관함에서 계속 열린다.
--
--   긱뉴스와 쇼케이스 양쪽에 있는 토픽(예전 54건)은 쇼케이스 쪽만 남긴다. 수집기의
--   hada-dedup.ts 와 같은 규칙이고, key 가 겹치면 앱 목록이 깨진다.
-- ---------------------------------------------------------------------------
drop view if exists public.mobile_stream;
create view public.mobile_stream as
select
    'geek'::text                                   as type,
    g.url                                          as key,
    null::text                                     as source,
    null::text                                     as repo,
    g.title                                        as title,
    g.summary                                      as lede,
    concat_ws(' · ',
      nullif(btrim(coalesce(g.source_domain, '')), ''),
      g.points || ' points',
      '댓글 ' || g.comment_count)                  as meta,
    g.published_at                                 as published_at,
    g.url                                          as open_url,
    coalesce(g.source_domain, '')                  as host,
    null::text                                     as public_id,
    null::text                                     as source_variant,
    concat_ws(' ', g.title, g.summary)             as search_text,
    g.collected_date                               as collected_date,
    g.points::bigint                               as score,
    nullif(btrim(coalesce(g.external_url, '')), '') as origin_url,
    null::text                                     as maker,
    true                                           as has_digest,   -- 요약이 원래 있다. 「정리 전」이 아니다.
    null::text                                     as language
  from public.geek_news g
 where g.is_hidden = false
   and not exists (
     select 1 from public.showcase_items s
      where s.url = g.url and s.is_hidden = false)

union all

select
    'show'::text,
    s.url,
    null::text,
    null::text,
    s.title,
    s.summary,
    concat_ws(' · ',
      nullif(btrim(coalesce(s.source_domain, '')), ''),
      s.points || ' points',
      '댓글 ' || s.comment_count),
    s.published_at,
    coalesce(nullif(btrim(coalesce(s.external_url, '')), ''), s.url),
    coalesce(s.source_domain, ''),
    null::text,
    null::text,
    concat_ws(' ', s.title, s.summary),
    s.collected_date,
    s.points::bigint,
    null::text,
    s.submitter,
    true,
    null::text
  from public.showcase_items s
 where s.is_hidden = false

union all

select
    'trend'::text,                                 -- 예전 북마크와 같은 종류 · 같은 key
    r.url,
    'github'::text,
    r.full_name,
    coalesce(t.title, r.description, r.full_name),
    coalesce(t.deck, ''),
    concat_ws(' · ',
      '★ ' || btrim(to_char(r.stars, 'FM999,999,999,999')),
      r.language),
    r.first_seen_at,
    r.url,
    'github.com'::text,
    r.public_id,
    null::text,
    concat_ws(' ', r.full_name, r.description, t.title, t.deck,
              array_to_string(r.topics, ' '), array_to_string(t.tags, ' ')),
    r.first_seen_date,
    r.stars::bigint,
    null::text,
    null::text,
    t.source_url is not null,
    r.language
  from public.github_repos r
  left join public.trend_items t on t.source_url = r.url
 where r.is_hidden = false
   and coalesce(t.status, 'published') = 'published';

comment on view public.mobile_stream is
  '앱의 오늘 · 검색 — 긱뉴스 · 쇼케이스 · GitHub. has_digest 는 GitHub 만 뜻이 있다(false = 아직 한글 정리 전). anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 6-4. mobile_issue : 열 둘을 끝에 붙인다
--
--   date 에 보드를 받은 시각을 더한 이유: HN/arXiv 를 멈추면 아침 7시대에 새로 생기는
--   글은 거의 어제 날짜라, 이미 배포된 앱의 머리 날짜가 점심까지 어제로 남는다.
--
--   github_count 는 최신 daily 보드의 행 수다. 「오늘 처음 본 저장소 수」가 아니다 —
--   이 숫자 바로 아래에 그 보드가 놓이므로 보이는 것과 같아야 한다.
--
--   replace 라 되돌리려면 뷰를 지우고 0013 의 정의로 만든 뒤 grant 를 다시 준다.
-- ---------------------------------------------------------------------------
create or replace view public.mobile_issue as
select
    coalesce(s.issue_no, 1)                        as issue_no,
    coalesce(greatest(f.latest_geek, f.latest_trend, f.latest_board), now()) as date,
    coalesce(c.geek_count, 0)                      as geek_count,
    coalesce(c.trend_count, 0)                     as trend_count,
    -- ↓ 0023
    coalesce(c.show_count, 0)                      as show_count,
    coalesce(c.github_count, 0)                    as github_count
  from (
    select case when jsonb_typeof(value) = 'number' then (value #>> '{}')::int end as issue_no
      from public.app_settings
     where key = 'issue_no'
  ) s
  full join (
    select
      (select max(published_at) from public.geek_news   where is_hidden = false)     as latest_geek,
      (select max(collected_at) from public.trend_items where status = 'published')  as latest_trend,
      (select max(captured_at)  from public.github_trending)                         as latest_board
  ) f on true
  full join (
    select
      (select count(*) from public.geek_news
        where is_hidden = false
          and collected_date = (timezone('Asia/Seoul', now()))::date)                as geek_count,
      (select count(*) from public.trend_items
        where status = 'published'
          and collected_date = (timezone('Asia/Seoul', now()))::date)                as trend_count,
      (select count(*) from public.showcase_items
        where is_hidden = false
          and collected_date = (timezone('Asia/Seoul', now()))::date)                as show_count,
      (select count(*)
         from public.github_trending b
         join public.github_repos r on r.url = b.repo_url and r.is_hidden = false
         left join public.trend_items t on t.source_url = r.url
        where b.period = 'daily'
          and b.snapshot_date = (select max(m.snapshot_date)
                                   from public.github_trending m where m.period = 'daily')
          and coalesce(t.status, 'published') = 'published')                         as github_count
  ) c on true;

comment on view public.mobile_issue is
  '앱 머리 — 호수·최신 시각·오늘(KST) 건수·GitHub 오늘 보드의 행 수. 항상 한 행. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 권한. 새 뷰 셋만 anon 에게 연다. 표 · 대기 목록 · 함수는 service_role 전용이다.
-- ---------------------------------------------------------------------------
revoke all on public.mobile_github_board, public.mobile_github_repo,
              public.mobile_stream, public.digest_queue from anon, authenticated;
grant select on public.mobile_github_board to anon;
grant select on public.mobile_github_repo  to anon;
grant select on public.mobile_stream       to anon;

-- service_role 에게도 이름을 적어 준다. Supabase 는 새 표에 저절로 주던 권한을 거두는
-- 중이라, 기본 권한에 기대면 이 파일은 성공하는데 수집과 정리가 permission denied 로 멈춘다.
grant select, insert, update, delete on public.github_repos, public.github_trending to service_role;
grant select on public.digest_queue, public.mobile_github_board, public.mobile_github_repo,
                public.mobile_stream to service_role;

revoke all on function public.save_github_board(text, jsonb) from public, anon, authenticated;
revoke all on function public.digest_save(text, jsonb, text, text, boolean) from public, anon, authenticated;
grant execute on function public.save_github_board(text, jsonb) to service_role;
grant execute on function public.digest_save(text, jsonb, text, text, boolean) to service_role;

notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------------
-- 스스로 확인한다. 예외가 나면 이 파일 전체가 되돌아간다.
-- ---------------------------------------------------------------------------
do $$
declare
  open_views text[] := array[
    'mobile_feed', 'mobile_trend_detail', 'mobile_issue', 'mobile_showcase', 'mobile_hada_content',
    'mobile_github_board', 'mobile_github_repo', 'mobile_stream'];
  bad text;
begin
  -- 1. anon 은 뷰 여덟 개를 읽는다.
  select string_agg(v, ', ') into bad
    from unnest(open_views) as v
   where not has_table_privilege('anon', format('public.%I', v), 'SELECT');
  if bad is not null then
    raise exception 'anon 이 읽지 못하는 뷰: %', bad;
  end if;

  -- 2. 그 밖의 권한은 없다.
  select string_agg(format('%s:%s', c.relname, p.priv), ', ' order by c.relname, p.priv) into bad
    from pg_class c
   cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) as p(priv)
   where c.relnamespace = 'public'::regnamespace
     and c.relkind in ('r', 'p', 'v', 'm', 'f')
     and has_table_privilege('anon', c.oid, p.priv)
     and not (p.priv = 'SELECT' and c.relname = any (open_views));
  if bad is not null then
    raise exception 'anon 에게 열려 있으면 안 되는 권한: % — 0018 을 먼저 실행하세요', bad;
  end if;

  -- 3. 쓰는 함수는 anon · authenticated 가 부르지 못한다.
  select string_agg(p.oid::regprocedure::text, ', ') into bad
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.proname in ('save_github_board', 'digest_save')
     and (has_function_privilege('anon', p.oid, 'EXECUTE')
          or has_function_privilege('authenticated', p.oid, 'EXECUTE'));
  if bad is not null then
    raise exception 'anon · authenticated 가 부를 수 있는 함수: %', bad;
  end if;

  -- 4. 수집기와 정리 작업(service_role)은 새 표를 읽고 쓰고 새 뷰를 읽는다.
  select string_agg(format('%s:%s', o.name, p.priv), ', ') into bad
    from (values ('github_repos', array['SELECT','INSERT','UPDATE','DELETE']),
                 ('github_trending', array['SELECT','INSERT','UPDATE','DELETE']),
                 ('digest_queue', array['SELECT']),
                 ('mobile_github_board', array['SELECT'])) as o(name, privs)
   cross join unnest(o.privs) as p(priv)
   where not has_table_privilege('service_role', format('public.%I', o.name), p.priv);
  if bad is not null then
    raise exception 'service_role 에게 빠진 권한: %', bad;
  end if;

  -- 5. 예전 정리글의 저장소가 모두 옮겨졌다.
  select string_agg(t.source_url, ', ') into bad
    from public.trend_items t
   where t.source = 'github'
     and t.source_url ~ '^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
     and not exists (select 1 from public.github_repos r where r.url = t.source_url);
  if bad is not null then
    raise exception 'github_repos 로 옮겨지지 않은 저장소: %', left(bad, 500);
  end if;
end $$;
