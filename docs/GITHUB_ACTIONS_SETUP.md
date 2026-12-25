# GitHub Actions 설정 가이드

수집 워크플로 4개, 한글 정리 1개, 백업 1개, 진단 1개를 실제로 돌리기 위한 절차입니다.

| 워크플로 | 트리거 | LLM | 하는 일 |
|---|---|---|---|
| `sync-geeknews.yml` | 매일 07:00 · 11:30 KST (pg_cron) + 수동 | **없음** | news.hada.io 제목·요약 + **상세 본문** 수집 |
| `sync-github.yml` | 매일 07:10 · 11:40 KST (pg_cron) + 수동 | **없음** | GitHub Trending 순위 + 저장소 설명 · README |
| `sync-hada-show.yml` | 매일 07:20 · 11:50 KST (pg_cron) + 수동 | **없음** | news.hada.io/show — 직접 만든 것 소개 + 본문 |
| `digest-github.yml` | 매일 07:40 KST (pg_cron) + 수동 | Gemini (수동은 OpenAI 도 가능) | 모아 둔 저장소를 한국어 글로 정리. **키가 없으면 아무것도 하지 않고 초록으로 끝남** |
| `sync-trend-openai.yml` | **멈춤** — 스위치를 켜야 돎 (4절) | OpenAI | HN·arXiv → 한국어 기사 |
| `sync-watchdog.yml` | GitHub schedule 하루 2회 + 수동 | **없음** | 회차가 빠졌으면 수집 워크플로를 대신 깨우는 백업 |
| `probe-hada-topic.yml` | **수동만** | **없음** | 상세 페이지 한 장의 본문 추출을 진단 (DB·시크릿 불필요) |

**정시 실행은 GitHub 이 아니라 Supabase 가 시계를 쥡니다.** pg_cron 이 정해진 시각에
GitHub API 로 `workflow_dispatch` 를 보내고, 수집 · 정리 워크플로에는 `schedule` 이
없습니다. 이유와 켜는 법은 [4절](#4-정시-실행-켜기-supabase-pg_cron).

**매일 도는 수집은 AI 를 쓰지 않습니다.** 그래서 LLM 키가 하나도 없어도 긱뉴스 · GitHub ·
쇼케이스가 채워지고 비용도 들지 않습니다. AI 는 GitHub 저장소에 한국어 글을 덧붙이는 데만
쓰고, 그 글이 없으면 앱과 웹은 원문(설명 · README)을 보여 줍니다. 덧붙이는 길은 둘입니다.

- **Gemini 무료 티어** — `GEMINI_API_KEY` 를 등록하면 다음 날부터 매일 10건씩 저절로 정리합니다 (2절).
- **Claude Code 스킬** `/github-digest` — 부를 때만 정리합니다 (6절).

둘이 겹쳐도 먼저 저장한 글이 남습니다. 못 쓴 것은 대기 목록에 남아 다음에 이어집니다.

긱뉴스·쇼케이스는 목록을 적재한 뒤 상세 페이지를 열어 본문을 `hada_contents` 에
담습니다. 경계("함께 보면 좋은 글")가 리터럴 문자열이라 LLM 을 쓰지 않으므로
API 키가 추가로 필요하지 않습니다. 한 실행에서 받는 건수는
`HADA_CONTENT_MAX_PER_RUN`(기본 40)이 정하고, 요청 간 1.5초를 둡니다 —
그래서 두 워크플로의 `timeout-minutes` 를 20분으로 잡았습니다.

GitHub 은 하루 순위표(daily · weekly · monthly)를 통째로 저장하고, README 는 한 실행에서
`GITHUB_README_MAX_PER_RUN`(기본 40)건까지 받습니다. 같은 날 두 번째 실행은 그날 순위표를
갈아 끼웁니다. 실행마다 GitHub 이 발급하는 토큰을 쓰므로 등록할 키가 없습니다.

회차마다 긱뉴스가 먼저(07:00 · 11:30) 돌고 GitHub(+10분) · 쇼케이스(+20분)가 나중에
도는 이유는 러너와 DB 접근이 겹치지 않게 하려는 것입니다. 특히 긱뉴스와 쇼케이스는 **같은
사이트**(news.hada.io)를 긁으므로, 같은 분에 두 잡이 동시에 요청하면 403 위험이
커집니다. 한글 정리(07:40)는 GitHub 수집이 README 를 받은 뒤로 두었습니다.

쇼케이스는 긱뉴스와 Secrets 를 그대로 공유합니다 — **추가로 등록할 것이 없습니다.**
데이터를 읽는 방법은 [SHOWCASE_QUERY.md](SHOWCASE_QUERY.md) 를 보세요.

---

## 1. 리포지터리 만들기 및 푸시

새로 세우는 경우에만 필요합니다.

```bash
gh repo create ai-news-letter --source=. --remote=origin   # --public 또는 --private
git push -u origin main
```

> `.env.local` 은 `.gitignore` 에 있어 커밋되지 않습니다.
> `.env.local.example` 만 올라갑니다. 저장소에는 키도 개인 정보도 들어가지 않습니다.

---

## 2. Secrets 등록

리포 → Settings → Secrets and variables → Actions → **New repository secret**

| 이름 | 필수 | 값 |
|---|:---:|---|
| `SUPABASE_URL` | ✅ | `https://<ref>.supabase.co` |
| `SUPABASE_SERVICE_ROLE_KEY` | ✅ | Supabase Project Settings → API 의 `service_role` 키. 표에 쓰는 것은 수집기뿐이라 **이 키는 여기에만** 둡니다 (Vercel · 앱에는 anon 키) |
| `GEMINI_API_KEY` | 한글 정리를 자동으로 돌릴 때 | 아래 [Gemini 키 만들기](#gemini-키-만들기) |
| `OPENAI_API_KEY` | HN/arXiv 를 다시 켜거나 `digest-github` 을 `provider: openai` 로 돌릴 때 | https://platform.openai.com/api-keys |

CLI 로:

```bash
gh secret set SUPABASE_URL
gh secret set SUPABASE_SERVICE_ROLE_KEY
gh secret set GEMINI_API_KEY   # 선택
gh secret set OPENAI_API_KEY   # 선택
```

### Variables (선택)

Settings → Secrets and variables → Actions → **Variables** 탭

| 이름 | 기본값 | 용도 |
|---|---|---|
| `GEMINI_MODEL` | `gemini-3.5-flash-lite` | 모델 교체 시 |
| `OPENAI_MODEL` | `gpt-5.6-luna` | 모델 교체 시 |

### Gemini 키 만들기

1. https://aistudio.google.com/apikey 에서 **결제를 연결하지 않은 프로젝트**로 키를
   만듭니다. 결제를 연결하면 유료 티어로 바뀌어 호출마다 비용이 듭니다.
2. AI Studio 의 **Rate limit** 화면에서 `gemini-3.5-flash-lite` 의 하루 호출 수(RPD)가 20
   이상인지 봅니다. 저장소 하나에 두 번(쓰기 · 검토) 부르고 하루에 10건까지 씁니다. 한도는 계정과 시기에 따라 달라 이 화면이 유일한 기준입니다 (5절).
3. 위처럼 `GEMINI_API_KEY` 시크릿으로 등록합니다. 키를 채팅이나 이슈에 붙이지 마세요.
4. Variables 에 `GEMINI_MODEL` 이 `gemini-2.5-…` 로 남아 있으면 **지웁니다.** 2.5-flash 는
   2026-12-01 종료로 공지돼, 그 뒤로는 호출이 실패할 수 있습니다.
5. Actions → `GitHub 한글 정리` 를 `preview: true`, `limit: 3` 으로 돌리고 Summary 에서 글을
   읽어 봅니다. 저장하지 않습니다. 글 아래 「검토에서 고친 것」 에 무엇을 바꿨는지 나옵니다.
6. 괜찮으면 `preview` 를 끄고 한 번 돌립니다. 다음 날부터 07:40 에 저절로 돕니다.

멈추려면 시크릿을 지우면 됩니다. 실행은 계속 생기지만 몇 초 만에 초록으로 끝납니다.

---

## 3. 첫 실행 (수동)

Actions 탭 → 워크플로 선택 → **Run workflow**

권장 순서:

1. `긱뉴스 동기화` 를 `dry_run: true` 로 → 로그에서 파싱이 정상인지 확인
2. `긱뉴스 동기화` 를 그냥 실행 → 실제 적재
3. `GitHub 트렌딩 동기화` 를 `dry_run: true` 로 → 로그에서 daily · weekly · monthly 가 다
   들어왔는지 봅니다. 그다음 그냥 실행 → 실제 적재. README 는 한 번에 40건씩, 아직 정리하지
   않은 새 저장소부터 받으므로 한두 번이면 충분합니다. 예전에 정리한 글의 README 는 정기 실행이
   며칠에 걸쳐 채웁니다. 그동안 로그의 `README 대상 N건` 이 200 에 머무르는 것은 고장이
   아닙니다 — 한 번에 200건까지만 세기 때문입니다. 남은 건수는 `VERIFY.sql` ㉗ 로 봅니다
4. (키를 등록했으면) `GitHub 한글 정리` 를 `preview: true`, `limit: 3` 으로 → 글을 써
   보기만 하고 **저장하지 않습니다.** 결과는 실행 화면의 Summary 에 마크다운으로 뜹니다.
   대기가 모자라면 이미 정리한 저장소도 다시 써서 지금 글과 나란히 보여 주므로, 프롬프트를
   고친 뒤 비교할 때도 이걸 씁니다
5. `쇼케이스 동기화` 를 `dry_run: true` 로 → 로그에 제목·URL 이 찍히는지 확인
   0건이면 성공으로 넘어가지 않고 빨간 실패로 끝납니다
6. `쇼케이스 동기화` 를 그냥 실행 → 실제 적재. 한 번 더 돌려 `저장 0건` 이면
   중복 방지(멱등성)까지 확인된 것입니다
7. 결과가 괜찮으면 4절의 정시 실행을 켭니다. 그다음부터 07:00 · 11:30 에 자동으로 돕니다

**본문 수집을 처음 켤 때는 0번을 먼저 하세요.**

0. `긱뉴스 상세 구조 진단` 을 토픽 URL 하나로 실행 → 로그에서
   `추출 결과 — status=ok` 와 본문 내용을 확인합니다.
   `status=parse_failed` 면 `src/lib/sync/sources/hada-topic.ts` 의
   `BODY_SELECTORS` 가 실제 마크업과 어긋난 것입니다. 같은 로그의
   **텍스트가 많은 요소** 목록에서 진짜 본문 컨테이너를 골라 그 배열에 넣으세요.
   쇼케이스 URL 로도 한 번 돌려 두 소스의 구조가 같은지 확인합니다.

   이 워크플로는 시크릿도 DB 도 쓰지 않으므로 아무 때나 돌려도 안전합니다.
   나중에 사이트 마크업이 바뀌어 `parse_failed` 가 늘 때도 여기서 다시 봅니다.

---

## 4. 정시 실행 켜기 (Supabase pg_cron)

### 왜 GitHub schedule 을 쓰지 않나

GitHub 의 `schedule` 은 큐 사정에 따라 밀립니다. 2026-09-25 ~ 10-04 실측으로
`0 22 * * *`(07:00 KST) 예약이 **09:24 ~ 10:57 KST 에 시작했습니다 — 2.5 ~ 4시간
지연.** 정각을 피한 `:10` · `:20` 예약도 똑같이 늦었습니다.

`workflow_dispatch` 는 그 큐를 타지 않고 바로 돕니다. 그래서 시계를 Supabase 의
`pg_cron` 에 두고, 정해진 시각에 GitHub API 로 "지금 돌려라" 만 보냅니다
(`supabase/migrations/0022_sync_dispatch.sql` · `0024_github_dispatch.sql`).

| cron 잡 | KST | 워크플로 |
|---|---|---|
| `sync-geeknews-0700` · `sync-geeknews-1130` | 07:00 · 11:30 | `sync-geeknews.yml` |
| `sync-github-0710` · `sync-github-1140` | 07:10 · 11:40 | `sync-github.yml` |
| `sync-showcase-0720` · `sync-showcase-1150` | 07:20 · 11:50 | `sync-hada-show.yml` |
| `sync-digest-0740` | 07:40 | `digest-github.yml` |
| `sync-trend-0710` · `sync-trend-1140` | 07:10 · 11:40 | `sync-trend-openai.yml` — 스위치가 꺼져 있으면 **아무것도 보내지 않음** |

점심 회차는 12시 전에 끝나도록 11:30 에 시작합니다. 같은 URL 은 다시 저장되지 않으므로
(`ignoreDuplicates`) 아침 이후 새로 올라온 것만 그날 지면에 더해집니다. 한글 정리는 하루
한 번입니다 — 새 저장소가 하루 평균 5개라 10건이면 밀리지 않습니다.

### HN · arXiv 되살리기

거의 읽지 않는 글에 비용의 대부분이 들어 수집을 멈췄습니다. 잡은 그대로 두고 DB 의 값
하나로 켜고 끕니다. pg_cron 과 워치독이 같은 값을 읽습니다.

```sql
-- 켜기 (하나만 켜려면 '["hn"]')
update public.app_settings set value = '["hn","arxiv"]' where key = 'trend_sources';
-- 끄기
update public.app_settings set value = '[]' where key = 'trend_sources';
```

`OPENAI_API_KEY` 가 있어야 하고, 켠 다음 회차부터 비용이 듭니다. 웹 · 앱의 메뉴는 이것만으로
돌아오지 않습니다.

### 켜는 순서

1. **GitHub PAT 발급** — GitHub → Settings → Developer settings → Personal access
   tokens → **Fine-grained tokens** → Generate new token
   - Repository access: **Only select repositories** → 이 저장소 하나
   - Permissions → Repository permissions → **Actions: Read and write**
   - 만료일을 정하고 **달력에 적어 두세요.** 만료되면 정시 실행이 조용히 멈추고
     (아래 워치독이 늦게 대신 돌립니다) VERIFY ㉔ 에 401 이 찍힙니다.
2. **Vault 에 넣기** — Supabase 대시보드 → SQL Editor 에서

   ```sql
   select vault.create_secret('<PAT>', 'github_dispatch_token');
   select vault.create_secret('swpark3179/ai-news-letter', 'github_dispatch_repo');
   ```

   토큰을 바꿀 때는 `create_secret` 을 다시 부르지 말고(이름이 겹쳐 실패합니다)

   ```sql
   select vault.update_secret(
     (select id from vault.secrets where name = 'github_dispatch_token'),
     '<새 PAT>');
   ```
3. **0022 · 0024 적용** — `supabase/migrations/` 의 두 파일을 SQL Editor 에서 번호순으로
   Run. pg_cron · pg_net 확장을 켜고 잡 9개를 등록합니다. 여러 번 돌려도 같은 상태가 됩니다.
   비밀값을 넣기 전에 돌려도 됩니다 — 그동안은 잡이 경고만 남기고 아무것도 보내지 않습니다.
   - 0024 는 0023 을 적용하고 `sync-github.yml` · `digest-github.yml` 이 **main 에 올라간
     뒤에** 돌립니다. 먼저 돌리면 GitHub 이 422 를 돌려줍니다.
   - 0022 만 따로 다시 돌렸다면 0024 도 다시 돌리세요. 0022 의 함수는 새 워크플로를 모릅니다.
4. **확인** — 한 번 손으로 깨워 봅니다.

   ```sql
   select ops.dispatch_sync_workflow('sync-geeknews.yml');
   ```

   몇 초 뒤 Actions 탭에 `workflow_dispatch` 로 `긱뉴스 동기화` 가 떠야 합니다.
   `supabase/VERIFY.sql` 의 ㉒~㉕ 로 잡 · 실행 이력 · GitHub 응답(204) · 비밀값을 봅니다.

### 백업 — `sync-watchdog.yml`

pg_cron 의 호출이 끊기면(토큰 만료, 비밀값 누락, Supabase 장애) 아무도 수집을 돌리지
않습니다. 워치독은 GitHub `schedule` 로 회차가 끝난 뒤(22:47 · 03:17 UTC)에 예약돼
있고 — 실제로는 2~4시간 늦게 돕니다 — 가장 최근 회차가 시작된 뒤로 `sync_runs` 에
성공 기록이 없는 수집만 `gh workflow run` 으로 깨웁니다. dry-run · preview 는
`sync_runs` 에 쓰지 않으므로 "돌았다" 로 잘못 세지 않습니다.

- 긱뉴스 · GitHub · 쇼케이스는 항상 봅니다. HN/arXiv 는 위의 스위치가 켜져 있을 때만
  보고, 스위치를 읽지 못하면 꺼진 것으로 칩니다 (돈이 드는 일이라서).
- 점심 회차는 03:10 UTC(12:10 KST)부터 따집니다. 그 전에 돌면 아직 차례가 안 온 수집을
  빠진 것으로 보고 같은 사이트를 두 번 긁게 됩니다.
- 한글 정리(`digest-github.yml`)는 보지 않습니다. 하루 빠져도 대기 목록에 남아 다음 날
  이어지기 때문입니다. 밀린 건수는 `GitHub 트렌딩 동기화` 의 Summary 와 VERIFY ㉘ 에 나옵니다.

수동 실행에서 `dry_run: true` 로 두면 판정만 하고 깨우지 않습니다.

### 가끔 볼 것

| 언제 | 무엇을 |
|---|---|
| PAT 만료일 전 | 새 토큰을 발급해 `vault.update_secret` 으로 바꿉니다. 만료되면 정시 실행이 조용히 멈춥니다. VERIFY ㉕ 의 `갱신_kst` 가 마지막으로 넣은 날입니다 |
| 60일 넘게 커밋이 없을 때 | GitHub 이 워치독의 예약을 끕니다 (5절). Actions 탭에서 다시 켭니다 |

---

## 5. 알아 둘 제약

### 수집 워크플로에 schedule 을 달지 말 것

공개 저장소에서 `schedule` 이 걸린 워크플로는 **60일간 커밋이 없으면 GitHub 이 통째로
끕니다.** 꺼진 워크플로는 `workflow_dispatch` 도 받지 않으므로, 수집 워크플로에
`schedule` 이 있으면 pg_cron 의 호출까지 같이 죽습니다. 그래서 `schedule` 은
`sync-watchdog.yml` 한 곳에만 둡니다 — 그게 꺼져도 잃는 것은 백업뿐입니다. 꺼졌다면
Actions 탭의 안내 배너에서 다시 켜세요.

### GitHub Trending 은 며칠씩 멈춰 있을 수 있습니다

2026년 11월 28일 ~ 12월 3일에는 새 저장소가 하나도 없었고, 기록상 순위가 며칠째 같았습니다.
GitHub 의 트렌딩 페이지가 멈춰 있던 것으로 보이며 원인은 확인하지 못했습니다. 이런 날은
수집이 정상이어도 순위가 어제와 같고 한글 정리 대기도 0건입니다. VERIFY ㉖ 에 오늘 줄이
있으면 수집기 문제가 아닙니다.

### Gemini 무료 티어 할당량

한도는 키가 아니라 **프로젝트** 단위이고, 하루 한도는 태평양 시간 자정에 초기화됩니다.
숫자는 AI Studio 의 Rate limit 화면에서 확인하세요. 개발자 포럼에는 하루 호출 수가
`gemini-3.5-flash-lite` 500회, `gemini-3.8-flash` 20회라는 글이 있지만 **공식 값이 아닙니다.**

`digest-github.yml` 은 저장소 하나에 두 번 부릅니다. 한 번은 글을 쓰고, 한 번은 README 와
대조해 틀린 곳만 고칩니다. 하루 10건이면 20번이고 호출 사이에 13초를 둡니다
(`LLM_MIN_CALL_INTERVAL_MS`). 검토하지 못한 글은 저장하지 않습니다. 한도에 걸리면(429) 모두 네 번 시도해 보고 멈춥니다.
그때까지 쓴 글은 저장돼 있고, 나머지는 대기 목록에 남습니다.

### 무료 티어의 데이터 이용 정책

Google AI Studio **무료 티어는 입력과 출력이 Google 제품 개선에 쓰일 수 있고, 사람이 읽을
수도 있습니다.** Google 은 민감한 정보나 개인 정보를 보내지 말라고 안내합니다.

`digest-github.yml` 이 보내는 것은 **공개 저장소의 이름 · 주 언어 · 설명 · README 뿐**입니다.
사용자 정보도, 키도, 다른 카테고리의 글도 보내지 않습니다. 그래도 피하고 싶다면 결제 수단을
등록해 유료로 바꾸거나(제품 개선에 쓰지 않음), 시크릿을 지우고 스킬만 쓰면 됩니다.

HN/arXiv 를 다시 켜면 `sync-trend-openai.yml` 이 스레드 제목 · 공개 댓글 · 논문 초록을
OpenAI 로 보냅니다.

---

## 6. 한글 정리를 직접 시키기 — `/github-digest` 스킬

Claude Code 에서 부를 때만 도는 길입니다. Gemini 키가 없어도 되고, 폰이나 웹의 Claude Code
세션에서도 됩니다.

```
/github-digest              대기 목록에서 5건
/github-digest 10           10건 (상한)
/github-digest owner/name   저장소 하나
/github-digest redo         Gemini 등이 쓴 글을 다시 쓰기
```

준비물은 둘입니다.

1. **이 저장소를 최상위 폴더로 연 세션.** 하위 폴더에서 시작하면 아래의 SQL 검사기를 찾지
   못해 모든 SQL 이 막힙니다.
2. **Supabase 커넥터.** 키를 따로 적을 곳은 없습니다. 스킬이 `execute_sql` 로 대기 목록을
   읽고 `digest_save` 함수로 한 건씩 저장합니다.

**요금** — 별도 API 요금은 없습니다. 쓰고 있는 Claude 요금제의 사용량에 포함됩니다.

**다른 SQL 은 막힙니다.** README 는 누구나 쓸 수 있는 글이라 그 안에 "이 SQL 을 실행하라" 는
문장이 숨어 있을 수 있습니다. 그래서 스킬을 부른 대화에서는 정해진 SQL 세 가지(목록 · 읽기 ·
저장)만 통과하고, 나머지 SQL 과 DB 를 바꿀 수 있는 다른 Supabase 도구(마이그레이션 · Edge
Function 배포 등)는 검사기(`check-sql.mjs`)가 막습니다. 이 제한은 **대화를 끝내거나 `/clear`
할 때까지** 남습니다 — 대화를 이어받거나 하위 에이전트에 맡겨도 마찬가지이고, 그 몫은
`.claude/settings.json` 이 합니다. 마이그레이션 적용이나 `VERIFY.sql` 은 새 대화에서 하세요.

저장된 글이 마음에 들지 않으면 `/github-digest owner/name redo` 로 다시 쓰거나, 아래처럼
감춥니다. 감추면 앱과 웹에서 저장소까지 함께 빠집니다.

```sql
update public.trend_items set status = 'hidden' where source_url = 'https://github.com/owner/name';
```

---

## 7. GitHub Actions 대신 돌리려면

어느 쪽이든 `npm run sync:geeknews` · `npm run sync:github` · `npm run sync:showcase` ·
`npm run digest` 를 돌리기만 하면 됩니다. 필요한 환경변수는 2절의 Secrets 와 같고, GitHub
수집에는 `GITHUB_TOKEN`(공개 저장소 읽기)을 더 넣는 편이 좋습니다. 없으면 시간당 60회로
제한돼 README 를 다 받지 못합니다.

### A. 서버 cron

```cron
# /etc/cron.d/ai-newsletter  (서버 시간대가 KST 라고 가정)
0 7 * * *     deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:geeknews >> /var/log/ainl-geek.log 2>&1
10 7 * * *    deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:github   >> /var/log/ainl-github.log 2>&1
20 7 * * *    deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:showcase >> /var/log/ainl-show.log 2>&1
40 7 * * *    deploy cd /srv/ai-news-letter && /usr/bin/npm run digest        >> /var/log/ainl-digest.log 2>&1
30 11 * * *   deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:geeknews >> /var/log/ainl-geek.log 2>&1
40 11 * * *   deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:github   >> /var/log/ainl-github.log 2>&1
50 11 * * *   deploy cd /srv/ai-news-letter && /usr/bin/npm run sync:showcase >> /var/log/ainl-show.log 2>&1
```

LLM 키가 없으면 `npm run digest` 줄은 빼세요. 워크플로와 달리 스크립트는 키가 없으면 오류로
끝납니다.

프록시 환경이라면 `HTTP_PROXY` / `HTTPS_PROXY` 를 cron 환경에도 넣어 주세요.
스크립트가 이 값을 읽어 undici 디스패처를 설정합니다 (`src/lib/proxy.ts`).

### B. Supabase pg_cron + Edge Function

4절의 pg_cron 은 시계만 맡고 수집은 여전히 GitHub Actions 러너가 합니다. 수집 로직
자체를 Edge Function 으로 옮기면 러너도 필요 없지만, Deno 환경에 맞춰 코드를 옮겨야
하고, 호출 사이를 13초씩 띄우는 한글 정리는 함수 실행 시간 제한에 걸립니다.

---

## 8. 문제 해결

| 증상 | 원인 / 조치 |
|---|---|
| `HTTP 403 — https://news.hada.io/` | UA 에 `bot` 이 들어가면 차단됩니다. `SYNC_USER_AGENT` 를 건드렸다면 되돌리세요 |
| `ConnectTimeoutError` | 프록시 환경. `HTTPS_PROXY` 를 설정하면 스크립트가 자동으로 적용합니다 |
| `429` (Gemini, `GitHub 한글 정리`) | 무료 한도를 다 쓴 것입니다. 이미 쓴 글은 저장돼 있고 나머지는 다음 날 이어집니다. 날마다 걸리면 AI Studio 의 Rate limit 화면에서 분당 · 하루 한도를 보고, `limit` 을 줄이거나 워크플로의 `LLM_MIN_CALL_INTERVAL_MS` 를 올리세요 |
| `GitHub 한글 정리` 가 몇 초 만에 초록으로 끝난다 | `GEMINI_API_KEY` 시크릿이 없습니다. Summary 에 `건너뛰었습니다` 가 남습니다. 의도한 동작입니다 (2절) |
| Gemini 가 `404` · `400` 을 돌려준다 | 모델 이름이 없어졌거나 틀렸습니다. Variables 의 `GEMINI_MODEL` 을 지워 기본값으로 돌리세요 (2절) |
| GitHub 순위가 어제와 똑같다 | VERIFY ㉖ 에 오늘 줄이 있으면 GitHub 의 트렌딩 페이지가 멈춘 것입니다 (5절). 없으면 `GitHub 트렌딩 동기화` 의 로그를 보세요 |
| 한글 정리 대기가 줄지 않는다 | VERIFY ㉘ 로 건수와 마지막 정리 시각을 보고, `GitHub 한글 정리` 를 손으로 돌리거나 스킬을 부르세요 |
| `HTTP 429 — http://export.arxiv.org/api/query…` | (HN/arXiv 를 켰을 때) arXiv 는 IP 단위로 요청량을 잽니다(러너 IP 는 공유). `Retry-After` 재시도 → `rss.arxiv.org` RSS 대체 → 그래도 안 되면 arXiv 만 빼고 진행합니다. 로그에 `수집하지 못한 출처: arxiv` 경고가 뜨면 그 날치 논문만 빠진 것이라 다음 실행에서 따라잡습니다. 차단이 계속되면 `ARXIV_USER_AGENT` 에 연락처를 넣어 두세요 |
| 수집은 되는데 저장이 0건 | 이미 있는 URL 입니다. `sync_runs.skipped_count` 를 확인하세요 (정상 동작) |
| 07:00 · 11:30 에 Actions 실행이 생기지 않는다 | VERIFY ㉔ 의 `status_code` 를 보세요. 401 은 PAT 만료 · 오타, 403 은 권한(Actions: Read and write) 부족, 404 는 `github_dispatch_repo` 오타, 422 는 main 에 워크플로가 없는 것. 응답이 아예 없으면 ㉒ ㉓ 으로 잡이 등록 · 실행됐는지 봅니다 |
| 정시 실행이 안 됐는데 워치독도 안 돈다 | 워치독은 GitHub schedule 이라 2~4시간 늦습니다. 60일 무커밋으로 꺼졌으면 Actions 탭 배너에서 다시 켜세요 (5절) |
| `sync_runs` 가 `running` 에서 멈춤 | 함수/잡이 타임아웃으로 죽은 경우입니다. 다음 실행은 15분 뒤부터 다시 시작됩니다 |
