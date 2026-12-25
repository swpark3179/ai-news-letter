-- =============================================================================
-- AI 뉴스레터 — 전체 스키마 (통합본)
--
-- supabase/migrations/ 의 SQL 을 번호 순서대로 이어 붙인 것입니다.
-- Supabase 대시보드 → SQL Editor 에 이 파일 전체를 붙여넣고 한 번에 Run 하세요.
--
-- 여러 번 실행해도 안전합니다 — 표는 `if not exists`, 시드는
-- `on conflict do nothing`, 뷰는 지우고 다시 만듭니다.
-- 이 파일은 생성물입니다. 스키마를 고칠 때는 migrations/ 의 개별 파일을 고치고
-- npm run sql:bundle 로 다시 만드세요.
-- =============================================================================

-- ===========================================================================
-- 0001_extensions.sql
-- ===========================================================================

-- 0001_extensions.sql
-- gen_random_uuid() 를 쓰기 위한 확장. Supabase 프로젝트에는 보통 이미 켜져 있다.

create extension if not exists pgcrypto with schema extensions;

-- ===========================================================================
-- 0002_core.sql
-- ===========================================================================

-- 0002_core.sql
-- 구성원과 애플리케이션 설정.

-- ---------------------------------------------------------------------------
-- members : 유닛원 + 구독자
--   사내 SSO 로 들어온 사번(emp_no)이 자연 키. Supabase Auth 는 사용하지 않는다.
-- ---------------------------------------------------------------------------
create table if not exists public.members (
  id          uuid primary key default gen_random_uuid(),
  emp_no      text unique not null,
  name        text not null,
  email       text unique,
  dept        text,

  -- unit_lead : Unit 장 / member : 유닛원 / subscriber : 부서 구독자
  role        text not null default 'subscriber'
              check (role in ('unit_lead', 'member', 'subscriber')),
  is_admin    boolean not null default false,

  -- 아바타 표시용. 디자인의 AV 맵(1364~1369행)에 대응한다.
  initial     text,                                   -- '세원'
  avatar_tone text not null default 'gray'
              check (avatar_tone in ('purple', 'blue', 'green', 'yellow', 'gray')),

  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table  public.members       is '유닛원·구독자. 사내 SSO 사번이 자연 키.';
comment on column public.members.role  is 'unit_lead | member | subscriber';
comment on column public.members.avatar_tone is '아바타 배경/글자색 팔레트 선택자';

-- ---------------------------------------------------------------------------
-- app_settings : 디자인의 props 3종(issueNo / publisher / showEnSubtitles) 등
--                운영 중 바뀌는 단순 설정을 key-value 로 보관
-- ---------------------------------------------------------------------------
create table if not exists public.app_settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);

comment on table public.app_settings is '발행 정보 등 런타임 설정 (issue_no, publisher, show_en_subtitles ...)';

-- ===========================================================================
-- 0003_content.sql
-- ===========================================================================

-- 0003_content.sql
-- 네 개 카테고리의 콘텐츠 테이블.
--   긱뉴스 데일리   -> geek_news    (자동 수집, LLM 미사용)
--   트렌드 브리핑   -> trend_items  (자동 수집 + LLM 기사 작성)
--   위클리 리뷰     -> articles (section='review')
--   심층 분석       -> articles (section='deep')

-- ---------------------------------------------------------------------------
-- geek_news : news.hada.io 수집
--
--   PK 는 목록의 "요약부" 링크 URL 이다. 타이틀 href(원문 사이트)가 아니라
--   긱뉴스 내부 토픽 URL 이므로 안정적이고, 재동기화 시 기존 항목을 자연스럽게
--   건너뛸 수 있다.
--     일반 토픽      https://news.hada.io/topic?id=32516
--     긱뉴스 자체글  https://news.hada.io/article/<slug>   (ARTICLE 배지가 붙은 행)
--
--   published_at 은 목록 HTML 의 <time datetime="2026-08-21T01:13:20+09:00"> 를
--   그대로 쓴다. "n일전" 문구를 역산할 필요가 없다.
-- ---------------------------------------------------------------------------
create table if not exists public.geek_news (
  url            text primary key,

  title          text not null,
  summary        text not null,

  published_at   timestamptz not null,
  external_url   text,            -- 타이틀의 href (원문 사이트)
  source_domain  text,            -- span.topicurl 의 "(runjs.app)" 에서 괄호 제거
  points         integer not null default 0,
  comment_count  integer not null default 0,
  submitter      text,            -- '@kciter1' 또는 'GeekNews'

  is_hidden      boolean not null default false,

  collected_at   timestamptz not null default now(),
  collected_date date not null default (timezone('Asia/Seoul', now()))::date
);

comment on table  public.geek_news              is 'news.hada.io 수집분. PK = 요약부 링크(토픽 URL).';
comment on column public.geek_news.url          is '요약부 a[href] 를 절대 URL 로 정규화한 값. 중복 수집 방지 키.';
comment on column public.geek_news.external_url is '타이틀 a[href] — 실제 원문 사이트 주소';
comment on column public.geek_news.published_at is '<time datetime> 속성값 (KST 오프셋 포함)';

-- ---------------------------------------------------------------------------
-- trend_items : 트렌드 브리핑
--
--   PK 는 원본 URL. GitHub Trending 은 daily/weekly/monthly 를 각각 조회해
--   합집합으로 모으므로, 같은 저장소가 여러 기간에 걸쳐도 URL 로 중복 제거된다.
--
--   작성일이 불명확한 출처가 섞여 있어 조회 기준은 collected_date(퍼온 날짜)다.
-- ---------------------------------------------------------------------------
create table if not exists public.trend_items (
  source_url     text primary key,

  -- URL 을 그대로 라우트에 쓸 수 없으므로 결정적 짧은 식별자를 파생시킨다.
  -- /articles/trend/<public_id> 로 접근한다. 값이 source_url 에서 계산되므로
  -- 별도 저장 로직이 없고 재동기화해도 같은 주소를 유지한다.
  public_id      text generated always as (substr(md5(source_url), 1, 12)) stored,

  source         text not null
                 check (source in ('github', 'hn', 'arxiv', 'geeknews')),
  -- github: daily|weekly|monthly / arxiv: cs.AI|cs.CL|cs.IR / hn: top
  source_variant text,

  -- 수집 원문 (AI 가 읽은 재료 — 재생성/감사 목적으로 보관)
  raw_title      text,
  raw_excerpt    text,
  -- {stars, stars_in_period, language, points, comments, arxiv_id, authors, ...}
  metrics        jsonb not null default '{}'::jsonb,

  -- AI 생성 결과
  title          text not null,
  deck           text,
  -- [{ "type": "text" | "head" | "quote", "t": "..." }]
  body           jsonb not null default '[]'::jsonb,
  tags           text[] not null default '{}',

  llm_provider   text check (llm_provider in ('gemini', 'openai')),
  llm_model      text,

  status         text not null default 'published'
                 check (status in ('published', 'review', 'hidden')),

  view_count     integer not null default 0,

  collected_at   timestamptz not null default now(),
  collected_date date not null default (timezone('Asia/Seoul', now()))::date
);

comment on table  public.trend_items                is 'GitHub Trending · HN · arXiv · 긱뉴스를 AI 가 한국어 기사로 요약한 결과. PK = 원본 URL.';
comment on column public.trend_items.source_variant is 'github 은 daily/weekly/monthly, arxiv 는 카테고리';
comment on column public.trend_items.collected_date is '퍼온 날짜(KST). 원문 작성일이 불명확해 이 값으로 조회한다.';
comment on column public.trend_items.body           is '블록 배열 [{type:text|head|quote|table, t, align?, size?, color?, rows?}]';

-- ---------------------------------------------------------------------------
-- articles : 유닛원이 직접 쓰는 글 (위클리 리뷰 / 심층 분석)
-- ---------------------------------------------------------------------------
create table if not exists public.articles (
  id           uuid primary key default gen_random_uuid(),
  slug         text unique,

  section      text not null check (section in ('review', 'deep')),
  title        text not null,
  deck         text,
  body         jsonb not null default '[]'::jsonb,   -- trend_items.body 와 동일 구조
  tags         text[] not null default '{}',

  -- 위클리 리뷰 카드에 표시되는 저장소/출처 라벨 (예: 'github.com/vllm-project/vllm')
  repo_label   text,

  author_id    uuid references public.members (id) on delete set null,

  status       text not null default 'draft'
               check (status in ('draft', 'review', 'published')),
  published_at timestamptz,
  issue_no     integer,

  -- 심층 분석 전용 (월 1회 정기 발표)
  talk_date    timestamptz,
  talk_room    text,
  photo_path   text,          -- Supabase Storage 오브젝트 경로

  read_minutes integer,
  view_count   integer not null default 0,

  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

comment on table  public.articles         is '유닛원 작성 글. section=review(위클리 리뷰) | deep(심층 분석)';
comment on column public.articles.body    is '블록 배열 [{type:text|head|quote|table, t, align?, size?, color?, rows?}]';
comment on column public.articles.repo_label is '위클리 리뷰 카드 상단의 저장소/출처 라벨';

-- ---------------------------------------------------------------------------
-- article_sources : 기사 우측 "원문 소스" 카드
-- ---------------------------------------------------------------------------
create table if not exists public.article_sources (
  id         bigint generated always as identity primary key,
  article_id uuid not null references public.articles (id) on delete cascade,
  kind       text not null check (kind in ('gh', 'hn', 'ax', 'gk')),
  label      text,
  url        text not null,
  seq        integer not null default 0
);

comment on column public.article_sources.kind is 'gh=GITHUB, hn=HN, ax=ARXIV, gk=GEEKNEWS — 디자인의 SRC 맵과 동일';

-- ---------------------------------------------------------------------------
-- comments : 심층 분석 기사의 토론 코멘트
-- ---------------------------------------------------------------------------
create table if not exists public.comments (
  id          uuid primary key default gen_random_uuid(),
  article_id  uuid not null references public.articles (id) on delete cascade,
  member_id   uuid references public.members (id) on delete set null,

  -- member 가 지워져도 표시가 유지되도록 작성 시점 값을 복사해 둔다
  author_name text not null,
  role_tag    text not null default '유닛원',

  body        text not null,
  is_deleted  boolean not null default false,
  created_at  timestamptz not null default now()
);

comment on column public.comments.role_tag is '유닛원 | 구독자 | Unit 장 — 배지 텍스트';

-- ===========================================================================
-- 0004_unit.sql
-- ===========================================================================

-- 0004_unit.sql
-- 유닛 운영 데이터 : 모임 아카이브, 발표/당번 로테이션, 스크랩.

-- ---------------------------------------------------------------------------
-- meetings : 매주 정기 모임 (디자인 MEETINGS, 1624~1643행)
-- ---------------------------------------------------------------------------
create table if not exists public.meetings (
  id           uuid primary key default gen_random_uuid(),
  week_label   text not null,                 -- '8월 3주차'
  met_at       timestamptz not null,
  room         text,                          -- '판교 A동 회의실 4' / '온라인 (Teams)'

  -- ['에이전트 런타임 트렌드 — 사내망 프록시 이슈 공유', ...]
  topics       jsonb not null default '[]'::jsonb,

  presenter_id uuid references public.members (id) on delete set null,
  talk_title   text,
  article_id   uuid references public.articles (id) on delete set null,
  qa_count     integer not null default 0,
  photo_path   text,

  created_at   timestamptz not null default now()
);

comment on table  public.meetings        is '주간 정기 모임 아카이브';
comment on column public.meetings.topics is '토론한 요약 게시물 제목 배열';

create table if not exists public.meeting_attendees (
  meeting_id uuid not null references public.meetings (id) on delete cascade,
  member_id  uuid not null references public.members (id) on delete cascade,
  primary key (meeting_id, member_id)
);

-- ---------------------------------------------------------------------------
-- rotations : 발표 순번(월 1회) + 주간 리뷰 당번
--   디자인의 rotation(2029~2042행) / duty(1954~1963행) 두 목록을 한 테이블로 합침
-- ---------------------------------------------------------------------------
create table if not exists public.rotations (
  id           uuid primary key default gen_random_uuid(),
  kind         text not null check (kind in ('deep', 'weekly')),
  member_id    uuid not null references public.members (id) on delete cascade,

  period_label text not null,                 -- '9월 16일' / '8월 3주차'
  period_start date not null,                 -- 정렬·현재 주기 판별용
  topic        text,                          -- 주간 당번의 담당 주제

  status       text not null default 'planned'
               check (status in ('planned', 'preparing', 'reviewing', 'done')),

  created_at   timestamptz not null default now()
);

comment on table  public.rotations      is 'deep=월 1회 심층 발표 순번, weekly=주간 리뷰 당번';
comment on column public.rotations.status is 'planned(예정) | preparing(준비 중) | reviewing(검토 중) | done(완료)';

-- ---------------------------------------------------------------------------
-- scraps : 구독자 스크랩
--   대상이 세 테이블(articles / trend_items / geek_news)에 흩어져 있어
--   (type, key) 조합으로 참조한다. key 는 articles.id 또는 URL PK.
-- ---------------------------------------------------------------------------
create table if not exists public.scraps (
  member_id   uuid not null references public.members (id) on delete cascade,
  target_type text not null check (target_type in ('article', 'trend', 'geek')),
  target_key  text not null,
  created_at  timestamptz not null default now(),
  primary key (member_id, target_type, target_key)
);

comment on column public.scraps.target_key is 'article 이면 articles.id, trend 면 trend_items.source_url, geek 이면 geek_news.url';

-- ===========================================================================
-- 0005_ops.sql
-- ===========================================================================

-- 0005_ops.sql
-- 운영 : 동기화 실행 로그, 분할 암호화 업로드 이력.

-- ---------------------------------------------------------------------------
-- sync_runs : 수집 파이프라인 실행 기록
--   관리자 화면의 pipeline.log 콘솔(디자인 722~736행)이 이 테이블을 읽는다.
-- ---------------------------------------------------------------------------
create table if not exists public.sync_runs (
  id             uuid primary key default gen_random_uuid(),

  kind           text not null check (kind in ('geeknews', 'trend')),
  provider       text check (provider in ('gemini', 'openai')),   -- geeknews 는 null
  trigger        text not null default 'manual'
                 check (trigger in ('schedule', 'manual', 'admin_ui')),

  status         text not null default 'running'
                 check (status in ('running', 'success', 'failed')),

  started_at     timestamptz not null default now(),
  finished_at    timestamptz,

  fetched_count  integer not null default 0,   -- 원문에서 긁어온 총 건수
  new_count      integer not null default 0,   -- 기존 PK 와 겹치지 않은 신규 건수
  inserted_count integer not null default 0,   -- 실제 저장된 건수
  skipped_count  integer not null default 0,   -- 중복/기간 밖으로 건너뛴 건수

  -- [{ "at": "07:12:04", "level": "info"|"warn"|"error"|"done", "msg": "..." }]
  logs           jsonb not null default '[]'::jsonb,
  error          text
);

comment on table  public.sync_runs      is '긱뉴스/트렌드 동기화 실행 기록. 관리자 콘솔의 pipeline.log 원천.';
comment on column public.sync_runs.logs is '진행 로그 배열 — 관리자 화면이 폴링해 콘솔에 렌더';

-- ---------------------------------------------------------------------------
-- attachments : 발표 자료 분할 암호화 업로드
--   사내 정책상 1회 전송 최대 10MB → 클라이언트에서 조각내 AES-256-GCM 으로
--   암호화 전송하고, 서버가 복호화해 Storage 에 합친다.
-- ---------------------------------------------------------------------------
create table if not exists public.attachments (
  id               uuid primary key default gen_random_uuid(),
  article_id       uuid references public.articles (id) on delete cascade,

  file_name        text not null,
  mime_type        text,
  size_bytes       bigint not null,

  chunk_size_bytes integer not null,
  chunk_count      integer not null,
  received_chunks  integer not null default 0,

  status           text not null default 'pending'
                   check (status in ('pending', 'uploading', 'assembling', 'stored', 'failed')),

  storage_path     text,
  uploaded_by      uuid references public.members (id) on delete set null,
  error            text,

  -- 이 업로드 전용 AES-256-GCM 키(base64). 서버가 생성해 HTTPS 로 클라이언트에
  -- 내려주고, 조각을 복호화하는 데 쓴다. 업로드가 끝나면 null 로 지운다.
  -- 이 테이블은 RLS 로 잠겨 있어 service_role 만 읽을 수 있다.
  encryption_key   text,

  created_at       timestamptz not null default now(),
  completed_at     timestamptz
);

comment on table  public.attachments        is '발표 자료 분할 암호화 업로드 이력 (10MB 전송 한도 대응)';
comment on column public.attachments.status is 'pending → uploading → assembling → stored / failed';
comment on column public.attachments.encryption_key is '업로드 진행 중에만 보관하는 임시 AES 키. 완료 시 null 로 지운다.';

-- ===========================================================================
-- 0006_indexes.sql
-- ===========================================================================

-- 0006_indexes.sql
-- 화면 쿼리 패턴에 맞춘 인덱스와 갱신 트리거.

-- 긱뉴스 : 1면 사이드바(최신 8건), 목록 화면(수집일 기준)
create index if not exists geek_news_published_at_idx
  on public.geek_news (published_at desc)
  where is_hidden = false;

create index if not exists geek_news_collected_date_idx
  on public.geek_news (collected_date desc, published_at desc);

-- 트렌드 브리핑 : 퍼온 날짜 + 출처별 조회 (1면 3열 그룹, 섹션 필터)
create index if not exists trend_items_collected_date_source_idx
  on public.trend_items (collected_date desc, source, collected_at desc)
  where status = 'published';

create index if not exists trend_items_source_variant_idx
  on public.trend_items (source, source_variant);

-- /articles/trend/<public_id> 라우트 조회
create unique index if not exists trend_items_public_id_idx
  on public.trend_items (public_id);

-- 기사 : 섹션별 최신 발행분
create index if not exists articles_section_published_idx
  on public.articles (section, published_at desc nulls last)
  where status = 'published';

create index if not exists articles_status_updated_idx
  on public.articles (status, updated_at desc);

create index if not exists articles_author_idx
  on public.articles (author_id);

create index if not exists article_sources_article_idx
  on public.article_sources (article_id, seq);

create index if not exists comments_article_idx
  on public.comments (article_id, created_at)
  where is_deleted = false;

-- 모임 / 로테이션
create index if not exists meetings_met_at_idx
  on public.meetings (met_at desc);

create index if not exists rotations_kind_period_idx
  on public.rotations (kind, period_start desc);

-- 운영
create index if not exists sync_runs_kind_started_idx
  on public.sync_runs (kind, started_at desc);

create index if not exists attachments_article_idx
  on public.attachments (article_id, created_at desc);

-- ---------------------------------------------------------------------------
-- updated_at 자동 갱신
-- ---------------------------------------------------------------------------
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists members_touch_updated_at on public.members;
create trigger members_touch_updated_at
  before update on public.members
  for each row execute function public.touch_updated_at();

drop trigger if exists articles_touch_updated_at on public.articles;
create trigger articles_touch_updated_at
  before update on public.articles
  for each row execute function public.touch_updated_at();

drop trigger if exists app_settings_touch_updated_at on public.app_settings;
create trigger app_settings_touch_updated_at
  before update on public.app_settings
  for each row execute function public.touch_updated_at();

-- ===========================================================================
-- 0007_rls.sql
-- ===========================================================================

-- 0007_rls.sql
-- RLS 정책.
--
-- 이 서비스는 Supabase Auth 를 쓰지 않는다. 로그인은 사내 SSO 이고, 브라우저에는
-- Supabase 키를 일절 내려보내지 않는다. 모든 DB 접근은 Next.js 서버가
-- service_role 키로 수행한다.
--
-- 따라서 "RLS 를 켜고 정책은 하나도 만들지 않는" 구성이 맞다.
--   - service_role 은 RLS 를 우회하므로 서버 코드는 정상 동작한다.
--   - anon / authenticated 롤은 정책이 없으므로 모든 접근이 거부된다.
--     (anon 키가 유출되거나 실수로 클라이언트에서 호출해도 사내 콘텐츠가 새지 않는다)
--
-- 나중에 클라이언트 직접 조회가 필요해지면 그때 select 정책을 명시적으로 추가한다.

alter table public.members           enable row level security;
alter table public.app_settings      enable row level security;
alter table public.geek_news         enable row level security;
alter table public.trend_items       enable row level security;
alter table public.articles          enable row level security;
alter table public.article_sources   enable row level security;
alter table public.comments          enable row level security;
alter table public.meetings          enable row level security;
alter table public.meeting_attendees enable row level security;
alter table public.rotations         enable row level security;
alter table public.scraps            enable row level security;
alter table public.sync_runs         enable row level security;
alter table public.attachments       enable row level security;

-- anon / authenticated 롤에 남아 있을 수 있는 기본 권한도 회수해 둔다.
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke all on all functions in schema public from anon, authenticated;

-- ===========================================================================
-- 0008_seed.sql
-- ===========================================================================

-- 0008_seed.sql
-- 초기 데이터. 여러 번 실행해도 안전하도록 idempotent 하게 작성한다.
--
-- 발행 호수 하나만 심는다. mobile_issue 뷰(0013)가 이 값을 기준으로 오늘의 호수를
-- 계산한다.
--
-- 예전에는 구성원 명부(members) · 발표 순번(rotations) 시드와 지면 머리 · 푸터용 설정이
-- 함께 있었다. 로그인 · 관리자 · 모임 기능을 걷어 내면서(2단계) 읽는 곳이 없어졌고,
-- 표는 0020 이 graveyard 로 옮기므로 여기서도 지웠다.

insert into public.app_settings (key, value) values
  ('issue_no', '128'::jsonb)
on conflict (key) do nothing;

-- ===========================================================================
-- 0009_scraps.sql
-- ===========================================================================

-- 0009_scraps.sql
-- 보관함(스크랩) 조회용 인덱스.
--
-- 테이블 자체는 0004_unit.sql 에 이미 있다. 화면이 붙으면서 생긴 조회 패턴은
-- 세 가지다.
--   1) 내 보관함        member_id + 최근 보관순        → scraps_member_created_idx
--   2) 목록의 보관 여부  (member_id, target_type, target_key) 다건 → PK 인덱스로 처리
--   3) 관리자 통계      (target_type, target_key) 로 묶어 세기 → scraps_target_idx

create index if not exists scraps_member_created_idx
  on public.scraps (member_id, created_at desc);

create index if not exists scraps_target_idx
  on public.scraps (target_type, target_key);

comment on table public.scraps is
  '사용자가 나중에 다시 읽으려고 보관해 둔 게시물. 목록은 본인만 보고, 집계는 관리자 화면에서만 본다.';

-- ===========================================================================
-- 0010_google_identities.sql
-- ===========================================================================

-- =============================================================================
--  0010_google_identities.sql
--  모바일 앱의 Google 로그인을 웹의 기존 계정(public.members)에 잇는다.
--
--  출처:      swpark3179/ai-news-letter-mobile 저장소의 server/migrations/ 에서 가져왔다
--  적용 방법: Supabase SQL 편집기에 붙여 넣고 실행
--             (이 저장소는 Supabase CLI 를 쓰지 않고 수동 적용한다)
--  적용 후:   `npm run sql:bundle` 로 supabase/ALL_MIGRATIONS.sql 을 다시 만든다
--
--  배경 — 이 마이그레이션이 왜 이렇게 생겼는가
--  ---------------------------------------------------------------------------
--  웹의 사용자 테이블은 `public.members` 이고 **자연 키가 사번(emp_no)** 이다.
--  `email` 은 nullable 이고, 0008_seed.sql 로 들어간 계정들은 email 이 비어 있다.
--  그래서 "Google 메일로 기존 계정을 찾는다"만으로는 기존 가입자와 이어 붙지 않는다.
--
--  연결 규칙을 세 단계로 둔 이유가 그것이다:
--    1) google_sub 매칭        — 재로그인. 가장 확실하다.
--    2) 검증된 이메일 매칭      — members.email 이 채워진 계정에 한해 자동 연결.
--    3) 신규 members 행 생성    — 위 둘이 실패하면 자동 가입(사용자 결정).
--       이때 emp_no 는 `google:<sub>` 로 채운다. 실제 사번(숫자 8자리)과 절대
--       충돌하지 않으면서 NOT NULL UNIQUE 제약을 만족시키기 위해서다.
--       앱은 이 형태를 알아보고 「사번으로 기존 계정 연결」 안내를 띄운다.
--
--  2) 가 실제로 동작하게 하려면 members.email 을 채워야 한다.
--  맨 아래 「선택: 이메일 백필」을 참고.
-- =============================================================================

-- ── 1. Google 계정 ↔ 멤버 매핑 ───────────────────────────────────────────────
create table if not exists public.member_google_identities (
  -- Google 계정의 불변 식별자(OpenID Connect `sub`).
  -- Google 공식 문서: "unique among all Google Accounts and never reused".
  -- 이메일은 바뀔 수 있으므로 이쪽을 키로 잡는다.
  google_sub     text primary key,

  member_id      uuid not null references public.members (id) on delete cascade,

  -- 마지막 로그인 시점의 값. 참고용이며 식별에 쓰지 않는다.
  google_email   text not null,
  email_verified boolean not null default false,

  -- Workspace 도메인(`hd` 클레임). 사내 계정 제한을 켤 때 쓴다.
  hosted_domain  text,

  display_name   text,
  picture_url    text,

  linked_at      timestamptz not null default now(),
  last_login_at  timestamptz,

  -- 한 멤버가 여러 Google 계정을 붙이는 것은 허용하되(퇴사·재입사 등),
  -- 같은 Google 계정이 두 멤버에 붙는 것은 primary key 가 막는다.
  constraint member_google_identities_email_not_blank check (length(trim(google_email)) > 0)
);

comment on table public.member_google_identities is
  '모바일 앱 Google 로그인 ↔ members 매핑. google_sub 가 불변 식별자다.';
comment on column public.member_google_identities.google_sub is
  'OpenID Connect sub 클레임. 이메일이 바뀌어도 유지된다.';
comment on column public.member_google_identities.hosted_domain is
  'ID 토큰의 hd 클레임. 개인 Gmail 은 null 이다. 도메인 제한을 켤 때 검사한다.';

create index if not exists member_google_identities_member_idx
  on public.member_google_identities (member_id);

-- 이메일로 기존 계정을 찾을 때 쓰는 대소문자 무시 조회용 인덱스.
-- members.email 에는 이미 (대소문자 구분) unique 제약이 있다.
create index if not exists members_email_lower_idx
  on public.members (lower(email))
  where email is not null;

-- ── 2. 모바일 세션(리프레시 토큰) ────────────────────────────────────────────
-- 웹은 HttpOnly 쿠키 `ainl_session` 에 8시간짜리 JWT 를 담는다.
-- 앱에서 8시간마다 다시 로그인하게 할 수는 없으므로,
-- 짧은 액세스 토큰 + 긴 리프레시 토큰으로 나눈다.
-- 원문 토큰은 저장하지 않고 sha256 해시만 남긴다.
create table if not exists public.member_refresh_tokens (
  id           uuid primary key default gen_random_uuid(),
  member_id    uuid not null references public.members (id) on delete cascade,

  -- encode(digest(raw_token, 'sha256'), 'hex')
  token_hash   text not null unique,

  -- 「iPhone 15 · iOS 26.1」 같은 사람이 읽을 수 있는 라벨. 세션 목록용.
  device_label text,

  created_at   timestamptz not null default now(),
  expires_at   timestamptz not null,
  revoked_at   timestamptz,
  last_used_at timestamptz
);

comment on table public.member_refresh_tokens is
  '모바일 앱 리프레시 토큰. 원문이 아니라 sha256 해시를 저장한다.';

create index if not exists member_refresh_tokens_member_idx
  on public.member_refresh_tokens (member_id)
  where revoked_at is null;

create index if not exists member_refresh_tokens_expiry_idx
  on public.member_refresh_tokens (expires_at)
  where revoked_at is null;

-- ── 3. RLS ───────────────────────────────────────────────────────────────────
-- 이 저장소의 규칙(0007_rls.sql)과 같다: RLS 는 켜되 정책은 두지 않고,
-- 모든 접근은 Next 서버의 service_role 로만 한다.
alter table public.member_google_identities enable row level security;
alter table public.member_refresh_tokens    enable row level security;

revoke all on public.member_google_identities from anon, authenticated;
revoke all on public.member_refresh_tokens    from anon, authenticated;

-- ── 4. 선택: 이메일 백필 ─────────────────────────────────────────────────────
-- members.email 이 비어 있으면 Google 메일로 기존 계정을 자동으로 찾을 수 없다.
-- 사내 메일 규칙이 확정되면 아래처럼 한 번 채워 두는 것이 좋다.
-- (규칙을 모르는 상태로 실행하면 엉뚱한 계정이 연결될 수 있으니 그냥 두어도 된다 —
--  그 경우 사용자는 앱에서 「사번으로 기존 계정 연결」을 쓰면 된다.)
--
--   update public.members
--      set email = emp_no || '@example.com'
--    where email is null
--      and emp_no ~ '^[0-9]{8}$';
--
-- 백필 전에 충돌 여부를 먼저 확인할 것:
--   select emp_no || '@example.com' as candidate, count(*)
--     from public.members
--    where email is null and emp_no ~ '^[0-9]{8}$'
--    group by 1 having count(*) > 1;

-- ===========================================================================
-- 0011_apple_identities.sql
-- ===========================================================================

-- =============================================================================
--  0011_apple_identities.sql
--  모바일 앱의 Apple 로그인을 웹의 기존 계정(public.members)에 잇는다.
--
--  출처:      swpark3179/ai-news-letter-mobile 저장소의 server/migrations/ 에서 가져왔다
--  적용 방법: Supabase SQL 편집기에 붙여 넣고 실행
--             (이 저장소는 Supabase CLI 를 쓰지 않고 수동 적용한다)
--  적용 후:   `npm run sql:bundle` 로 supabase/ALL_MIGRATIONS.sql 을 다시 만든다
--  선행:      0010_google_identities.sql
--
--  배경 — 왜 로그인 수단이 하나 더 늘었는가
--  ---------------------------------------------------------------------------
--  App Store 가이드라인 4.8 은 제3자 로그인(Google 등)만 제공하는 앱에
--  「동등한 다른 수단」을 함께 두라고 요구한다. 예외(사내 계정 전용 앱)를
--  주장할 수도 있지만, 그러려면 서버에서 도메인을 실제로 잠가야 한다
--  (ALLOWED_HOSTED_DOMAINS). 현재 방침은 「제한 없음」이라 예외가 성립하지 않는다.
--  자세한 판단 근거는 모바일 저장소 docs/10-deploy-ios.md 의 「가이드라인 4.8」.
--
--  왜 member_google_identities 를 고쳐 쓰지 않고 표를 하나 더 만드는가
--  ---------------------------------------------------------------------------
--  두 가지 이유다.
--    1) 0010 은 이미 적용되었을 수 있다. 적용된 표의 PK 이름을 바꾸는 것은
--       되돌리기 어려운 마이그레이션이 된다.
--    2) 두 공급자가 실제로 다르다. Apple 은 「이메일 가리기」로 릴레이 주소를
--       내주고(is_private_email), 이름과 메일을 **최초 인증 때 한 번만** 준다.
--       Google 에는 hosted_domain(hd) 이 있고 Apple 에는 없다.
--       공용 표에 억지로 합치면 절반이 늘 비어 있는 열이 된다.
--
--  대신 두 표를 같은 모양으로 맞춰 두었다 — 조회 코드가 거의 같다.
--  (src/lib/auth/social-identity.ts)
-- =============================================================================

-- ── 1. Apple 계정 ↔ 멤버 매핑 ────────────────────────────────────────────────
create table if not exists public.member_apple_identities (
  -- Apple ID 의 불변 식별자(ID 토큰의 `sub`).
  -- **팀 단위로만 고유하다** — 같은 Apple ID 라도 다른 개발자 팀의 앱에서는
  -- 다른 sub 을 받는다. 우리에게는 한 팀뿐이라 문제가 없다.
  apple_sub        text primary key,

  member_id        uuid not null references public.members (id) on delete cascade,

  -- 마지막 로그인 시점의 값. 참고용이며 식별에 쓰지 않는다.
  -- Apple 은 「이메일 가리기」를 고른 사용자에게 @privaterelay.appleid.com
  -- 주소를 주므로 **비어 있을 수 있다**(재로그인 때 토큰에서 빠지는 경우).
  apple_email      text,
  email_verified   boolean not null default false,

  -- 릴레이 주소인지. 앱은 이 경우 주소 대신 「Apple 비공개 이메일」을 보여 준다.
  is_private_email boolean not null default false,

  -- Apple 이 최초 인증에서 한 번만 주는 이름. 놓치면 다시 받을 수 없다.
  display_name     text,

  linked_at        timestamptz not null default now(),
  last_login_at    timestamptz,

  constraint member_apple_identities_email_not_blank
    check (apple_email is null or length(trim(apple_email)) > 0)
);

comment on table public.member_apple_identities is
  '모바일 앱 Apple 로그인 ↔ members 매핑. apple_sub 가 불변 식별자다.';
comment on column public.member_apple_identities.apple_sub is
  'Apple ID 토큰의 sub 클레임. 개발자 팀 단위로 고유하고 바뀌지 않는다.';
comment on column public.member_apple_identities.apple_email is
  '마지막 로그인 때의 메일. 「이메일 가리기」면 릴레이 주소이고, 없을 수도 있다.';
comment on column public.member_apple_identities.is_private_email is
  'true 면 릴레이 주소다. 사람에게 그대로 보여 주지 않는다.';

create index if not exists member_apple_identities_member_idx
  on public.member_apple_identities (member_id);

-- 검증된 메일로 기존 계정을 찾을 때 쓰는 대소문자 무시 조회용.
-- (members 쪽 인덱스는 0010 에서 이미 만들었다.)
create index if not exists member_apple_identities_email_lower_idx
  on public.member_apple_identities (lower(apple_email))
  where apple_email is not null;

-- ── 2. RLS ───────────────────────────────────────────────────────────────────
-- 0007_rls.sql·0010 과 같은 규칙: RLS 는 켜되 정책은 두지 않고,
-- 모든 접근은 Next 서버의 service_role 로만 한다.
alter table public.member_apple_identities enable row level security;
revoke all on public.member_apple_identities from anon, authenticated;

-- ── 3. 자동 가입 계정의 emp_no ───────────────────────────────────────────────
-- 0010 이 Google 자동 가입 계정에 `google:<sub>` 을 넣은 것과 같은 규칙으로
-- Apple 은 `apple:<sub>` 을 쓴다. 실제 사번(숫자 8자리)과 절대 충돌하지 않고,
-- 앱이 접두사를 보고 「사번으로 기존 계정 연결」 안내를 띄운다.
--
-- 지금 어떤 계정이 자동 가입으로 만들어졌는지 보려면:
--
--   select emp_no, name, email, created_at
--     from public.members
--    where emp_no like 'google:%' or emp_no like 'apple:%'
--    order by created_at desc;
--
-- 같은 사람이 Google 과 Apple 로 각각 들어오면 계정이 둘 생긴다. 이메일이
-- 같으면 두 번째 로그인이 첫 계정에 이어 붙지만, Apple 「이메일 가리기」를
-- 쓰면 이메일이 달라 이어 붙지 않는다. 그때는 앱의 「사번으로 기존 계정 연결」로
-- 합친다 (모바일 저장소 docs/05-account-linking.md 의 「엣지 케이스」).

-- ===========================================================================
-- 0012_member_epid.sql
-- ===========================================================================

-- =============================================================================
--  0012_member_epid.sql
--  사내 SSO(Knox 트레이)가 돌려주는 EPID 를 members 에 담는다.
--
--  적용 방법: Supabase SQL 편집기에 붙여 넣고 실행
--             (이 저장소는 Supabase CLI 를 쓰지 않고 수동 적용한다)
--  적용 후:   `npm run sql:bundle` 로 supabase/ALL_MIGRATIONS.sql 을 다시 만든다
--  선행:      0002_core.sql (members)
--
--  왜 사번(emp_no)만으로 충분하지 않은가
--  ---------------------------------------------------------------------------
--  트레이가 돌려주는 식별자는 EPID 이고, 이 조직에서 EPID 는 사번과 **다른 값**이다.
--  그래서 사번 컬럼에 밀어 넣지 않고 따로 둔다. 로그인 조회의 기준 키는 EPID 이며
--  (src/lib/auth/current-user.ts 의 resolveMemberFromSso), 사번은 EPID 를 아직
--  모르는 기존 계정을 찾아내는 폴백으로만 쓰인다.
--
--  왜 백필하지 않는가
--  ---------------------------------------------------------------------------
--  EPID 와 사번이 다른 체계이므로 `epid = emp_no` 로 채우면 **틀린 값**이 아래
--  유니크 인덱스를 선점한다. 그러면 정작 진짜 EPID 로 로그인한 사람이 23505 로
--  막힌다. 기존 시드 계정은 첫 SSO 로그인 때 사번 폴백으로 찾아낸 뒤 그 행에
--  EPID 를 채우는 방식(백필)으로 자연스럽게 이어 붙는다.
-- =============================================================================

alter table public.members add column if not exists epid text;

comment on column public.members.epid is
  '사내 SSO(Knox) 사원 식별자. 사번(emp_no)과는 다른 별도 ID. 최초 SSO 로그인 때 채워진다.';

-- 아직 EPID 를 모르는 계정이 많으므로 null 은 여러 행이 가질 수 있어야 한다.
-- 일반 unique 제약은 null 을 서로 다른 값으로 보아 허용하지만, 의도를 분명히
-- 남기고 인덱스 크기를 줄이기 위해 부분 유니크 인덱스로 건다.
create unique index if not exists members_epid_key
  on public.members (epid)
  where epid is not null;

-- ===========================================================================
-- 0013_mobile_read_access.sql
-- ===========================================================================

-- 0013_mobile_read_access.sql
-- 모바일 앱이 읽을 뷰 3개와 anon 권한.
--
-- ---------------------------------------------------------------------------
-- 0007_rls.sql 의 방침을 여기서 한 걸음 넓힌다
-- ---------------------------------------------------------------------------
-- 0007 은 "RLS 를 켜고 정책은 하나도 만들지 않는" 구성이었다. 브라우저에 Supabase
-- 키를 내려보내지 않고 모든 접근을 Next.js 서버가 service_role 로 대신하기 때문이다.
-- 그 파일의 마지막 줄이 이 변경을 예고해 두었다 —
--   "나중에 클라이언트 직접 조회가 필요해지면 그때 select 정책을 명시적으로 추가한다."
--
-- 모바일 앱이 그 경우다. 앱은 웹 API 를 거치지 않고 PostgREST 를 직접 읽는다.
-- 앱 바이너리에는 anon 키가 실린다(그것이 anon 키의 설계다). 따라서 안전성은
-- 전적으로 아래 grant 구성에서 나온다.
--
-- **테이블이 아니라 뷰만 연다.** 두 가지 이유다.
--
--   ① 쿼리 표면을 좁힌다. 테이블에 grant 하면 PostgREST 가 그 테이블의 모든
--      컬럼·필터·정렬을 열어 준다. 뷰만 열면 노출 범위가 뷰 정의로 고정된다.
--      숨긴 콘텐츠 필터(is_hidden / status)도 뷰 안에 박혀 있어 우회할 길이 없다.
--
--   ② 목록의 지표 문구(meta)를 SQL 이 만들어 내려보낸다. 이 규칙을 클라이언트로
--      옮겨 적으면 규칙이 두 벌이 되고, 그건 이미 한 번 어긋난 지점이다.
--      정본은 웹의 src/lib/trendItem.ts 의 metricOf() / metaTextOf() 다.
--
--      웹과 일부러 다르게 둔 곳이 하나 있다. metrics 의 값이 숫자가 아니면
--      (예: comments 에 문자열이 들어오면) 웹은 그 값을 그대로 이어 붙이지만
--      여기서는 지표를 비운다. 수집 스크립트가 숫자만 넣으므로 실제로는 생기지
--      않는 경우이고, 생겼다면 화면에 이상한 문구를 내보내는 것보다 비우는 편이 낫다.
--
-- 뷰는 security_invoker 를 켜지 않는다(기본값). 소유자 권한으로 돌아야 anon 이
-- 뷰를 읽어도 밑에 있는 테이블의 RLS 를 건드리지 않는다.
--
-- 열리는 것: mobile_feed · mobile_trend_detail · mobile_issue (SELECT 만)
-- 닫힌 채로 남는 것: 원본 테이블 전부, members · scraps · articles · comments
--
-- 앱이 거는 질의는 mobile/docs/03-api-contract.md 에 적어 두었다.
-- ---------------------------------------------------------------------------

-- 컬럼 구성이 바뀌어도 다시 실행할 수 있도록 지우고 만든다.
drop view if exists public.mobile_feed;
drop view if exists public.mobile_trend_detail;
drop view if exists public.mobile_issue;

-- ---------------------------------------------------------------------------
-- mobile_feed : 목록 화면 전부를 덮는 하나의 뷰
--
--   긱뉴스와 트렌드를 같은 모양으로 정규화한 union 이다. 홈은 이 뷰를 그대로
--   시간 역순으로 읽고, 긱뉴스 탭·트렌드 탭은 type/source 필터만 더한다.
--
--   union 을 뷰 안에서 해 두는 것이 핵심이다. 앱이 두 테이블을 따로 읽어 합치면
--   커서가 서로 다른 시간축(geek=published_at, trend=collected_at)을 하나로
--   다루게 되고, 그 지점에서 항목이 조용히 사라진다.
--
--   published_at 의 의미:
--     geek  — 긱뉴스 목록의 <time datetime> (원문 게시 시각)
--     trend — collected_at. trend_items 에는 원문 발행일 컬럼이 없다.
-- ---------------------------------------------------------------------------
create view public.mobile_feed as
select
    'geek'::text                                   as type,
    g.url                                          as key,
    null::text                                     as source,
    null::text                                     as repo,
    g.title                                        as title,
    g.summary                                      as lede,
    -- 디자인 규칙: "github.com · 42 points · 댓글 12"
    concat_ws(' · ',
      nullif(btrim(coalesce(g.source_domain, '')), ''),
      g.points || ' points',
      '댓글 ' || g.comment_count
    )                                              as meta,
    g.published_at                                 as published_at,
    -- 원문 사이트(external_url)가 아니라 긱뉴스 토픽 URL 을 연다. 요약과 댓글이
    -- 거기 있고, 이 값이 곧 담기 키다.
    g.url                                          as open_url,
    coalesce(g.source_domain, '')                  as host,
    null::text                                     as public_id,
    null::text                                     as source_variant,
    concat_ws(' ', g.title, g.summary)             as search_text
  from public.geek_news g
  where g.is_hidden = false

union all

select
    'trend'::text,
    t.source_url,
    t.source,
    -- 저장소 이름이 AI 헤드라인보다 눈에 빨리 들어와 제목 자리를 가져간다.
    -- raw_title 이 비어도 PK 가 https://github.com/{owner}/{repo} 라 복구할 수 있다.
    case
      when t.source <> 'github' then null
      else coalesce(
        nullif(btrim(coalesce(t.raw_title, '')), ''),
        nullif(regexp_replace(t.source_url, '^https?://github\.com/|/+$', '', 'g'), t.source_url)
      )
    end,
    t.title,
    coalesce(t.deck, ''),
    -- "★ 4,812 this week · Python" / "412 comments" / "arXiv:2608.01234"
    concat_ws(' · ', m.metric, nullif(btrim(coalesce(m.language, '')), '')),
    t.collected_at,
    t.source_url,
    coalesce(substring(t.source_url from '^https?://([^/?#]+)'), ''),
    t.public_id,
    t.source_variant,
    concat_ws(' ', t.title, t.deck, t.raw_title, array_to_string(t.tags, ' '))
  from public.trend_items t
  -- metrics 는 jsonb 라 어떤 값이든 들어올 수 있다. 숫자인지 먼저 확인하고 꺼낸다 —
  -- 한 행의 이상한 값 때문에 목록 전체가 죽으면 안 된다.
  cross join lateral (
    select
      t.metrics ->> 'language' as language,
      case t.source
        when 'github' then
          case
            when coalesce(
                   case when jsonb_typeof(t.metrics -> 'stars_in_period') = 'number'
                        then nullif((t.metrics ->> 'stars_in_period')::bigint, 0) end,
                   case when jsonb_typeof(t.metrics -> 'stars') = 'number'
                        then nullif((t.metrics ->> 'stars')::bigint, 0) end
                 ) is null then null
            else '★ '
              || btrim(to_char(
                   coalesce(
                     case when jsonb_typeof(t.metrics -> 'stars_in_period') = 'number'
                          then nullif((t.metrics ->> 'stars_in_period')::bigint, 0) end,
                     case when jsonb_typeof(t.metrics -> 'stars') = 'number'
                          then nullif((t.metrics ->> 'stars')::bigint, 0) end
                   ), 'FM999,999,999,999'))
              || ' '
              || case t.source_variant
                   when 'weekly'  then 'this week'
                   when 'monthly' then 'this month'
                   else 'today'
                 end
          end
        when 'hn' then
          case when jsonb_typeof(t.metrics -> 'comments') = 'number'
                 and nullif((t.metrics ->> 'comments')::bigint, 0) is not null
               then (t.metrics ->> 'comments') || ' comments' end
        when 'arxiv' then
          case when nullif(btrim(coalesce(t.metrics ->> 'arxiv_id', '')), '') is not null
               then 'arXiv:' || btrim(t.metrics ->> 'arxiv_id') end
        when 'geeknews' then
          case when jsonb_typeof(t.metrics -> 'points') = 'number'
                 and nullif((t.metrics ->> 'points')::bigint, 0) is not null
               then (t.metrics ->> 'points') || ' points' end
      end as metric
  ) m
  where t.status = 'published';

comment on view public.mobile_feed is
  '모바일 목록용. geek_news + trend_items 를 FeedItem 모양으로 정규화한 union. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- mobile_trend_detail : 트렌드 상세
--
--   body(jsonb) 와 tags 는 목록 질의에 실리면 무거우므로 mobile_feed 와 나눈다.
-- ---------------------------------------------------------------------------
create view public.mobile_trend_detail as
select
    t.source_url                                   as key,
    t.source                                       as source,
    t.public_id                                    as public_id,
    case
      when t.source <> 'github' then null
      else coalesce(
        nullif(btrim(coalesce(t.raw_title, '')), ''),
        nullif(regexp_replace(t.source_url, '^https?://github\.com/|/+$', '', 'g'), t.source_url)
      )
    end                                            as repo,
    t.source_variant                               as source_variant,
    t.title                                        as title,
    coalesce(t.deck, '')                           as deck,
    coalesce(t.raw_title, '')                      as raw_title,
    coalesce(substring(t.source_url from '^https?://([^/?#]+)'), '') as host,
    t.collected_at                                 as collected_at,
    t.llm_model                                    as llm_model,
    t.body                                         as body,
    t.tags                                         as tags
  from public.trend_items t
  where t.status = 'published';

comment on view public.mobile_trend_detail is
  '모바일 트렌드 상세. trend_items.body 를 그대로 내보낸다. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- mobile_issue : 홈 마스트헤드 (항상 한 행)
--
--   건수 기준은 웹의 countGeekNewsToday() / countTrendToday() 와 같은
--   collected_date(KST) 다. 원문 발행일이 불명확한 출처가 섞여 있어 "오늘 몇 건을
--   퍼왔나"가 유일하게 말이 되는 셈법이다.
--
--   한 가지는 웹과 일부러 다르다: 웹의 두 함수는 is_hidden / status 를 보지 않지만
--   여기서는 건다. 이 숫자 바로 아래에 그 목록이 붙으므로, 목록에 없는 것을 세면
--   "긱뉴스 8" 아래에 7건이 보이는 일이 생긴다.
-- ---------------------------------------------------------------------------
create view public.mobile_issue as
select
    coalesce(s.issue_no, 1)                        as issue_no,
    coalesce(greatest(f.latest_geek, f.latest_trend), now()) as date,
    coalesce(c.geek_count, 0)                      as geek_count,
    coalesce(c.trend_count, 0)                     as trend_count
  from (
    select case when jsonb_typeof(value) = 'number' then (value #>> '{}')::int end as issue_no
      from public.app_settings
     where key = 'issue_no'
  ) s
  full join (
    select
      (select max(published_at) from public.geek_news   where is_hidden = false)     as latest_geek,
      (select max(collected_at) from public.trend_items where status = 'published')  as latest_trend
  ) f on true
  full join (
    select
      (select count(*) from public.geek_news
        where is_hidden = false
          and collected_date = (timezone('Asia/Seoul', now()))::date)                as geek_count,
      (select count(*) from public.trend_items
        where status = 'published'
          and collected_date = (timezone('Asia/Seoul', now()))::date)                as trend_count
  ) c on true;

comment on view public.mobile_issue is
  '모바일 홈 마스트헤드 — 호수·최신 시각·오늘(KST) 건수. 항상 한 행. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 권한
--
--   0007 이 anon 에게서 모든 권한을 회수했으므로, 이 세 줄이 anon 이 가진 권한의
--   전부가 된다. 나중에 뷰를 더 만들더라도 여기에 명시적으로 적기 전까지는
--   열리지 않는다 — grant 를 스키마 단위로 주지 않는 이유다.
-- ---------------------------------------------------------------------------
grant usage on schema public to anon;
grant select on public.mobile_feed         to anon;
grant select on public.mobile_trend_detail to anon;
grant select on public.mobile_issue        to anon;

-- ===========================================================================
-- 0014_showcase.sql
-- ===========================================================================

-- 0014_showcase.sql
-- 쇼케이스 : news.hada.io/show 수집
--
--   메인 목록(/)이 "읽을 거리"를 모으는 곳이라면 /show 는 사람들이 **직접 만든
--   것을 소개하는** 게시판이다. 목록 행 구조가 같아 열은 geek_news 와 같지만,
--   성격이 달라 테이블을 나눈다. 한 테이블에 섞으면 화면에서 「오늘의 뉴스」와
--   「누가 뭘 만들었나」를 구분할 수 없다.
--
--   PK 는 geek_news 와 같은 규칙 — 목록의 "요약부" 링크(토픽 URL)다.
--     https://news.hada.io/topic?id=32516
--   소개문 없이 올라오는 글이 있어, 그런 행은 data-topic-state-id 로 같은 형태의
--   URL 을 복원하고 summary 를 빈 문자열로 둔다 (그래서 not null default '').
--
--   published_at 은 목록 HTML 의 <time datetime="…+09:00"> 를 그대로 쓴다.

create table if not exists public.showcase_items (
  url            text primary key,

  title          text not null,
  summary        text not null default '',   -- 소개문 없는 글이 있다

  published_at   timestamptz not null,
  external_url   text,            -- 타이틀의 href (만든 것의 실제 주소)
  source_domain  text,            -- span.topicurl 의 "(my.tool)" 에서 괄호 제거
  points         integer not null default 0,
  comment_count  integer not null default 0,
  submitter      text,            -- 만든 사람

  is_hidden      boolean not null default false,

  collected_at   timestamptz not null default now(),
  collected_date date not null default (timezone('Asia/Seoul', now()))::date
);

comment on table  public.showcase_items              is 'news.hada.io/show 수집분 — 직접 만든 것 소개. PK = 요약부 링크(토픽 URL).';
comment on column public.showcase_items.url          is '요약부 a[href] 를 절대 URL 로 정규화한 값. 요약부가 없으면 토픽 id 로 복원. 중복 수집 방지 키.';
comment on column public.showcase_items.summary      is '소개문. 링크만 올린 글은 빈 문자열이다.';
comment on column public.showcase_items.external_url is '타이틀 a[href] — 만든 것의 실제 주소';
comment on column public.showcase_items.submitter    is '만든 사람 (@handle)';
comment on column public.showcase_items.published_at is '<time datetime> 속성값 (KST 오프셋 포함)';

-- ---------------------------------------------------------------------------
-- 인덱스 — geek_news 와 같은 조회 패턴(최신순 목록, 수집일 기준)
-- ---------------------------------------------------------------------------
create index if not exists showcase_items_published_at_idx
  on public.showcase_items (published_at desc)
  where is_hidden = false;

create index if not exists showcase_items_collected_date_idx
  on public.showcase_items (collected_date desc, published_at desc);

-- ---------------------------------------------------------------------------
-- RLS — 0007_rls.sql 의 방침 그대로 "켜고 정책은 두지 않는다".
--   service_role(서버)만 접근하고 anon / authenticated 는 전부 거부된다.
--   따라서 모바일 앱은 이 테이블을 직접 조회할 수 없다 (docs/SHOWCASE_QUERY.md).
-- ---------------------------------------------------------------------------
alter table public.showcase_items enable row level security;

revoke all on public.showcase_items from anon, authenticated;

-- ---------------------------------------------------------------------------
-- sync_runs.kind 에 'showcase' 를 더한다.
--
--   0005_ops.sql 이 create table 안에 인라인 CHECK 로 만든 제약이라 이름이
--   자동 생성됐다. 이름을 넘겨짚지 않고 'geeknews' 를 언급하는 CHECK 를 찾아
--   지운 뒤 다시 만든다 — 여러 번 실행해도 안전하다.
--
--   not valid 인 이유: 0023 이 'github' 을 더한 뒤 이 파일을 다시 돌리면 이미 쌓인
--   github 행 때문에 멈춘다. 기존 행 검사를 건너뛰고, 뒤에 오는 0023 이 넓힌 목록으로
--   검사까지 마친 제약을 다시 만든다.
-- ---------------------------------------------------------------------------
do $$
declare
  c record;
begin
  for c in
    select conname
      from pg_constraint
     where conrelid = 'public.sync_runs'::regclass
       and contype = 'c'
       and pg_get_constraintdef(oid) like '%geeknews%'
  loop
    execute format('alter table public.sync_runs drop constraint %I', c.conname);
  end loop;

  alter table public.sync_runs
    add constraint sync_runs_kind_check
    check (kind in ('geeknews', 'trend', 'showcase')) not valid;
end $$;

comment on column public.sync_runs.kind is 'geeknews | trend | showcase — 수집 파이프라인 종류';

-- ===========================================================================
-- 0015_hada_contents.sql
-- ===========================================================================

-- 0015_hada_contents.sql
-- 긱뉴스 / 쇼케이스 상세 페이지 **본문** 적재
--
--   목록 수집(0003, 0014)은 제목과 요약만 담는다. 앱은 news.hada.io 로 링크를
--   열어 줬는데, 그 페이지에 광고가 섞여 읽기 불편하다는 요구가 있었다.
--   그래서 상세 페이지에서 본문만 긁어 여기에 담고, 앱은 이 값을 보여 준다.
--
--   저장 범위 — 상세 페이지는 `제목 → 작성자 → 본문 → "함께 보면 좋은 글"`
--   순서다. 그 문구 **이전까지**의 본문을 마크다운으로 담는다. 경계가 리터럴
--   문자열이라 DOM 절단으로 정확히 끊을 수 있고, 그래서 LLM 을 쓰지 않는다
--   (요약이 아니라 원문 이관이므로 모델을 태우면 비용과 변형 위험만 는다).
--
--   왜 별도 테이블인가 —
--     1) geek_news / showcase_items 는 목록 조회용으로 계속 얇아야 한다.
--        getGeekNews() 가 select('*') + limit 60 이라, 본문을 그 테이블에 넣으면
--        목록 한 번 그릴 때마다 본문 60건을 통째로 끌어오게 된다.
--     2) 두 소스의 상세 페이지 구조가 같아 추출 코드가 하나다. 저장소도 하나로
--        두고 source 로만 구분하면 백필·재시도 로직이 한 벌로 끝난다.
--
--   PK 는 두 목록 테이블과 같은 값(토픽 URL)이다. 부모가 둘이라 단일 FK 로
--   표현할 수 없어 FK 는 걸지 않는다 — url 생성 규칙이 양쪽에서 동일하므로
--   PK 만으로 조인이 성립한다.
--
--   용량 — 본문 평균 ~1.2천자(한글 UTF-8 3바이트) ≈ 4KB/행, 하루 35건이면
--   연 12,775행 ≈ 원시 50MB. 2KB 를 넘는 text 는 Postgres 가 TOAST 로 자동
--   압축하므로 실제 디스크는 연 20~25MB 수준이다. body_chars 로 이상치를
--   언제든 찾을 수 있고, 최악의 경우도 수집기의 20,000자 상한에 묶인다.

create table if not exists public.hada_contents (
  url            text primary key,   -- geek_news.url / showcase_items.url 과 같은 값

  source         text not null check (source in ('geeknews', 'showcase')),

  body_md        text not null default '',      -- "함께 보면 좋은 글" 이전까지의 본문
  body_chars     integer not null default 0,    -- char_length(body_md) — 이상치 추적용
  truncated      boolean not null default false,-- 상한에 걸려 잘렸는지

  -- 수집 상태.
  --   ok           본문을 얻었다
  --   empty        컨테이너는 찾았는데 본문이 사실상 비어 있다
  --   parse_failed 본문 컨테이너를 못 찾았다 (마크업 변경 의심)
  --   fetch_failed HTTP 실패 / 타임아웃
  -- 실패를 빈 문자열로 뭉개지 않고 상태로 남긴다. 목록 파서의 EmptyListError 와
  -- 같은 이유 — "본문이 원래 없다"와 "셀렉터가 깨졌다"는 구분되어야 한다.
  status         text not null default 'ok'
                 check (status in ('ok', 'empty', 'parse_failed', 'fetch_failed')),

  container      text,     -- 어떤 셀렉터로 뽑았는지. 마크업 드리프트를 조기에 본다.
  attempts       integer not null default 0,   -- 실패 누적 횟수 (상한을 넘으면 포기)
  last_error     text,

  content_hash   text,     -- md5(body_md) — 재수집 시 내용 변경 감지
  fetched_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

comment on table  public.hada_contents            is 'news.hada.io 상세 페이지 본문. PK = 토픽 URL (geek_news / showcase_items 와 동일).';
comment on column public.hada_contents.url        is 'geek_news.url 또는 showcase_items.url 과 같은 값. FK 는 부모가 둘이라 걸지 않는다.';
comment on column public.hada_contents.source     is 'geeknews | showcase — 어느 목록에서 온 항목인지';
comment on column public.hada_contents.body_md    is '"함께 보면 좋은 글" 직전까지의 본문을 마크다운으로. 요약이 아니라 원문 그대로다.';
comment on column public.hada_contents.status     is 'ok | empty | parse_failed | fetch_failed — 실패를 빈 본문으로 뭉개지 않는다';
comment on column public.hada_contents.container  is '본문을 뽑아낸 CSS 셀렉터. 마크업이 바뀌면 여기서 먼저 드러난다.';
comment on column public.hada_contents.attempts   is '실패 누적 횟수. 수집기가 상한을 넘긴 행은 더 시도하지 않는다.';

-- ---------------------------------------------------------------------------
-- 인덱스
--
--   조회는 PK(url) 단건이 대부분이라 별도 인덱스가 필요 없다. 다만 백필이
--   "아직 성공하지 못한 행"을 훑으므로, 그 부분만 부분 인덱스로 덮는다.
--   status = 'ok' 인 행이 절대다수가 될 것이므로 인덱스는 아주 작게 유지된다.
-- ---------------------------------------------------------------------------
create index if not exists hada_contents_retry_idx
  on public.hada_contents (source, attempts)
  where status <> 'ok';

-- ---------------------------------------------------------------------------
-- RLS — 0007_rls.sql / 0014_showcase.sql 방침 그대로 "켜고 정책은 두지 않는다".
--   service_role(서버)만 접근하고 anon / authenticated 는 전부 거부된다.
--   모바일 앱에 본문을 열어 주는 뷰는 화면 설계가 끝난 뒤 따로 추가한다.
-- ---------------------------------------------------------------------------
alter table public.hada_contents enable row level security;

revoke all on public.hada_contents from anon, authenticated;

-- ===========================================================================
-- 0016_mobile_showcase.sql
-- ===========================================================================

-- 0016_mobile_showcase.sql
-- 쇼케이스 목록을 앱에 열어 주는 뷰.
--
-- ---------------------------------------------------------------------------
-- 왜 뷰인가
-- ---------------------------------------------------------------------------
-- 0014_showcase.sql 이 만든 showcase_items 는 표라서 anon 에게 닫혀 있다.
-- 0013_mobile_read_access.sql 의 방침이 「표가 아니라 뷰만 연다」이고, 이 파일은
-- 그 방침을 쇼케이스에 그대로 적용한 것이다 — 노출 범위가 뷰 정의로 고정되고,
-- is_hidden 필터를 뷰 안에 박아 우회할 길을 없앤다.
--
-- 초안은 웹 저장소의 docs/SHOWCASE_QUERY.md 5장에 준비돼 있었다. 거기서 딱
-- 한 곳만 다르다 — **type 컬럼을 더한다.** 앱의 FeedItem.fromJson 이 목록 한 줄을
-- type 으로 갈라 읽으므로, 이 값이 없으면 쇼케이스만 파서를 따로 타야 한다.
--
-- ---------------------------------------------------------------------------
-- mobile_feed 에 union 으로 합치지 않은 이유
-- ---------------------------------------------------------------------------
-- 홈은 mobile_feed 를 **필터 없이** 시간 역순으로 읽는다. 거기에 쇼케이스를 더하면
-- 이미 배포된 앱 빌드의 홈 화면 내용이 그날로 바뀐다 — 앱에 칩이 생기기도 전에
-- 쇼케이스가 뉴스 사이에 섞여 나온다. 뷰를 따로 두면 기존 빌드는 영향을 받지 않고,
-- 새 앱 버전이 긱뉴스 탭의 「쇼케이스」 칩에서만 읽는다.
-- ---------------------------------------------------------------------------

drop view if exists public.mobile_showcase;

create view public.mobile_showcase as
select
    'show'::text                                   as type,
    s.url                                          as key,
    s.title                                        as title,
    s.summary                                      as lede,
    -- mobile_feed 의 meta 규칙과 같은 모양: "my.tool · 12 points · 댓글 3"
    concat_ws(' · ',
      nullif(btrim(coalesce(s.source_domain, '')), ''),
      s.points || ' points',
      '댓글 ' || s.comment_count
    )                                              as meta,
    s.published_at                                 as published_at,
    -- mobile_feed 와 일부러 다른 곳. 긱뉴스는 요약과 댓글이 토픽 페이지에 있어
    -- 그쪽을 열지만, 쇼케이스에서 사람들이 보고 싶은 것은 「만든 것」이다.
    -- 다만 external_url 이 비어 있는 글도 있어 토픽 URL 로 떨어뜨린다.
    coalesce(nullif(btrim(coalesce(s.external_url, '')), ''), s.url) as open_url,
    coalesce(s.source_domain, '')                  as host,
    s.submitter                                    as maker,
    concat_ws(' ', s.title, s.summary)             as search_text
  from public.showcase_items s
  where s.is_hidden = false;   -- ← 뷰 안에 박아 우회할 길을 없앤다

comment on view public.mobile_showcase is
  '모바일 쇼케이스 목록 — 직접 만든 것 소개. key(토픽 URL, 담기 키)와 open_url(만든 것의 주소)이 다르다. anon SELECT 허용.';

-- 0013 과 같이 스키마 단위가 아니라 뷰 하나씩 명시한다.
grant select on public.mobile_showcase to anon;

-- ===========================================================================
-- 0017_mobile_hada_content.sql
-- ===========================================================================

-- 0017_mobile_hada_content.sql
-- 긱뉴스 / 쇼케이스 상세 페이지 **본문**을 앱에 열어 주는 뷰.
--
-- ---------------------------------------------------------------------------
-- 0015_hada_contents.sql 이 남겨 둔 자리
-- ---------------------------------------------------------------------------
-- 0015 는 본문 저장소를 만들면서 RLS 를 켜고 정책은 두지 않았고, 마지막 주석이
-- 이 파일을 예고해 두었다 — "모바일 앱에 본문을 열어 주는 뷰는 화면 설계가 끝난
-- 뒤 따로 추가한다." 화면(긱뉴스 탭의 본문 상세)이 정해졌으므로 여기서 연다.
--
-- 본문을 담기 시작한 이유가 그대로 이 뷰의 이유다 — 앱이 news.hada.io 로 링크를
-- 열어 주면 그 페이지에 광고가 섞여 읽기 불편하다. 본문만 앱 안에서 보여 준다.
--
-- ---------------------------------------------------------------------------
-- 내보내지 않는 것
-- ---------------------------------------------------------------------------
--   status · attempts · last_error · container 는 수집기 운영값이다. 앱은
--   「본문이 있다 / 없다」만 알면 되고, 셀렉터 이름이나 실패 사유가 anon 키로
--   읽히는 앱 바이너리를 통해 나갈 이유가 없다.
--
--   그래서 status <> 'ok' 인 행은 아예 행이 없는 것으로 다룬다. 앱은 행이 없으면
--   지금까지처럼 원문 리더로 떨어진다 — 실패를 화면에서 구분할 필요가 없다.
--
-- ---------------------------------------------------------------------------
-- is_hidden 을 여기서 다시 거는 이유
-- ---------------------------------------------------------------------------
--   hada_contents 에는 is_hidden 이 없다(목록 테이블의 열이다). 그런데 앱은 이
--   뷰에 url 을 직접 넣어 조회하므로, 운영자가 감춘 항목의 URL 을 알고 있으면
--   본문만 따로 읽을 수 있게 된다. 목록에서 감춘 글의 본문이 남는 것은 감춘 게
--   아니다. 0013·0014 의 「필터는 뷰 안에 박는다」 방침대로 부모를 확인한다.
--
--   PK 인덱스 두 개를 타는 exists 라 비용은 사실상 없다.
-- ---------------------------------------------------------------------------

drop view if exists public.mobile_hada_content;

create view public.mobile_hada_content as
select
    c.url        as key,      -- geek_news.url / showcase_items.url 과 같은 값
    c.source     as source,   -- geeknews | showcase
    c.body_md    as body_md,
    c.truncated  as truncated,
    c.fetched_at as fetched_at
  from public.hada_contents c
 where c.status = 'ok'
   and c.body_md <> ''
   and (
     (c.source = 'geeknews' and exists (
        select 1 from public.geek_news g
         where g.url = c.url and g.is_hidden = false))
     or
     (c.source = 'showcase' and exists (
        select 1 from public.showcase_items s
         where s.url = c.url and s.is_hidden = false))
   );

comment on view public.mobile_hada_content is
  '모바일 긱뉴스·쇼케이스 본문. 수집에 성공한 행만, 감추지 않은 항목만 나간다. anon SELECT 허용.';

grant select on public.mobile_hada_content to anon;

-- ===========================================================================
-- 0018_lock_anon_grants.sql
-- ===========================================================================

-- 0018_lock_anon_grants.sql
-- anon 에게 열린 것을 「모바일 뷰 5개의 SELECT」로 다시 좁힌다.
--
-- ---------------------------------------------------------------------------
-- 무엇이 새고 있었나
-- ---------------------------------------------------------------------------
-- 0013 · 0016 · 0017 은 뷰를 만들고 `grant select ... to anon` 한 줄만 적었다.
-- 그런데 Supabase 프로젝트에는 public 스키마의 기본 권한(default privileges)이
-- 깔려 있어서, postgres 가 새로 만드는 표·뷰·시퀀스·함수는 만들어지는 순간
-- anon · authenticated 에게 **전부** 열린다. grant select 는 그 위에 같은 권한을
-- 한 번 더 준 것일 뿐, 나머지를 거둬 가지 않는다.
--
-- 그 결과 실제 DB 에서 anon 이 갖고 있던 것:
--
--   ① 뷰 5개의 INSERT · UPDATE · DELETE · TRUNCATE · REFERENCES · TRIGGER.
--      mobile_showcase · mobile_trend_detail · mobile_hada_content 는 FROM 이 하나인
--      단순 뷰라 Postgres 가 자동으로 쓰기 가능한 뷰로 만든다. 뷰 소유자 postgres 는
--      BYPASSRLS 라 RLS 도 막지 못한다. 즉 앱 바이너리에서 꺼낸 anon 키 하나로
--      PostgREST 를 통해 trend_items · showcase_items · hada_contents 를 고치거나
--      지울 수 있었다.
--
--   ② security definer 함수 9개의 EXECUTE. 그중 mobile_member_json(uuid, uuid) 는
--      member id 만 넘기면 사번 · 이름 · 이메일을 돌려준다. 모바일 로그인 시절
--      (어느 저장소에도 정의가 남아 있지 않다)의 잔재다.
--
--   ③ collector_transfers_id_seq 의 USAGE · SELECT · UPDATE.
--
-- VERIFY.sql ⑫ 가 이 상태를 잡는 항목이다. 뷰를 새로 만든 뒤에는 꼭 돌려 보세요.
--
-- ---------------------------------------------------------------------------
-- 이 파일이 하는 일
-- ---------------------------------------------------------------------------
--   1. public 의 모든 표 · 뷰 · 시퀀스에서 anon · authenticated 권한을 회수한다.
--   2. public 의 모든 함수에서 anon · authenticated 의 EXECUTE 를 회수하고,
--      security definer 함수는 PUBLIC 의 EXECUTE 도 회수한다.
--   3. 모바일 뷰 5개에 SELECT 만 다시 준다 (앱이 하는 일은 이것뿐이다).
--   4. 기본 권한을 고쳐, 앞으로 만드는 객체가 저절로 열리지 않게 한다.
--   5. 결과를 스스로 확인하고, 하나라도 남아 있으면 예외로 전체를 되돌린다.
--
-- 이름을 하나씩 적지 않고 카탈로그를 훑는 이유: 위 ② 의 함수들은 이 저장소의
-- 마이그레이션에 없다. 이름을 적어 revoke 하면 새 프로젝트에서 ALL_MIGRATIONS.sql
-- 을 돌릴 때 「함수가 없다」로 멈춘다. 훑으면 있는 것만 닫는다 — 그리고 나중에
-- 무엇이 새로 생겨도 이 파일을 다시 돌리면 같은 상태로 돌아온다.
--
-- authenticated 도 같이 닫는다. 웹도 앱도 로그인을 하지 않으므로 이 역할로 들어오는
-- 정상 요청이 없다. 열어 둘 이유가 없는 문이다.
--
-- service_role 은 건드리지 않는다. 수집기(GitHub Actions)가 그 키로 표에 쓴다.
-- ---------------------------------------------------------------------------

do $$
declare
  r record;
begin
  -- 1. 표 · 뷰 · 시퀀스. 확장이 소유한 객체는 확장이 관리하므로 건너뛴다.
  for r in
    select c.oid::regclass as obj, c.relkind
      from pg_class c
     where c.relnamespace = 'public'::regnamespace
       and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
       and not exists (
         select 1 from pg_depend d
          where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
  loop
    if r.relkind = 'S' then
      execute format('revoke all on sequence %s from anon, authenticated', r.obj);
    else
      execute format('revoke all on table %s from anon, authenticated', r.obj);
    end if;
  end loop;

  -- 2. 함수. touch_updated_at() 같은 invoker 함수는 PUBLIC 실행 권한이 남아도
  --    호출자 권한으로 돌아 아무것도 열지 못하므로 PUBLIC 은 definer 만 회수한다.
  for r in
    select p.oid::regprocedure as fn, p.prosecdef
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and not exists (
         select 1 from pg_depend d
          where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke execute on function %s from anon, authenticated', r.fn);
    if r.prosecdef then
      execute format('revoke execute on function %s from public', r.fn);
    end if;
  end loop;
end $$;

-- 3. 다시 여는 것은 이 다섯 줄뿐이다. 0013 · 0016 · 0017 의 grant 와 같은 내용이다.
grant usage on schema public to anon;
grant select on public.mobile_feed         to anon;
grant select on public.mobile_trend_detail to anon;
grant select on public.mobile_issue        to anon;
grant select on public.mobile_showcase     to anon;
grant select on public.mobile_hada_content to anon;

--    0023 이 만드는 뷰 셋. 새 프로젝트에서는 아직 없으므로 있을 때만 연다. 이게 없으면
--    「권한이 샜을 때 0018 을 다시 돌린다」(VERIFY.sql ⑫)가 앱의 오늘 · GitHub · 검색을
--    통째로 막는다.
do $$
declare
  v text;
begin
  foreach v in array array['mobile_github_board', 'mobile_github_repo', 'mobile_stream'] loop
    if to_regclass(format('public.%I', v)) is not null then
      execute format('grant select on public.%I to anon', v);
    end if;
  end loop;
end $$;

-- 4. 기본 권한. 앞으로 postgres 가 public 에 만드는 객체는 anon · authenticated 에게
--    아무것도 주지 않는다. 새 뷰를 앱에 열려면 그 마이그레이션에 grant select 를
--    적는 것으로 충분하다 — 지금까지처럼.
alter default privileges for role postgres in schema public
  revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on functions from anon, authenticated;
-- 함수의 PUBLIC 실행 권한은 스키마 단위가 아니라 전역 기본값이라 스키마를 지정해서는
-- 회수되지 않는다. 그래서 이 한 줄은 postgres 가 만드는 모든 스키마의 함수에 걸린다.
-- 클라이언트가 RPC 를 하나도 부르지 않는 구성이라 잃는 것이 없다.
alter default privileges for role postgres
  revoke execute on functions from public;

-- 5. 스스로 확인한다. 예외가 나면 이 파일 전체가 되돌아간다.
do $$
declare
  leaked text;
begin
  select string_agg(format('%s:%s', c.relname, p.priv), ', ' order by c.relname, p.priv)
    into leaked
    from pg_class c
   cross join unnest(array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) as p(priv)
   where c.relnamespace = 'public'::regnamespace
     and c.relkind in ('r', 'p', 'v', 'm', 'f')
     and has_table_privilege('anon', c.oid, p.priv)
     and not (p.priv = 'SELECT' and c.relname in (
       'mobile_feed', 'mobile_trend_detail', 'mobile_issue', 'mobile_showcase', 'mobile_hada_content',
       'mobile_github_board', 'mobile_github_repo', 'mobile_stream'));
  if leaked is not null then
    raise exception 'anon 에게 아직 열려 있는 표·뷰 권한: %', leaked;
  end if;

  select string_agg(p.oid::regprocedure::text, ', ')
    into leaked
    from pg_proc p
   where p.pronamespace = 'public'::regnamespace
     and p.prosecdef
     and has_function_privilege('anon', p.oid, 'EXECUTE');
  if leaked is not null then
    raise exception 'anon 이 아직 실행할 수 있는 security definer 함수: %', leaked;
  end if;
end $$;

-- ===========================================================================
-- 0019_web_read_columns.sql
-- ===========================================================================

-- 0019_web_read_columns.sql
-- 웹도 앱과 같은 뷰를 anon 키로 읽는다. 그러려고 웹 지면에 필요한 열을 뷰 끝에 덧붙인다.
--
-- ---------------------------------------------------------------------------
-- 왜 웹이 뷰를 읽는가
-- ---------------------------------------------------------------------------
-- 지금까지 웹은 service_role 키로 표를 직접 읽었고, 「숨긴 글은 빼고」 · 「공개된
-- 트렌드만」 같은 규칙을 웹 코드(src/lib/data/content.ts)와 뷰 정의가 따로 들고
-- 있었다. 실제로 둘이 달랐다 — 웹은 status = 'review' 인 트렌드도 상세 화면에서
-- 보여 줬고, 오늘 건수에 숨긴 긱뉴스까지 셌다.
--
-- 이제 웹도 0013 · 0016 · 0017 의 뷰를 anon 키로 읽는다. 무엇이 보이는지는 뷰 정의
-- 한 곳이 정하고, 웹 배포에는 service_role 키가 필요 없다 (그 키는 GitHub Actions 의
-- 수집기에만 남는다). 목록 행의 지표 문구(meta) 도 SQL 이 만드는 것 하나만 쓴다 —
-- 웹 쪽 사본(src/lib/trendItem.ts)은 지운다.
--
-- ---------------------------------------------------------------------------
-- 덧붙이는 열
-- ---------------------------------------------------------------------------
--   mobile_feed          collected_date · score · origin_url
--   mobile_showcase      collected_date · score
--   mobile_trend_detail  collected_date · origin_url
--
--   collected_date  수집한 날(KST). 웹 1면이 「그날 들어온 것」을 한 장으로 묶는 기준이다.
--                   published_at 은 긱뉴스에서 원문 게시 시각이라 날짜가 어긋난다.
--   score           같은 날 안에서 앞에 세울 순서. 긱뉴스 · 쇼케이스 · HN 은 points,
--                   GitHub 은 기간 별(stars_in_period, 없으면 stars). arXiv 는 지표가 없어 null.
--                   meta 는 사람이 읽는 문구라 정렬에 쓸 수 없다.
--   origin_url      「원문」 링크. 긱뉴스는 external_url(소개한 글), HN 은 스레드가 가리키는
--                   주소(metrics.hn_external_url). open_url 은 그대로 토론 페이지를 가리킨다.
--                   쇼케이스는 open_url 이 이미 「만든 것」의 주소라 따로 두지 않는다.
--
-- 하나 더 — mobile_feed 의 meta 계산이 metrics 의 숫자를 ::bigint 로 바로 바꾸던 것을
-- numeric 을 거치게 고친다. 소수 하나에 뷰 전체가 죽던 문제다 (아래 lateral 주석).
--
-- **열은 끝에만 붙인다.** create or replace view 는 기존 열의 이름 · 순서 · 타입을
-- 바꿀 수 없고, 앱은 열 이름을 골라 읽으므로(select=type,key,…) 끝에 붙은 열은 보지도
-- 않는다. 이미 배포된 앱 빌드는 아무 영향이 없다.
--
-- drop 하지 않고 create or replace 로 바꾸는 이유: 뷰를 지우는 순간 grant 가 같이
-- 사라지고, 다시 만들기 전까지 앱 요청이 실패한다. replace 는 한 번에 바뀌고
-- 0018 이 정리한 권한(anon 에게 SELECT 만)을 그대로 둔다.
-- ---------------------------------------------------------------------------

create or replace view public.mobile_feed as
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
      '댓글 ' || g.comment_count
    )                                              as meta,
    g.published_at                                 as published_at,
    g.url                                          as open_url,
    coalesce(g.source_domain, '')                  as host,
    null::text                                     as public_id,
    null::text                                     as source_variant,
    concat_ws(' ', g.title, g.summary)             as search_text,
    -- ↓ 0019
    g.collected_date                               as collected_date,
    g.points::bigint                               as score,
    nullif(btrim(coalesce(g.external_url, '')), '') as origin_url
  from public.geek_news g
  where g.is_hidden = false

union all

select
    'trend'::text,
    t.source_url,
    t.source,
    case
      when t.source <> 'github' then null
      else coalesce(
        nullif(btrim(coalesce(t.raw_title, '')), ''),
        nullif(regexp_replace(t.source_url, '^https?://github\.com/|/+$', '', 'g'), t.source_url)
      )
    end,
    t.title,
    coalesce(t.deck, ''),
    concat_ws(' · ', m.metric, nullif(btrim(coalesce(m.language, '')), '')),
    t.collected_at,
    t.source_url,
    coalesce(substring(t.source_url from '^https?://([^/?#]+)'), ''),
    t.public_id,
    t.source_variant,
    concat_ws(' ', t.title, t.deck, t.raw_title, array_to_string(t.tags, ' ')),
    -- ↓ 0019
    t.collected_date,
    m.score,
    m.origin_url
  from public.trend_items t
  -- metric 은 0013 과 같은 문구를 만든다. 다른 곳은 숫자 변환 하나다 — 0013 은
  -- (값)::bigint 로 바로 바꿔서, 별 수에 55.0 같은 소수가 한 행만 들어와도
  -- 「invalid input syntax for type bigint」로 이 뷰 전체가 죽었다(앱 홈이 빈다).
  -- numeric 을 거치면 정수 데이터에서는 결과가 같고, 소수가 와도 반올림해 살아남는다.
  cross join lateral (
    select
      t.metrics ->> 'language' as language,
      case t.source
        when 'github' then
          case
            when coalesce(
                   case when jsonb_typeof(t.metrics -> 'stars_in_period') = 'number'
                        then nullif(round((t.metrics ->> 'stars_in_period')::numeric)::bigint, 0) end,
                   case when jsonb_typeof(t.metrics -> 'stars') = 'number'
                        then nullif(round((t.metrics ->> 'stars')::numeric)::bigint, 0) end
                 ) is null then null
            else '★ '
              || btrim(to_char(
                   coalesce(
                     case when jsonb_typeof(t.metrics -> 'stars_in_period') = 'number'
                          then nullif(round((t.metrics ->> 'stars_in_period')::numeric)::bigint, 0) end,
                     case when jsonb_typeof(t.metrics -> 'stars') = 'number'
                          then nullif(round((t.metrics ->> 'stars')::numeric)::bigint, 0) end
                   ), 'FM999,999,999,999'))
              || ' '
              || case t.source_variant
                   when 'weekly'  then 'this week'
                   when 'monthly' then 'this month'
                   else 'today'
                 end
          end
        when 'hn' then
          case when jsonb_typeof(t.metrics -> 'comments') = 'number'
                 and nullif(round((t.metrics ->> 'comments')::numeric)::bigint, 0) is not null
               then (t.metrics ->> 'comments') || ' comments' end
        when 'arxiv' then
          case when nullif(btrim(coalesce(t.metrics ->> 'arxiv_id', '')), '') is not null
               then 'arXiv:' || btrim(t.metrics ->> 'arxiv_id') end
        when 'geeknews' then
          case when jsonb_typeof(t.metrics -> 'points') = 'number'
                 and nullif(round((t.metrics ->> 'points')::numeric)::bigint, 0) is not null
               then (t.metrics ->> 'points') || ' points' end
      end as metric,
      -- 숫자가 아니면 null. 소수가 들어와도 죽지 않게 numeric 을 거친다.
      case t.source
        when 'github' then coalesce(
          case when jsonb_typeof(t.metrics -> 'stars_in_period') = 'number'
               then round((t.metrics ->> 'stars_in_period')::numeric)::bigint end,
          case when jsonb_typeof(t.metrics -> 'stars') = 'number'
               then round((t.metrics ->> 'stars')::numeric)::bigint end)
        when 'hn' then
          case when jsonb_typeof(t.metrics -> 'points') = 'number'
               then round((t.metrics ->> 'points')::numeric)::bigint end
        when 'geeknews' then
          case when jsonb_typeof(t.metrics -> 'points') = 'number'
               then round((t.metrics ->> 'points')::numeric)::bigint end
      end as score,
      case when t.source = 'hn'
           then nullif(btrim(coalesce(t.metrics ->> 'hn_external_url', '')), '')
      end as origin_url
  ) m
  where t.status = 'published';

comment on view public.mobile_feed is
  '앱 · 웹 목록용. geek_news + trend_items 를 FeedItem 모양으로 정규화한 union. anon SELECT 허용.';

-- ---------------------------------------------------------------------------

create or replace view public.mobile_showcase as
select
    'show'::text                                   as type,
    s.url                                          as key,
    s.title                                        as title,
    s.summary                                      as lede,
    concat_ws(' · ',
      nullif(btrim(coalesce(s.source_domain, '')), ''),
      s.points || ' points',
      '댓글 ' || s.comment_count
    )                                              as meta,
    s.published_at                                 as published_at,
    coalesce(nullif(btrim(coalesce(s.external_url, '')), ''), s.url) as open_url,
    coalesce(s.source_domain, '')                  as host,
    s.submitter                                    as maker,
    concat_ws(' ', s.title, s.summary)             as search_text,
    -- ↓ 0019
    s.collected_date                               as collected_date,
    s.points::bigint                               as score
  from public.showcase_items s
  where s.is_hidden = false;

comment on view public.mobile_showcase is
  '앱 · 웹 쇼케이스 목록 — 직접 만든 것 소개. key(토픽 URL)와 open_url(만든 것의 주소)이 다르다. anon SELECT 허용.';

-- ---------------------------------------------------------------------------

create or replace view public.mobile_trend_detail as
select
    t.source_url                                   as key,
    t.source                                       as source,
    t.public_id                                    as public_id,
    case
      when t.source <> 'github' then null
      else coalesce(
        nullif(btrim(coalesce(t.raw_title, '')), ''),
        nullif(regexp_replace(t.source_url, '^https?://github\.com/|/+$', '', 'g'), t.source_url)
      )
    end                                            as repo,
    t.source_variant                               as source_variant,
    t.title                                        as title,
    coalesce(t.deck, '')                           as deck,
    coalesce(t.raw_title, '')                      as raw_title,
    coalesce(substring(t.source_url from '^https?://([^/?#]+)'), '') as host,
    t.collected_at                                 as collected_at,
    t.llm_model                                    as llm_model,
    t.body                                         as body,
    t.tags                                         as tags,
    -- ↓ 0019
    t.collected_date                               as collected_date,
    case when t.source = 'hn'
         then nullif(btrim(coalesce(t.metrics ->> 'hn_external_url', '')), '')
    end                                            as origin_url
  from public.trend_items t
  where t.status = 'published';

comment on view public.mobile_trend_detail is
  '앱 · 웹 트렌드 상세. trend_items.body 를 그대로 내보낸다. anon SELECT 허용.';

-- ---------------------------------------------------------------------------
-- 권한은 replace 로 그대로 남는다. 그래도 확인한다 — 0018 과 같은 기준이다.
-- ---------------------------------------------------------------------------
do $$
declare
  v text;
begin
  foreach v in array array['mobile_feed', 'mobile_showcase', 'mobile_trend_detail'] loop
    if not has_table_privilege('anon', format('public.%I', v), 'SELECT') then
      raise exception 'anon 이 % 를 읽을 수 없습니다', v;
    end if;
    if has_table_privilege('anon', format('public.%I', v), 'INSERT')
       or has_table_privilege('anon', format('public.%I', v), 'UPDATE')
       or has_table_privilege('anon', format('public.%I', v), 'DELETE') then
      raise exception 'anon 이 % 에 쓸 수 있습니다 — 0018 을 다시 실행하세요', v;
    end if;
  end loop;
end $$;

-- ===========================================================================
-- 0020_graveyard.sql
-- ===========================================================================

-- 0020_graveyard.sql
-- 웹 · 앱 · 수집기 어느 쪽도 쓰지 않는 표와 함수를 graveyard 스키마로 옮긴다.
--
-- ---------------------------------------------------------------------------
-- 무엇을 옮기나
-- ---------------------------------------------------------------------------
-- 2단계에서 웹의 로그인 · 관리자 · 기사 · 댓글 · 모임 · 업로드를 걷어 냈고, 앱은 그보다
-- 먼저 로그인을 지웠다. 그 뒤로 아래를 읽거나 쓰는 코드가 어디에도 없다
-- (LIVE_ONLY.md 의 A · C).
--
--   표 (이 저장소)   members · articles · article_sources · comments · meetings ·
--                    meeting_attendees · rotations · scraps · attachments ·
--                    member_google_identities · member_refresh_tokens ·
--                    member_apple_identities
--   표 (운영에만)    allowed_social_identities · member_auth_accounts
--   함수 (운영에만)  current_member_id() · is_active_member() · mobile_resolve_member() ·
--                    mobile_match_member(uuid) · mobile_member_json(uuid, uuid) ·
--                    mobile_link_member_by_emp_no(text) · mobile_link_member_by_sign_key(text) ·
--                    mobile_clear_scraps() · mobile_delete_account()
--
-- 남기는 것: geek_news · showcase_items · trend_items · hada_contents · app_settings ·
-- sync_runs · 모바일 뷰 5개 · touch_updated_at()(app_settings 트리거가 쓴다) ·
-- collector_*(LIVE_ONLY.md B — 다시 검토하기로 했다).
--
-- ---------------------------------------------------------------------------
-- 왜 지우지 않고 옮기나
-- ---------------------------------------------------------------------------
-- 운영 카탈로그에서 확인한 바로는 남는 객체 중 이것들에 기대는 것이 없다 — 뷰 의존 0,
-- 정책 0, 다른 함수 본문의 참조 0, 바깥으로 나가는 FK 는 member_auth_accounts →
-- auth.users 하나뿐이다. 그래도 그 확인이 틀렸다면 drop 은 되돌릴 수 없고, 옮긴 것은
-- `alter table graveyard.x set schema public` 한 줄로 되돌릴 수 있다. 그래서 한동안
-- 여기 두고 지켜본 뒤 다음 마이그레이션에서 `drop schema graveyard cascade` 한다.
--
-- 옮겨도 행 · 인덱스 · 제약 · 트리거 · 소유 시퀀스(article_sources_id_seq)는 표를
-- 따라간다. graveyard 는 PostgREST 가 노출하는 스키마가 아니고, anon · authenticated
-- 에게 USAGE 도 주지 않는다.
--
-- ---------------------------------------------------------------------------
-- 여러 번 돌려도 되게
-- ---------------------------------------------------------------------------
-- 운영에만 있는 객체는 새 프로젝트에 없으므로 있는 것만 옮긴다. ALL_MIGRATIONS.sql 을
-- 다시 돌려 0002 등이 public 에 빈 표를 새로 만든 경우에는 graveyard 에 이미 같은
-- 이름이 있어 옮기지 않고 NOTICE 만 낸다 — 그 빈 표는 0018 이 닫아 두어 anon 에게
-- 보이지 않는다.
-- ---------------------------------------------------------------------------

create schema if not exists graveyard;
comment on schema graveyard is
  '안 쓰는 표 · 함수를 지우기 전에 잠시 두는 곳 (0020). anon · authenticated 는 접근하지 못한다.';
revoke all on schema graveyard from public, anon, authenticated;

do $$
declare
  moving text[] := array[
    'members', 'articles', 'article_sources', 'comments', 'meetings',
    'meeting_attendees', 'rotations', 'scraps', 'attachments',
    'member_google_identities', 'member_refresh_tokens', 'member_apple_identities',
    'allowed_social_identities', 'member_auth_accounts'];
  moving_fn text[] := array[
    'current_member_id', 'is_active_member', 'mobile_resolve_member',
    'mobile_match_member', 'mobile_member_json', 'mobile_link_member_by_emp_no',
    'mobile_link_member_by_sign_key', 'mobile_clear_scraps', 'mobile_delete_account'];
  blocker text;
  t text;
  f record;
begin
  -- 옮기기 전에 확인한다. 남는 뷰 · 표(FK) · 정책 · 함수가 옮길 표에 기대고 있으면 아무것도
  -- 옮기지 않고 멈춘다. 뷰는 OID 로 표를 가리켜 옮겨도 계속 돌지만, 그러면 graveyard 를
  -- 지울 때 cascade 로 함께 사라진다 — 그 전에 여기서 알아야 한다.
  select string_agg(distinct format('%s → %s', d.classid::regclass, c.relname), ', ')
    into blocker
    from pg_depend d
    join pg_class c on c.oid = d.refobjid
   where c.relnamespace = 'public'::regnamespace
     and c.relname = any (moving)
     and d.deptype = 'n'
     and case d.classid
           when 'pg_rewrite'::regclass then not exists (
             select 1 from pg_rewrite r join pg_class v on v.oid = r.ev_class
              where r.oid = d.objid
                and v.relnamespace = 'public'::regnamespace and v.relname = any (moving))
           when 'pg_constraint'::regclass then not exists (
             select 1 from pg_constraint k join pg_class s on s.oid = k.conrelid
              where k.oid = d.objid
                and s.relnamespace = 'public'::regnamespace and s.relname = any (moving))
           when 'pg_policy'::regclass then not exists (
             select 1 from pg_policy pol join pg_class s on s.oid = pol.polrelid
              where pol.oid = d.objid
                and s.relnamespace = 'public'::regnamespace and s.relname = any (moving))
           when 'pg_proc'::regclass then not exists (
             select 1 from pg_proc p
              where p.oid = d.objid
                and p.pronamespace = 'public'::regnamespace and p.proname = any (moving_fn))
           else false
         end;
  if blocker is not null then
    raise exception '옮길 표에 기대는 객체가 남아 있다: %', blocker;
  end if;

  foreach t in array moving loop
    if to_regclass(format('public.%I', t)) is null then
      continue;
    elsif to_regclass(format('graveyard.%I', t)) is not null then
      raise notice 'graveyard.% 가 이미 있어 public.% 는 그대로 둔다', t, t;
    else
      execute format('alter table public.%I set schema graveyard', t);
    end if;
  end loop;

  for f in
    select p.oid::regprocedure as fn, p.proname
      from pg_proc p
     where p.pronamespace = 'public'::regnamespace
       and p.proname = any (moving_fn)
  loop
    if exists (select 1 from pg_proc g
                where g.pronamespace = 'graveyard'::regnamespace and g.proname = f.proname) then
      raise notice 'graveyard.% 가 이미 있어 % 는 그대로 둔다', f.proname, f.fn;
    else
      execute format('alter function %s set schema graveyard', f.fn);
    end if;
  end loop;
end $$;

-- 권한은 객체를 따라 옮겨 온다. 0018 이 이미 닫았지만 스키마 단위로 한 번 더 닫는다.
revoke all on all tables    in schema graveyard from public, anon, authenticated;
revoke all on all sequences in schema graveyard from public, anon, authenticated;
revoke all on all functions in schema graveyard from public, anon, authenticated;

-- PostgREST 가 바뀐 스키마를 바로 반영하게 한다 (Supabase 는 DDL 을 감지해 스스로도 한다).
notify pgrst, 'reload schema';

-- 스스로 확인한다. SQL Editor · apply_migration 은 파일 하나를 한 트랜잭션으로 돌리므로
-- 예외가 나면 위에서 옮긴 것까지 전부 되돌아간다 (psql 로 돌린다면 --single-transaction).
do $$
declare
  left_over text;
  missing   text;
begin
  -- 1. 앱 · 웹이 읽는 다섯 뷰는 그대로 anon 이 읽을 수 있어야 한다.
  select string_agg(v, ', ')
    into missing
    from unnest(array['mobile_feed', 'mobile_trend_detail', 'mobile_issue',
                      'mobile_showcase', 'mobile_hada_content']) as v
   where to_regclass(format('public.%I', v)) is null
      or not has_table_privilege('anon', format('public.%I', v), 'SELECT');
  if missing is not null then
    raise exception 'anon 이 읽지 못하게 된 뷰: %', missing;
  end if;

  -- 2. graveyard 에는 anon · authenticated 가 들어오지 못한다.
  if has_schema_privilege('anon', 'graveyard', 'USAGE')
     or has_schema_privilege('authenticated', 'graveyard', 'USAGE') then
    raise exception 'graveyard 스키마에 anon · authenticated 의 USAGE 가 남아 있다';
  end if;

  -- 3. 옮긴 표가 남는 객체에 기대지 않는가 — 남는 뷰가 graveyard 표를 읽으면 안 된다.
  select string_agg(distinct v.oid::regclass::text, ', ')
    into left_over
    from pg_depend d
    join pg_rewrite r on r.oid = d.objid and d.classid = 'pg_rewrite'::regclass
    join pg_class v   on v.oid = r.ev_class
    join pg_class t   on t.oid = d.refobjid
   where t.relnamespace = 'graveyard'::regnamespace
     and v.relnamespace <> 'graveyard'::regnamespace;
  if left_over is not null then
    raise exception 'graveyard 의 표를 읽는 뷰가 남아 있다: %', left_over;
  end if;
end $$;

-- ===========================================================================
-- 0021_app_settings_trim.sql
-- ===========================================================================

-- 0021_app_settings_trim.sql
-- app_settings 에서 issue_no 하나만 남긴다.
--
-- 예전 0008 이 심은 다섯 값 중 지금 읽히는 것은 issue_no 뿐이다 — mobile_issue 뷰(0013)가
-- 발행 호수를 계산할 때 쓴다. 나머지 넷(publisher · publish_hour_label · security_notice ·
-- show_en_subtitles)은 2단계에서 걷어 낸 웹 화면(지면 머리 · 푸터)이 읽던 값이라 읽는
-- 곳이 없다.
--
-- 지금의 0008 은 issue_no 만 심으므로 새 프로젝트에서는 지울 것이 없다. 예전 0008 로
-- 만든 DB(운영 포함)에서만 실제로 행이 지워진다.
--
-- trend_sources 는 0024 가 심는 HN/arXiv 수집 스위치다. 이 파일을 다시 돌려도 켜 둔 값이
-- 지워지지 않게 함께 남긴다.

delete from public.app_settings where key not in ('issue_no', 'trend_sources');

do $$
begin
  if not exists (select 1 from public.app_settings where key = 'issue_no') then
    raise exception 'app_settings.issue_no 가 없다 — mobile_issue 가 발행 호수를 계산하지 못한다';
  end if;
end $$;

-- ===========================================================================
-- 0022_sync_dispatch.sql
-- ===========================================================================

-- 0022_sync_dispatch.sql
-- 수집 워크플로를 pg_cron 이 정해진 시각에 직접 깨운다 (07:00 · 11:30 KST).
--
-- ---------------------------------------------------------------------------
-- 왜 GitHub Actions 의 schedule 을 쓰지 않나
-- ---------------------------------------------------------------------------
-- schedule 은 GitHub 의 큐 사정에 따라 밀린다. 2026-09-25 ~ 10-04 실측으로
-- 22:00 UTC(07:00 KST) 예약이 00:24 ~ 01:57 UTC(09:24 ~ 10:57 KST)에 시작했다 —
-- 2.5 ~ 4 시간 지연. 정각을 피한 :10 · :20 예약도 똑같이 늦었다.
--
-- workflow_dispatch(API 호출)는 그 큐를 타지 않고 바로 돈다. 그래서 시계는
-- 여기(pg_cron)에 두고, GitHub 에는 "지금 돌려라" 만 보낸다. GitHub schedule 은
-- 백업으로 sync-watchdog.yml 한 곳에만 남는다.
--
-- ---------------------------------------------------------------------------
-- 이 파일이 하는 일
-- ---------------------------------------------------------------------------
--   1. pg_cron · pg_net 확장을 켠다.
--   2. ops 스키마에 dispatch_sync_workflow(workflow) 를 만든다. Vault 의 토큰으로
--      GitHub 의 workflow_dispatch API 를 부른다. API 에 노출되지 않는 스키마이고
--      anon · authenticated 는 들어오지 못한다.
--   3. cron 잡 6개를 등록한다 (아래 표). 이름이 같으면 덮어쓰므로 다시 돌려도 된다.
--   4. 결과를 스스로 확인한다.
--
-- ---------------------------------------------------------------------------
-- 토큰은 이 파일에 없다
-- ---------------------------------------------------------------------------
-- 운영자가 SQL Editor 에서 한 번 넣는다 (docs/GITHUB_ACTIONS_SETUP.md 4절).
--
--   select vault.create_secret('<GitHub PAT>', 'github_dispatch_token');
--   select vault.create_secret('swpark3179/ai-news-letter', 'github_dispatch_repo');
--
-- PAT 는 fine-grained · 이 저장소 하나 · Actions: Read and write.
-- 둘 중 하나라도 없으면 함수는 경고만 남기고 아무것도 보내지 않는다 — 새 프로젝트나
-- 포크에서 ALL_MIGRATIONS.sql 을 돌려도 남의 저장소를 깨우지 않는다.
--
-- ---------------------------------------------------------------------------
-- 실패는 어디서 보이나
-- ---------------------------------------------------------------------------
-- net.http_post 는 요청을 큐에 넣고 바로 돌아온다. 그래서 cron.job_run_details 는
-- GitHub 이 401 · 404 · 422 를 돌려줘도 succeeded 로 남는다. 실제 응답은
-- net._http_response 에 6시간 동안 남는다 — 정상은 204. VERIFY.sql ㉒~㉕.
-- ---------------------------------------------------------------------------

create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

create schema if not exists ops;
comment on schema ops is
  '운영 잡(pg_cron)이 부르는 함수 (0022). PostgREST 가 노출하지 않고 anon · authenticated 는 접근하지 못한다.';
revoke all on schema ops from public, anon, authenticated;

-- security invoker: cron 은 잡을 등록한 postgres 권한으로 돈다. postgres 는 이미
-- vault · net 에 닿으므로 definer 로 권한을 빌려 올 이유가 없다.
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
  -- 이 세 개만 깨운다. 이름을 받는 함수가 아무 워크플로나 돌리게 두지 않는다.
  if workflow is null
     or workflow not in ('sync-geeknews.yml', 'sync-trend-openai.yml', 'sync-hada-show.yml') then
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
  -- inputs 는 보내지 않는다 — 워크플로 파일의 기본값(limit=30 등)이 쓰인다.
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
  '수집 워크플로 하나를 workflow_dispatch 로 깨운다 (0022). 반환값은 net._http_response 의 id.';

revoke all on function ops.dispatch_sync_workflow(text) from public, anon, authenticated;

-- pg_net 을 켜면 Supabase 가 anon · authenticated 에게 net.http_* 실행 권한을 준다.
-- net 은 PostgREST 가 노출하는 스키마가 아니라 밖에서 부를 길은 없지만, 0018 의
-- 원칙(anon 에게는 모바일 뷰 5개의 SELECT 뿐)에 맞춰 거둔다. 소유자가 supabase_admin
-- 이라 거두지 못하면 Postgres 가 WARNING 만 내고 넘어간다 — 아래 확인도 경고로 둔다.
revoke usage on schema net from anon, authenticated;
revoke execute on all functions in schema net from anon, authenticated;

-- ---------------------------------------------------------------------------
-- 잡 등록. 시각은 UTC 다 (pg_cron 기본값). KST 는 서머타임이 없어 고정 9시간 차다.
--
--   잡 이름                  KST     UTC cron       워크플로
--   sync-geeknews-0700       07:00   0 22 * * *     sync-geeknews.yml
--   sync-trend-0710          07:10   10 22 * * *    sync-trend-openai.yml
--   sync-showcase-0720       07:20   20 22 * * *    sync-hada-show.yml
--   sync-geeknews-1130       11:30   30 2 * * *     sync-geeknews.yml
--   sync-trend-1140          11:40   40 2 * * *     sync-trend-openai.yml
--   sync-showcase-1150       11:50   50 2 * * *     sync-hada-show.yml
--
-- 10분 간격을 지키는 이유: 긱뉴스와 쇼케이스는 둘 다 news.hada.io 를 긁는다.
-- 같은 분에 돌면 403 을 맞을 수 있다. 트렌드는 그 사이에 둔다.
--
-- 점심 회차는 12시 전에 끝나도록 11:30 에 시작한다. arXiv 는 00:00 UTC(09:00 KST)에
-- 새 논문을 내므로 그날 논문은 이 회차가 가져온다.
-- ---------------------------------------------------------------------------
do $$
declare
  j record;
begin
  for j in
    select *
      from (values
        ('sync-geeknews-0700', '0 22 * * *',  'sync-geeknews.yml'),
        ('sync-trend-0710',    '10 22 * * *', 'sync-trend-openai.yml'),
        ('sync-showcase-0720', '20 22 * * *', 'sync-hada-show.yml'),
        ('sync-geeknews-1130', '30 2 * * *',  'sync-geeknews.yml'),
        ('sync-trend-1140',    '40 2 * * *',  'sync-trend-openai.yml'),
        ('sync-showcase-1150', '50 2 * * *',  'sync-hada-show.yml')
      ) as t(name, schedule, workflow)
  loop
    perform cron.schedule(
      j.name,
      j.schedule,
      format('select ops.dispatch_sync_workflow(%L)', j.workflow));
  end loop;
end $$;

-- 스스로 확인한다. SQL Editor · apply_migration 은 파일 하나를 한 트랜잭션으로 돌리므로
-- 예외가 나면 위의 것까지 전부 되돌아간다. Vault 비밀값은 여기서 요구하지 않는다 —
-- 토큰을 넣기 전에 이 파일부터 돌려도 되게.
do $$
declare
  missing text;
  -- 시그니처가 버전마다 다를 수 있어 to_regprocedure 로 찾는다. 못 찾으면 null —
  -- 문자열을 바로 has_function_privilege 에 넘기면 그 자리에서 예외가 난다.
  http_post regprocedure := to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)');
begin
  -- 1. 잡 6개가 기대한 시각 · 명령으로 켜져 있다.
  select string_agg(e.name, ', ')
    into missing
    from (values
      ('sync-geeknews-0700', '0 22 * * *',  'sync-geeknews.yml'),
      ('sync-trend-0710',    '10 22 * * *', 'sync-trend-openai.yml'),
      ('sync-showcase-0720', '20 22 * * *', 'sync-hada-show.yml'),
      ('sync-geeknews-1130', '30 2 * * *',  'sync-geeknews.yml'),
      ('sync-trend-1140',    '40 2 * * *',  'sync-trend-openai.yml'),
      ('sync-showcase-1150', '50 2 * * *',  'sync-hada-show.yml')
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

  -- 2. 함수가 있고, anon · authenticated 는 부르지 못한다.
  if to_regprocedure('ops.dispatch_sync_workflow(text)') is null then
    raise exception 'ops.dispatch_sync_workflow(text) 가 없다';
  end if;
  if has_schema_privilege('anon', 'ops', 'USAGE')
     or has_schema_privilege('authenticated', 'ops', 'USAGE')
     or has_function_privilege('anon', 'ops.dispatch_sync_workflow(text)', 'EXECUTE')
     or has_function_privilege('authenticated', 'ops.dispatch_sync_workflow(text)', 'EXECUTE') then
    raise exception 'ops 스키마나 dispatch_sync_workflow 에 anon · authenticated 권한이 남아 있다';
  end if;

  -- 3. net.http_post 권한은 경고만 한다 (위 revoke 주석).
  if http_post is null then
    raise warning 'net.http_post(text,jsonb,jsonb,jsonb,integer) 를 찾지 못했다 — pg_net 버전을 확인하세요';
  -- 함수 EXECUTE 는 PUBLIC 에서 물려받기도 하므로 스키마 USAGE 와 함께 봐야 실제로
  -- 부를 수 있는지가 나온다.
  elsif has_schema_privilege('anon', 'net', 'USAGE')
        and has_function_privilege('anon', http_post, 'EXECUTE') then
    raise warning 'anon 이 아직 net.http_post 를 실행할 수 있다 — net 은 노출 스키마가 아니라 밖에서 부를 길은 없다';
  end if;
end $$;

-- ===========================================================================
-- 0023_github_board.sql
-- ===========================================================================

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

-- ===========================================================================
-- 0024_github_dispatch.sql
-- ===========================================================================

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

-- ===========================================================================
-- 0025_remove_trend_dispatch.sql
-- ===========================================================================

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

