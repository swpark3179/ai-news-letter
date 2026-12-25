import { normalizeDraftBody } from "@/lib/blocks";
import type { DraftFix } from "@/lib/llm";
import type { Block } from "@/types/db";

/**
 * 검토에서 나온 「틀린 말 → 고친 말」 을 초안에 적용한다.
 *
 * 모델에게 글을 다시 쓰게 하지 않고 바꿀 곳만 받는 이유: 다시 쓰면 멀쩡한 문장까지 바뀌고
 * 새 실수가 섞인다. 바꾸는 일을 여기서 하면 고친 곳이 그대로 로그에 남는다.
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

/** 도입 문단과 소제목 · 문단 한 묶음. 이보다 적게 남으면 지우지 않는다. */
const BODY_MIN_BLOCKS = 3;

export function applyFixes(draft: DigestDraft, fixes: DraftFix[], material: string): ReviewedDraft {
  let texts = [draft.title, draft.deck, ...draft.body.map((b) => b.t ?? "")];
  const known = numbersIn([material, ...texts].join("\n"));
  const applied: DraftFix[] = [];
  const ignored: ReviewedDraft["ignored"] = [];

  for (const fix of fixes) {
    const next = texts.map((t) => tidy(t.replaceAll(fix.wrong, () => fix.fixed)));
    const reason =
      fix.wrong.length < WRONG_MIN_CHARS ? "너무 짧다"
      : fix.wrong === fix.fixed ? "바뀐 것이 없다"
      : !texts.some((t) => t.includes(fix.wrong)) ? "초안에 없는 말이다"
      : !next[0] || !next[1] ? "제목이나 요약이 빈다"
      : withBody(draft, next).length < Math.min(BODY_MIN_BLOCKS, withBody(draft, texts).length) ? "남는 글이 너무 적다"
      : [...numbersIn(fix.fixed)].some((n) => !known.has(n)) ? "README 에 없는 숫자다"
      : null;
    if (reason) {
      ignored.push({ fix, reason });
      continue;
    }
    texts = next;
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

/** 고친 글로 본문을 다시 만든다. 문단이 통째로 비면 남은 소제목도 뺀다. */
function withBody(draft: DigestDraft, texts: string[]): Block[] {
  const body = normalizeDraftBody(draft.body.map((b, i) => ({ ...b, t: texts[i + 2] })));
  return body.filter((b, i) => b.type !== "head" || (body[i + 1] && body[i + 1].type !== "head"));
}

/** 문장을 지운 자리에 남는 겹친 칸을 정리한다. 줄바꿈은 목록의 구분자라 건드리지 않는다. */
function tidy(t: string): string {
  return t.replace(/[ \t]{2,}/g, " ").replace(/[ \t]+$/gm, "").trim();
}

function numbersIn(t: string): Set<string> {
  return new Set((t.match(/\d[\d.,]*/g) ?? []).map((n) => n.replaceAll(",", "").replace(/\.+$/, "")));
}
