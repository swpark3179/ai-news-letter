import type { SupabaseClient } from "@supabase/supabase-js";
import type { GithubRepoRow } from "@/types/db";
import { HttpError } from "./http";
import { SyncRun } from "./run-log";
import { fetchReadme, fetchRepoMeta } from "./sources/github-api";
import {
  TRENDING_PERIODS,
  fetchTrending,
  type TrendingPeriod,
  type TrendingRepo,
} from "./sources/github-trending";

/**
 * GitHub 트렌딩 동기화 — LLM 을 쓰지 않는다.
 *
 *   1. 보드 셋(daily / weekly / monthly)을 받아 그날 순위표로 저장한다.
 *   2. 저장소의 토픽 · 홈페이지 · README 를 예산만큼 채운다.
 *   3. 한글 정리를 기다리는 건수를 로그에 남긴다.
 *
 * 예전에는 AI 가 글을 써야만 저장소가 DB 에 들어왔다. 이제 순위와 README 가 먼저
 * 들어가고, 한글 정리는 나중에 덧붙인다 — 정리가 없어도 앱은 영어 설명과 README 로 보인다.
 *
 * 본류는 1번이다. 기간 하나가 실패해도 나머지는 저장하고, 2 · 3번은 무슨 일이 있어도
 * 실행을 실패시키지 않는다. daily 를 못 받았거나 전부 실패했을 때만 빨간 실패다 —
 * 워치독이 다시 돌리게.
 */

/** 한 실행에서 README 를 받을 저장소 수. 저장소마다 API 를 두 번 부른다. */
export const DEFAULT_README_BUDGET = 40;

/** 토큰이 없으면 시간당 60회뿐이다. 같은 IP 의 다른 사용자와 나눠 쓰기도 한다. */
const BUDGET_WITHOUT_TOKEN = 10;

/** 이만큼 실패한 README 는 그만둔다. digest_queue 의 ready 조건과 같은 값이다. */
const MAX_ATTEMPTS = 3;

/** 연달아 이만큼 실패하면 저장소가 아니라 API 쪽 문제로 보고 단계를 멈춘다. */
const MAX_STREAK = 3;

const DAY_MS = 86_400_000;

/** 보드에 있는 저장소의 README 는 이보다 오래되면 다시 받는다. */
const REFRESH_AFTER_MS = 14 * DAY_MS;

/** 밀린 README 후보로 훑을 저장소 수. 예산보다 넉넉하면 된다. */
const CANDIDATE_WINDOW = 200;

export interface GithubSyncOptions {
  /** README 를 받을 최대 저장소 수. 0 이면 보드만 저장한다. */
  readmeBudget?: number;
  periods?: TrendingPeriod[];
  /** 받아서 변환까지만 하고 저장하지 않는다. */
  dryRun?: boolean;
  trigger?: "schedule" | "manual";
  echo?: boolean;
}

export interface ReadmeResult {
  ok: number;
  /** README 가 없는(또는 이미지뿐인) 저장소 */
  none: number;
  /** 저장소 자체가 사라졌다 */
  gone: number;
  failed: number;
  /** 연달아 실패해 중간에 멈췄다 */
  stopped: boolean;
}

export interface GithubSyncResult {
  runId: string | null;
  /** 저장한 보드의 행 수 합 */
  fetched: number;
  /** 처음 보는 저장소 */
  fresh: number;
  failedPeriods: TrendingPeriod[];
  /** 못 돌았으면 null */
  readme: ReadmeResult | null;
  backlog: DigestBacklog | null;
}

export interface DigestBacklog {
  count: number;
  /** 가장 오래 기다린 것의 날수 */
  oldestDays: number;
}

const errText = (e: unknown) => (e instanceof Error ? e.message : String(e));

export async function syncGithub(
  db: SupabaseClient,
  opts: GithubSyncOptions = {},
): Promise<GithubSyncResult> {
  const periods = opts.periods && opts.periods.length > 0 ? opts.periods : TRENDING_PERIODS;

  const run = await SyncRun.start(db, {
    kind: "github",
    trigger: opts.trigger ?? "manual",
    dryRun: opts.dryRun,
    echo: opts.echo,
  });

  try {
    run.log(
      `GitHub 트렌딩 수집 시작 · ${periods.join(", ")}` +
        (opts.dryRun ? " · [dry-run] 저장하지 않음" : ""),
    );

    // --- 1. 보드 -----------------------------------------------------------
    const failedPeriods: TrendingPeriod[] = [];
    for (const period of periods) {
      try {
        const repos = await fetchTrending(period);
        const fresh = opts.dryRun ? null : await saveBoard(db, period, repos);
        run.fetched += repos.length;
        run.fresh += fresh ?? 0;
        run.inserted = run.fresh;
        run.skipped = run.fetched - run.fresh;
        run.log(boardLine(period, repos, fresh));
        if (opts.dryRun) {
          for (const r of repos.slice(0, 5)) {
            run.log(`  ${r.rank}. ${r.fullName} ★${r.stars ?? "?"} (+${r.starsInPeriod ?? "?"})`);
          }
        }
      } catch (e) {
        failedPeriods.push(period);
        run.log(`${period} 보드 실패 — ${errText(e)} · 지난 보드를 그대로 둡니다`, "error");
      }
    }

    // --- 2. 토픽 · 홈페이지 · README ----------------------------------------
    const readme = await quietly(run, "README 수집", () =>
      fillReadmes(db, run, opts.readmeBudget ?? DEFAULT_README_BUDGET, !!opts.dryRun),
    );

    // --- 3. 한글 정리 대기 ---------------------------------------------------
    // 정리는 키가 없거나 스킬을 잊으면 조용히 멈춘다. 매일 도는 이 로그가 유일한 알림이다.
    const backlog = await quietly(run, "정리 대기 확인", () => readDigestBacklog(db));
    if (backlog) run.log(backlogLine(backlog));

    if (failedPeriods.includes("daily") || failedPeriods.length === periods.length) {
      throw new Error(`순위표를 받지 못했습니다 (${failedPeriods.join(", ")})`);
    }

    await run.finish("success");
    return {
      runId: run.id,
      fetched: run.fetched,
      fresh: run.fresh,
      failedPeriods,
      readme,
      backlog,
    };
  } catch (e) {
    await run.finish("failed", errText(e));
    throw e;
  }
}

/** 부가 단계를 감싸 절대 던지지 않게 한다. 보드는 이미 저장됐다. */
async function quietly<T>(run: SyncRun, label: string, fn: () => Promise<T>): Promise<T | null> {
  try {
    return await fn();
  } catch (e) {
    run.log(`${label}을 건너뜁니다 — ${errText(e)}`, "warn");
    return null;
  }
}

// ---------------------------------------------------------------------------
// 보드
// ---------------------------------------------------------------------------

/** 보드 하나를 오늘 날짜로 갈아 끼운다. 처음 보는 저장소 수를 돌려준다. */
async function saveBoard(
  db: SupabaseClient,
  period: TrendingPeriod,
  repos: TrendingRepo[],
): Promise<number> {
  const { data, error } = await db.rpc("save_github_board", {
    p_period: period,
    p_rows: repos.map((r) => ({
      rank: r.rank,
      url: r.url,
      full_name: r.fullName,
      description: r.description,
      language: r.language,
      stars: r.stars,
      stars_in_period: r.starsInPeriod,
    })),
  });
  if (error) throw new Error(`저장 실패: ${error.message}`);
  return (data as { fresh?: string[] } | null)?.fresh?.length ?? 0;
}

function boardLine(period: TrendingPeriod, repos: TrendingRepo[], fresh: number | null): string {
  const noGain = repos.filter((r) => r.starsInPeriod === null).length;
  return [
    `${period} ${repos.length}건`,
    fresh === null ? "" : `처음 보는 저장소 ${fresh}건`,
    noGain > 0 ? `기간 별 수 없음 ${noGain}건` : "",
  ]
    .filter(Boolean)
    .join(" · ");
}

// ---------------------------------------------------------------------------
// README
// ---------------------------------------------------------------------------

export type ReadmeCandidate = Pick<
  GithubRepoRow,
  "url" | "full_name" | "readme_status" | "readme_attempts" | "readme_fetched_at"
>;

/**
 * README 를 받을 순서를 정한다.
 *
 *   1. 아직 정리글이 없는데 README 를 받지 않은 저장소. README 가 와야 한글 정리를 할 수
 *      있어서, 예산이 모자라도 이것만은 밀리지 않게 한다.
 *   2. 실패한 것 (3번까지)
 *   3. 보드에 있는데 14일 안에 받은 적이 없는 것
 *   4. 보드에서 내려간 예전 저장소
 *
 * 같은 단계에서는 보드 순서(daily → weekly → monthly, 순위순)가 먼저고, 보드에 없는 것은
 * 넘겨받은 순서(최근에 본 것부터)를 지킨다.
 */
export function orderReadmeTargets(
  repos: ReadmeCandidate[],
  ctx: { board: string[]; undigested: Set<string>; now: number },
): ReadmeCandidate[] {
  const place = new Map<string, number>();
  for (const url of ctx.board) if (!place.has(url)) place.set(url, place.size);

  const stage = (r: ReadmeCandidate): number | null => {
    if (r.readme_status === "failed") return r.readme_attempts < MAX_ATTEMPTS ? 2 : null;
    if (r.readme_status === "pending" && ctx.undigested.has(r.url)) return 1;
    if (place.has(r.url)) {
      const age = r.readme_fetched_at ? ctx.now - Date.parse(r.readme_fetched_at) : Infinity;
      return age > REFRESH_AFTER_MS ? 3 : null;
    }
    return r.readme_status === "pending" ? 4 : null;
  };

  // sort 는 안정 정렬이라 값이 같으면 넘겨받은 순서가 남는다.
  return repos
    .map((repo) => ({ repo, stage: stage(repo), place: place.get(repo.url) ?? place.size }))
    .filter((x) => x.stage !== null)
    .sort((a, b) => a.stage! - b.stage! || a.place - b.place)
    .map((x) => x.repo);
}

/** README 를 받을 저장소를 DB 에서 골라 순서대로 돌려준다. */
async function loadReadmeTargets(db: SupabaseClient): Promise<ReadmeCandidate[]> {
  const { data: boardRows, error: boardErr } = await db
    .from("mobile_github_board")
    .select("key, period, rank")
    .returns<{ key: string; period: TrendingPeriod; rank: number }[]>();
  if (boardErr) throw new Error(`보드 조회 실패: ${boardErr.message}`);

  const board = TRENDING_PERIODS.flatMap((p) =>
    (boardRows ?? [])
      .filter((r) => r.period === p)
      .sort((a, b) => a.rank - b.rank)
      .map((r) => r.key),
  );

  const candidates = () =>
    db
      .from("github_repos")
      .select("url, full_name, readme_status, readme_attempts, readme_fetched_at")
      .eq("is_hidden", false);

  const { data: todo, error: todoErr } = await candidates()
    .is("gone_at", null)
    .or(`readme_status.eq.pending,and(readme_status.eq.failed,readme_attempts.lt.${MAX_ATTEMPTS})`)
    .order("last_seen_at", { ascending: false })
    .limit(CANDIDATE_WINDOW)
    .returns<ReadmeCandidate[]>();
  if (todoErr) throw new Error(`README 대상 조회 실패: ${todoErr.message}`);

  // 사라졌다고 적힌 저장소도 보드에 다시 올랐으면 한 번 더 본다. 그래서 gone_at 을 거르지 않는다.
  const { data: onBoard, error: onBoardErr } = await candidates()
    .in("url", [...new Set(board)])
    .returns<ReadmeCandidate[]>();
  if (onBoardErr) throw new Error(`README 대상 조회 실패: ${onBoardErr.message}`);

  const { data: undigested, error: queueErr } = await db
    .from("digest_queue")
    .select("url")
    .eq("readme_status", "pending")
    .is("digest_title", null)
    .returns<{ url: string }[]>();
  if (queueErr) throw new Error(`정리 여부 조회 실패: ${queueErr.message}`);

  const byUrl = new Map([...(todo ?? []), ...(onBoard ?? [])].map((r) => [r.url, r]));
  return orderReadmeTargets([...byUrl.values()], {
    board,
    undigested: new Set((undigested ?? []).map((r) => r.url)),
    now: Date.now(),
  });
}

async function fillReadmes(
  db: SupabaseClient,
  run: SyncRun,
  requested: number,
  dryRun: boolean,
): Promise<ReadmeResult> {
  const result: ReadmeResult = { ok: 0, none: 0, gone: 0, failed: 0, stopped: false };
  if (requested <= 0) return result;

  let budget = requested;
  if (!process.env.GITHUB_TOKEN) {
    budget = Math.min(requested, BUDGET_WITHOUT_TOKEN);
    run.log(`GITHUB_TOKEN 이 없어 README 는 ${budget}건까지만 받습니다.`, "warn");
  }

  const queue = await loadReadmeTargets(db);
  const targets = queue.slice(0, budget);
  run.log(`README 대상 ${queue.length}건 중 ${targets.length}건`);

  const save = async (url: string, patch: Partial<GithubRepoRow>) => {
    if (dryRun) return;
    const { error } = await db.from("github_repos").update(patch).eq("url", url);
    if (error) throw new Error(`저장 실패: ${error.message}`);
  };

  let streak = 0;
  for (const repo of targets) {
    try {
      const outcome = await fillOne(repo, (patch) => save(repo.url, patch));
      result[outcome]++;
      streak = 0;
      if (outcome === "gone") run.log(`  ! ${repo.full_name} — 저장소가 사라졌습니다`, "warn");
    } catch (e) {
      result.failed++;
      const reason = errText(e);
      run.log(`  ! ${repo.full_name} — ${reason}`, "warn");
      await save(repo.url, failurePatch(repo, reason)).catch(() => {});

      // 403 · 429 는 한도 초과, 401 은 토큰, 5xx · 시간 초과는 장애다. 어느 쪽이든 계속해
      // 봐야 멀쩡한 저장소의 시도 횟수만 깎인다. 저장소 하나만 막힌 것이면 다음 것에서
      // 이어지므로 큐가 멈추지 않는다.
      if (++streak >= MAX_STREAK) {
        result.stopped = true;
        run.log(
          `${MAX_STREAK}번 연달아 실패해 README 수집을 멈춥니다 — 나머지는 다음 실행에서 받습니다`,
          "warn",
        );
        break;
      }
    }
  }

  run.log(readmeLine(result));
  return result;
}

/** 저장소 하나의 메타와 README 를 받아 저장한다. */
async function fillOne(
  repo: ReadmeCandidate,
  save: (patch: Partial<GithubRepoRow>) => Promise<void>,
): Promise<"ok" | "none" | "gone"> {
  const now = new Date().toISOString();

  // README 의 404 는 "README 가 없다" 와 "저장소가 없다" 를 구분하지 못한다. 메타를 먼저 본다.
  try {
    const meta = await fetchRepoMeta(repo.full_name);
    await save({ ...meta, meta_fetched_at: now, gone_at: null });
  } catch (e) {
    if (!(e instanceof HttpError) || (e.status !== 404 && e.status !== 451)) throw e;
    await save({ gone_at: now });
    return "gone";
  }

  const readme = await fetchReadme(repo.full_name);
  const markdown = readme?.markdown ?? "";
  const status = markdown ? "ok" : "none";
  await save({
    readme_md: markdown,
    readme_chars: markdown.length,
    readme_truncated: readme?.truncated ?? false,
    readme_status: status,
    readme_attempts: 0,
    readme_error: null,
    readme_fetched_at: now,
  });
  return status;
}

/** 이미 받아 둔 README 를 새로 고치다 실패한 것이면 상태를 건드리지 않는다. */
function failurePatch(repo: ReadmeCandidate, reason: string): Partial<GithubRepoRow> {
  const readme_error = reason.slice(0, 500);
  if (repo.readme_status === "ok" || repo.readme_status === "none") return { readme_error };
  return { readme_error, readme_status: "failed", readme_attempts: repo.readme_attempts + 1 };
}

export function readmeLine(r: ReadmeResult): string {
  return (
    `README — 받음 ${r.ok} · 없음 ${r.none} · 사라진 저장소 ${r.gone} · 실패 ${r.failed}` +
    (r.stopped ? " (중간에 멈춤)" : "")
  );
}

// ---------------------------------------------------------------------------
// 한글 정리 대기
// ---------------------------------------------------------------------------

async function readDigestBacklog(db: SupabaseClient): Promise<DigestBacklog> {
  const { data, count, error } = await db
    .from("digest_queue")
    .select("first_seen_at", { count: "exact" })
    .eq("pending", true)
    .order("first_seen_at", { ascending: true })
    .limit(1)
    .returns<{ first_seen_at: string }[]>();
  if (error) throw new Error(error.message);

  const oldest = data?.[0]?.first_seen_at;
  return {
    count: count ?? 0,
    oldestDays: oldest ? Math.floor((Date.now() - Date.parse(oldest)) / DAY_MS) : 0,
  };
}

export function backlogLine(b: DigestBacklog): string {
  return b.count > 0
    ? `한글 정리 대기 ${b.count}건, 가장 오래된 것 ${b.oldestDays}일`
    : "한글 정리 대기 0건";
}
