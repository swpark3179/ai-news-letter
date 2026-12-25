import type { SupabaseClient } from "@supabase/supabase-js";
import { normalizeDraftBody } from "@/lib/blocks";
import {
  LlmError,
  REVIEW_SCHEMA,
  REVIEW_SYSTEM_PROMPT,
  TREND_BATCH_SCHEMA,
  TREND_SYSTEM_PROMPT,
  buildReviewPrompt,
  buildTrendUserPrompt,
  type DraftFix,
  type LlmProvider,
  type TrendDraftBatch,
} from "@/lib/llm";
import type { DigestQueueRow, DigestSaveResult } from "@/types/db";
import { applyFixes, type DigestDraft } from "./digest-review";
import type { TrendPreview } from "./trend";

/**
 * GitHub 한글 정리 — 모아 둔 저장소를 LLM 이 한국어 글로 쓴다.
 *
 *   1. digest_queue 에서 정리할 저장소와 재료(설명 · README 앞부분)를 읽는다.
 *   2. 글은 저장소 하나씩 따로 쓴다. 한 글자 때문에 다섯 건을 함께 잃은 적이 있고,
 *      README 끼리 섞이지도 않는다. 하루 평균 5건이라 묶어서 아낄 것도 없다.
 *   3. Gemini 가 쓴 글은 한 번 더 불러 README 와 대조하고 틀린 곳만 고친다. 검토하지 못한
 *      글은 저장하지 않고 대기 목록에 둔다.
 *   4. RPC digest_save 로 저장한다. Claude Code 스킬도 같은 함수로 저장하고, 먼저 쓴 글이
 *      남는다.
 *
 * sync_runs 에는 쓰지 않는다. 하루 빠져도 대기 목록에 남아 다음 날 이어지므로 워치독이 볼
 * 일이 아니다. 쓴 기록은 trend_items 에, 실패는 Actions 로그에 남는다.
 */

export interface DigestOptions {
  limit: number;
  /** 이 저장소 하나만 (https://github.com/owner/name) */
  url?: string | null;
  /** 이미 정리된 것을 다시 쓴다. url 이 없으면 다른 작성자가 쓴 것만 고른다. */
  redo?: boolean;
  /** 저장하지 않는다. 대기 중인 것이 모자라면 이미 정리된 것도 다시 써 본다. */
  preview?: boolean;
}

export interface DigestResult {
  /** 이번에 고른 저장소 수 */
  queued: number;
  saved: { url: string; title: string }[];
  /** 그사이 다른 쪽이 먼저 써서 저장하지 않은 것 */
  exists: string[];
  failed: { url: string; reason: string }[];
  /** 더 해도 똑같이 실패할 상황이라 중간에 멈췄다 */
  stopped: boolean;
  previews: TrendPreview[];
}

type QueueItem = Pick<
  DigestQueueRow,
  | "url"
  | "full_name"
  | "readme_status"
  | "readme_chars"
  | "ready"
  | "pending"
  | "digest_provider"
  | "digest_title"
  | "digest_deck"
  | "material"
>;

/** 그 초안만의 문제다. 다음 저장소로 넘어간다. */
class DraftRejected extends Error {}

const errText = (e: unknown) => (e instanceof Error ? e.message : String(e));

export async function readDigestQueue(
  db: SupabaseClient,
  writer: LlmProvider["name"],
  opts: DigestOptions,
): Promise<QueueItem[]> {
  let q = db
    .from("digest_queue")
    .select(
      "url, full_name, readme_status, readme_chars, ready, pending, digest_provider, digest_title, digest_deck, material",
    );

  if (opts.url) {
    const { data, error } = await q.eq("url", opts.url).returns<QueueItem[]>();
    if (error) throw new Error(`정리 대상 조회 실패: ${error.message}`);
    const repo = data?.[0];
    if (!repo) {
      throw new Error(`수집한 적 없는 저장소입니다 (대소문자까지 같아야 합니다): ${opts.url}`);
    }
    // README 를 받기 전에 쓰면 설명 한 줄짜리 글이 남고, 대기 목록으로 돌아오지 않는다.
    if (!repo.ready) {
      throw new Error(
        `아직 쓸 수 없는 저장소입니다 (README ${repo.readme_status}). ` +
          `README 를 기다리는 중이거나, 숨겼거나, 사라졌거나, 설명도 README 도 없는 경우입니다: ${opts.url}`,
      );
    }
    return [repo];
  }

  if (opts.redo) {
    // is distinct from 과 같은 뜻이다. neq 만으로는 null 이 빠진다.
    q = q
      .eq("ready", true)
      .eq("pending", false)
      .or(`digest_provider.is.null,digest_provider.neq.${writer}`);
  } else if (opts.preview) {
    q = q.eq("ready", true).order("pending", { ascending: false });
  } else {
    q = q.eq("pending", true);
  }

  const { data, error } = await q
    .order("last_seen", { ascending: false, nullsFirst: false })
    .order("priority", { ascending: true })
    .limit(opts.limit)
    .returns<QueueItem[]>();
  if (error) throw new Error(`정리 대상 조회 실패: ${error.message}`);
  return data ?? [];
}

export async function writeDigests(
  db: SupabaseClient,
  llm: LlmProvider,
  opts: DigestOptions,
): Promise<DigestResult> {
  const result: DigestResult = {
    queued: 0,
    saved: [],
    exists: [],
    failed: [],
    stopped: false,
    previews: [],
  };

  let queue = await readDigestQueue(db, llm.name, opts);
  const done = queue[0];
  if (opts.url && !done.pending && !opts.redo && !opts.preview) {
    console.log(
      `이미 정리된 저장소입니다 — ${done.digest_provider} 「${done.digest_title}」. 다시 쓰려면 --redo 를 붙입니다.`,
    );
    queue = [];
  }

  result.queued = queue.length;
  console.log(
    `한글 정리 ${queue.length}건 · ${llm.name}/${llm.model}` +
      (opts.preview ? " · [미리보기] 저장하지 않음" : ""),
  );

  let serverDown = 0;
  for (const [i, repo] of queue.entries()) {
    const at = `[${i + 1}/${queue.length}] ${repo.full_name}`;
    try {
      const written = await writeDraft(llm, repo);
      // OpenAI 는 부를 때마다 돈이 들어 검토하지 않는다. 손으로 돌릴 때만 쓴다.
      const { draft, applied, ignored } =
        llm.name === "gemini"
          ? await reviewDraft(llm, repo, written)
          : { draft: written, applied: [], ignored: [] };
      serverDown = 0;

      if (opts.preview) {
        result.previews.push({
          sourceUrl: repo.url,
          source: "github",
          sourceLabel: `README ${repo.readme_chars.toLocaleString()}자`,
          ...draft,
          fixes: applied,
          previous: repo.digest_title ? { title: repo.digest_title, deck: repo.digest_deck } : null,
        });
        console.log(`${at} — ${draft.title}`);
        logReview(applied, ignored);
        continue;
      }

      const saved = await saveDigest(db, repo.url, draft, llm, !!opts.redo);
      if (saved.saved) {
        result.saved.push({ url: repo.url, title: draft.title });
        console.log(`${at} — ${draft.title}`);
        logReview(applied, ignored);
      } else {
        result.exists.push(repo.url);
        console.log(`${at} — 그사이 ${saved.provider} 가 먼저 썼습니다. 그 글을 둡니다`);
      }
    } catch (e) {
      result.failed.push({ url: repo.url, reason: errText(e) });
      console.log(`${at} — 실패: ${errText(e)}`);

      serverDown = e instanceof LlmError && (e.status === 0 || (e.status ?? 0) >= 500) ? serverDown + 1 : 0;
      if (shouldStop(e) || serverDown >= 2) {
        result.stopped = true;
        const left = queue.length - i - 1;
        if (left > 0) console.log(`계속해도 같은 이유로 실패하므로 남은 ${left}건을 두고 멈춥니다`);
        break;
      }
    }
  }

  return result;
}

/**
 * 다음 저장소로 넘어가도 똑같이 실패할 오류인가.
 *
 * 한도 · 인증(401 · 403 · 429)과 DB 문제만 바로 멈춘다. 안전 필터에 걸리거나 형식이 틀린
 * 글까지 멈춤으로 세면, 늘 실패하는 저장소 몇 개가 순위표 위쪽에 있는 동안 그 아래가
 * 매일 굶는다.
 *
 * 5xx 와 응답이 아예 없던 것(status 0)은 여기서 고르지 않는다. 잠깐의 과부하나 그 글에서만
 * 나는 오류일 수 있어, 연달아 두 번일 때 서버가 멈춘 것으로 보고 멈춘다.
 */
function shouldStop(e: unknown): boolean {
  if (e instanceof LlmError) {
    const s = e.status ?? 0;
    return s === 401 || s === 403 || s === 429;
  }
  return !(e instanceof DraftRejected);
}

async function writeDraft(llm: LlmProvider, repo: QueueItem): Promise<DigestDraft> {
  const res = await llm.generateJson<TrendDraftBatch>({
    system: TREND_SYSTEM_PROMPT,
    user: buildTrendUserPrompt([
      { index: 0, source: "github", sourceLabel: "GitHub", url: repo.url, context: repo.material },
    ]),
    schema: TREND_BATCH_SCHEMA,
  });

  // Gemini 는 스키마를 어길 때가 있다. 무엇이 와도 여기서 모양을 맞춘다.
  const raw = res?.articles?.[0];
  const draft: DigestDraft = {
    title: cleanLine(raw?.title),
    deck: cleanLine(raw?.deck),
    body: normalizeDraftBody(raw?.body),
    tags: Array.isArray(raw?.tags) ? raw.tags.map(cleanLine).filter(Boolean).slice(0, 4) : [],
  };
  if (!draft.title || draft.body.length === 0) throw new DraftRejected("글이 비어 있습니다");
  return draft;
}

async function reviewDraft(llm: LlmProvider, repo: QueueItem, draft: DigestDraft) {
  const res = await llm.generateJson<{ fixes: DraftFix[] }>({
    system: REVIEW_SYSTEM_PROMPT,
    user: buildReviewPrompt({
      context: repo.material,
      title: draft.title,
      deck: draft.deck,
      body: draft.body,
    }),
    schema: REVIEW_SCHEMA,
    // 줄마다 근거를 옮겨 적고 생각도 길게 하므로 상한을 넉넉히 둔다. 잘리면 글을 버린다.
    maxOutputTokens: 32768,
    thinkHard: true,
  });

  if (!Array.isArray(res?.fixes)) throw new DraftRejected("검토 결과를 읽을 수 없습니다");
  // 목록 항목을 잇는 줄바꿈이 wrong 에 들어올 수 있어 cleanLine 을 쓰지 않는다.
  // 줄 번호는 빼라고 해도 붙여 올 때가 있다.
  const text = (v: unknown) =>
    typeof v === "string" ? v.replaceAll("\0", "").trim().replace(/^\[\d+\]\s*/, "") : "";
  const fixes = res.fixes
    // fixed 가 빠진 것을 빈 문자열로 읽으면 멀쩡한 말을 지운다.
    .filter((f) => typeof f?.wrong === "string" && typeof f.fixed === "string")
    .map((f) => ({ wrong: text(f.wrong), why: text(f.why), fixed: text(f.fixed) }));
  return applyFixes(draft, fixes, repo.material);
}

/** 고친 것은 모두 남긴다. 검토가 글을 망치는지는 이 기록으로만 알 수 있다. */
function logReview(applied: DraftFix[], ignored: { fix: DraftFix; reason: string }[]) {
  for (const f of applied) console.log(`    고침 ${fixLine(f)}`);
  for (const { fix, reason } of ignored) console.log(`    안 고침(${reason}) ${fixLine(fix)}`);
}

export function fixLine(f: DraftFix): string {
  return cleanLine(`「${f.wrong}」 → ${f.fixed ? `「${f.fixed}」` : "지움"} · ${f.why}`);
}

/** NUL 을 지우는 이유는 normalizeDraftBody 와 같다 — Postgres 가 받지 않는다. */
function cleanLine(v: unknown): string {
  return typeof v === "string" ? v.replaceAll("\0", "").replace(/\s+/g, " ").trim() : "";
}

async function saveDigest(
  db: SupabaseClient,
  url: string,
  draft: DigestDraft,
  llm: LlmProvider,
  overwrite: boolean,
): Promise<DigestSaveResult> {
  const { data, error } = await db.rpc("digest_save", {
    p_url: url,
    p_draft: draft,
    p_provider: llm.name,
    p_model: llm.model,
    p_overwrite: overwrite,
  });
  if (error) {
    // P0001 은 digest_save 가 낸 예외(형식 검사), 22xxx 는 값이 틀린 것, PGRST102 는 글에 깨진
    // 글자가 있어 요청을 읽지 못한 것이다. 셋 다 이 글만의 문제고, 나머지(권한 · 연결 · 함수
    // 없음)는 다음 글에서도 똑같이 난다.
    if (/^(P0001|22...|PGRST102)$/.test(error.code)) throw new DraftRejected(error.message);
    throw new Error(`저장 실패: ${error.message}`);
  }
  return data as DigestSaveResult;
}
