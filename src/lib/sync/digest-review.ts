import { normalizeDraftBody } from "@/lib/blocks";
import type { DraftFix } from "@/lib/llm";
import type { Block } from "@/types/db";

/**
 * 검토에서 나온 「틀린 말 → 고친 말」 을 초안에 적용한다.
 *
 * 모델에게 글을 다시 쓰게 하지 않고 바꿀 곳만 받는 이유: 다시 쓰면 멀쩡한 문장까지 바뀌고
 * 새 실수가 섞인다. 바꾸는 일을 여기서 하면 고친 곳이 그대로 로그에 남는다.
 *
 * 지시문만으로는 지켜지지 않는 것이 있어 여기서 한 번 더 막는다. 소제목과 「쓸 곳」 을
 * 원문에 없다며 지웠고, 문장을 새로 쓰면서 제목에 오타를 넣기도 했다.
 */

export interface DigestDraft {
  title: string;
  deck: string;
  body: Block[];
  tags: string[];
}

export interface ReviewedDraft {
  draft: DigestDraft;
  applied: DraftFix[];
  /** 적용하지 않은 것과 그 이유 */
  ignored: { fix: DraftFix; reason: string }[];
}

/** 이보다 짧으면 다른 낱말 속까지 바꾼다. */
const WRONG_MIN_CHARS = 2;

/** 고침 하나가 바꿀 수 있는 글자 수. 이보다 많으면 고친 것이 아니라 새로 쓴 것이다. */
const CHANGE_MAX_CHARS = 12;

/** 도입 문단과 소제목 · 문단 한 묶음. 이보다 적게 남으면 지우지 않는다. */
const BODY_MIN_BLOCKS = 3;

const BASIS_TAG = /\s*\((?:README|저자|댓글)[^()]*\)/g;

export function applyFixes(draft: DigestDraft, fixes: DraftFix[], material: string): ReviewedDraft {
  // 소제목은 정해진 틀이라 비워 두고 건드리지 않는다.
  let texts = [draft.title, draft.deck, ...draft.body.map((b) => (b.type === "head" ? "" : (b.t ?? "")))];
  const known = amountsIn([material, ...texts].join("\n"));
  const applied: DraftFix[] = [];
  const ignored: ReviewedDraft["ignored"] = [];

  for (const fix of fixes) {
    const reason = refuse(draft, texts, fix, known);
    if (reason) {
      ignored.push({ fix, reason });
      continue;
    }
    texts = replaceIn(texts, fix);
    applied.push(fix);
  }

  return {
    draft: {
      ...draft,
      title: texts[0].replace(/\s+/g, " "),
      deck: texts[1].replace(/\s+/g, " "),
      body: withBody(draft, texts),
    },
    applied,
    ignored,
  };
}

/** 적용하지 않을 이유. 적용해도 되면 null. */
function refuse(draft: DigestDraft, texts: string[], fix: DraftFix, known: Set<number>): string | null {
  const { wrong, fixed } = fix;
  if (wrong.length < WRONG_MIN_CHARS) return "너무 짧다";
  if (wrong === fixed) return "바뀐 것이 없다";
  const hits = texts.flatMap((t, i) => (t.includes(wrong) ? [i] : []));
  if (hits.length === 0) return "초안에 없는 말이다";
  if (wrong.replace(BASIS_TAG, "").trim() === fixed.replace(BASIS_TAG, "").trim()) return "근거 표시는 둔다";

  if (!fixed) {
    // 제목 · 요약 · 첫 문단 · 목록이 빠지면 무엇인지 알 수 없는 글이 된다.
    if (hits.some((i) => i <= 2 || draft.body[i - 2].type !== "text")) return "지울 수 없는 자리다";
    const left = withBody(draft, replaceIn(texts, fix)).length;
    if (left < Math.min(BODY_MIN_BLOCKS, withBody(draft, texts).length)) return "남는 글이 너무 적다";
    return null;
  }
  if (changeLength(wrong, fixed) > CHANGE_MAX_CHARS) return "문장을 새로 썼다";
  if ([...amountsIn(fixed)].some((n) => !known.has(n))) return "README 에 없는 숫자다";
  return null;
}

function replaceIn(texts: string[], fix: DraftFix): string[] {
  return texts.map((t) => (t.includes(fix.wrong) ? tidy(t.replaceAll(fix.wrong, () => fix.fixed)) : t));
}

/** 고친 글로 본문을 다시 만든다. 문단이 통째로 비면 남은 소제목도 뺀다. */
function withBody(draft: DigestDraft, texts: string[]): Block[] {
  const body = normalizeDraftBody(
    draft.body.map((b, i) => (b.type === "head" ? b : { ...b, t: texts[i + 2] })),
  );
  return body.filter((b, i) => b.type !== "head" || (body[i + 1] && body[i + 1].type !== "head"));
}

/** 문장을 지운 자리에 남는 겹친 칸을 정리한다. 줄바꿈은 목록의 구분자라 건드리지 않는다. */
function tidy(t: string): string {
  return t.replace(/[ \t]{2,}/g, " ").replace(/[ \t]+$/gm, "").trim();
}

/** 실제로 바뀐 어절의 글자 수. 빠진 쪽과 들어온 쪽 가운데 긴 쪽. */
function changeLength(before: string, after: string): number {
  const [a, b] = [before, after].map((t) => t.replace(BASIS_TAG, "").split(/\s+/));
  // 순서대로 남은 어절의 글자 수가 가장 큰 짝짓기 (최장 공통 부분열)
  let row = new Array<number>(b.length + 1).fill(0);
  for (const w of a) {
    const next = [0];
    b.forEach((v, i) => next.push(w === v ? row[i] + w.length : Math.max(row[i + 1], next[i])));
    row = next;
  }
  const size = (words: string[]) => words.join("").length;
  return Math.max(size(a), size(b)) - row[b.length];
}

const UNITS: Record<string, number> = {
  천: 1e3, 만: 1e4, 십만: 1e5, 백만: 1e6, 천만: 1e7, 억: 1e8,
  k: 1e3, thousand: 1e3, m: 1e6, million: 1e6, b: 1e9, billion: 1e9,
};

/** "60 million" 과 "6천만" 을 같은 수로 본다. */
function amountsIn(t: string): Set<number> {
  const out = new Set<number>();
  const re = /(\d[\d,]*(?:\.\d+)*)(?:\s*(십만|백만|천만|천|만|억|thousand|million|billion|[kmb](?![a-z])))?/gi;
  for (const [, digits, unit] of t.matchAll(re)) {
    // 3.11.5 같은 버전은 숫자로 읽히지 않는다. 점을 뺀 값으로 견준다.
    const plain = digits.replaceAll(",", "");
    const n = plain.split(".").length > 2 ? Number(plain.replaceAll(".", "")) : Number(plain);
    out.add(unit ? Math.round(n * UNITS[unit.toLowerCase()]) : n);
  }
  return out;
}
