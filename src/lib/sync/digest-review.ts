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

/** 근거 표시. 지시문의 "(README 기준)" · "(저자 보고)" · "(댓글 의견)" */
const BASIS_TAG = String.raw`\s*\((?:README|저자|댓글)[^()]*\)`;

export function applyFixes(draft: DigestDraft, fixes: DraftFix[], material: string): ReviewedDraft {
  // 소제목은 정해진 틀이라 비워 두고 건드리지 않는다.
  const texts = [draft.title, draft.deck, ...draft.body.map((b) => (b.type === "head" ? "" : (b.t ?? "")))];
  const known = amountsIn([material, ...texts].join("\n"));
  EN_COUNTS.forEach((w, i) => new RegExp(`\\b${w}\\b`, "i").test(material) && known.add(i + 1));

  const accepted: DraftFix[] = [];
  const ignored: ReviewedDraft["ignored"] = [];
  for (const fix of fixes) {
    const reason = refuse(draft, texts, fix, accepted, known);
    if (reason) ignored.push({ fix, reason });
    else accepted.push(fix);
  }

  const done = replaceAll(texts, accepted);
  const applied = accepted.filter((f) => done.used.has(f.wrong));
  for (const fix of accepted) {
    if (!done.used.has(fix.wrong)) ignored.push({ fix, reason: "다른 고침과 겹친다" });
  }
  return {
    draft: {
      ...draft,
      title: done.texts[0].replace(/\s+/g, " "),
      deck: done.texts[1].replace(/\s+/g, " "),
      body: withBody(draft, done.texts),
    },
    applied,
    ignored,
  };
}

/** 적용하지 않을 이유. 적용해도 되면 null. */
function refuse(
  draft: DigestDraft,
  texts: string[],
  fix: DraftFix,
  accepted: DraftFix[],
  known: Set<number>,
): string | null {
  const { wrong, fixed } = fix;
  if (wrong.length < WRONG_MIN_CHARS) return "너무 짧다";
  if (wrong === fixed) return "바뀐 것이 없다";
  if (accepted.some((f) => f.wrong === wrong)) return "이미 고친 말이다";
  const pattern = new RegExp(literal(wrong));
  const hits = texts.flatMap((t, i) => (pattern.test(t) ? [i] : []));
  if (hits.length === 0) return "초안에 없는 말이다";
  if (withoutBasis(wrong) === withoutBasis(fixed)) return "근거 표시는 둔다";

  if (!fixed) {
    // 제목 · 요약 · 첫 문단 · 목록이 빠지면 무엇인지 알 수 없는 글이 된다.
    if (hits.some((i) => i <= 2 || draft.body[i - 2].type === "list")) return "지울 수 없는 자리다";
    const left = withBody(draft, replaceAll(texts, [...accepted, fix]).texts).length;
    if (left < Math.min(BODY_MIN_BLOCKS, draft.body.length)) return "남는 글이 너무 적다";
    return null;
  }
  if (changeLength(wrong, fixed) > CHANGE_MAX_CHARS) return "문장을 새로 썼다";
  if ([...amountsIn(fixed)].some((n) => !known.has(n))) return "README 에 없는 숫자다";
  return null;
}

/**
 * 원래 글을 한 번만 훑으며 모두 바꾼다. 하나씩 차례로 바꾸면 앞에서 고친 말을 뒤에서 또 고치고,
 * 이미 맞게 쓴 자리까지 바꿔 "음성 음성 위성" 이 된다. 그래서 고친 말도 함께 찾아 그대로 둔다.
 */
function replaceAll(texts: string[], fixes: DraftFix[]): { texts: string[]; used: Set<string> } {
  const used = new Set<string>();
  if (fixes.length === 0) return { texts, used };
  const parts = [
    // 문장을 지울 때는 뒤에 남을 마침표와 근거 표시도 함께 지운다.
    ...fixes.map((fix) => ({ find: fix.wrong, end: fix.fixed ? "" : `\\.?(?:${BASIS_TAG}\\.?)?`, fix })),
    ...fixes.filter((f) => f.fixed).map((f) => ({ find: f.fixed, end: "", fix: null })),
  ].sort((a, b) => b.find.length - a.find.length); // 같은 자리에서는 긴 것부터 맞춘다
  const pattern = new RegExp(parts.map((p) => `(${literal(p.find)}${p.end})`).join("|"), "g");

  const out = texts.map((t) => {
    const next = t.replace(pattern, (m: string, ...groups: unknown[]) => {
      const fix = parts[groups.findIndex((g) => g !== undefined)].fix;
      if (!fix) return m;
      used.add(fix.wrong);
      return fix.fixed;
    });
    return next === t ? t : tidy(next);
  });
  return { texts: out, used };
}

/** 글자 그대로 찾는다. 영문과 숫자는 더 긴 낱말이나 숫자의 일부이면 맞추지 않는다. */
function literal(t: string): string {
  const left = /^[A-Za-z0-9]/.test(t) ? String.raw`(?<![A-Za-z0-9]|\d[.,])` : "";
  const right = /[A-Za-z0-9]$/.test(t) ? String.raw`(?![A-Za-z0-9]|[.,]\d)` : "";
  return left + t.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + right;
}

function withoutBasis(t: string): string {
  return t.replace(new RegExp(BASIS_TAG, "g"), "").trim();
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
  const [a, b] = [before, after].map((t) => withoutBasis(t).split(/\s+/));
  // 순서대로 남은 어절의 글자 수가 가장 큰 짝짓기 (최장 공통 부분열)
  let row = new Array<number>(b.length + 1).fill(0);
  for (const w of a) {
    const next = [0];
    b.forEach((v, i) => next.push(w === v ? row[i] + size([w]) : Math.max(row[i + 1], next[i])));
    row = next;
  }
  return Math.max(size(a), size(b)) - row[b.length];
}

/** 문장부호는 빼고, 영문 낱말은 길이와 상관없이 두 글자로 친다. 옮기기 어려운 용어는 영문이 낫다. */
function size(words: string[]): number {
  return words.join(" ").replace(/[A-Za-z]+/g, "aa").replace(/[^가-힣A-Za-z0-9]/g, "").length;
}

const EN_COUNTS = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"];

const UNITS: Record<string, number> = {
  천: 1e3, 만: 1e4, 십만: 1e5, 백만: 1e6, 천만: 1e7, 억: 1e8, 십억: 1e9, 백억: 1e10, 천억: 1e11,
  k: 1e3, thousand: 1e3, m: 1e6, million: 1e6, b: 1e9, billion: 1e9,
};

/** "60 million" 과 "6천만" 을 같은 수로 본다. */
function amountsIn(t: string): Set<number> {
  const out = new Set<number>();
  const re = /(\d[\d,]*(?:\.\d+)*)(?:\s*([십백천]?[만억]|천|thousand|million|billion|[kmb](?![a-z])))?/gi;
  for (const [, digits, unit] of t.matchAll(re)) {
    // 3.11.5 같은 버전은 숫자로 읽히지 않는다. 점을 뺀 값으로 견준다.
    const plain = digits.replaceAll(",", "");
    const n = plain.split(".").length > 2 ? Number(plain.replaceAll(".", "")) : Number(plain);
    out.add(unit ? Math.round(n * UNITS[unit.toLowerCase()]) : n);
  }
  return out;
}
