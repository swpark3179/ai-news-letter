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
      // 문단이 통째로 사라지면 소제목만 남는다.
      : next.some((t, i) => !t && texts[i]) ? "지우면 자리가 빈다"
      : [...numbersIn(fix.fixed)].some((n) => !known.has(n)) ? "README 에 없는 숫자다"
      : null;
    if (reason) {
      ignored.push({ fix, reason });
      continue;
    }
    texts = next;
    applied.push(fix);
  }

  const [title, deck, ...body] = texts;
  return {
    draft: {
      ...draft,
      title: title.replace(/\s+/g, " "),
      deck: deck.replace(/\s+/g, " "),
      body: normalizeDraftBody(draft.body.map((b, i) => ({ ...b, t: body[i] }))),
    },
    applied,
    ignored,
  };
}

/** 문장을 지운 자리에 남는 겹친 칸을 정리한다. 줄바꿈은 목록의 구분자라 건드리지 않는다. */
function tidy(t: string): string {
  return t.replace(/[ \t]{2,}/g, " ").replace(/[ \t]+$/gm, "").trim();
}

function numbersIn(t: string): Set<string> {
  return new Set((t.match(/\d[\d.,]*/g) ?? []).map((n) => n.replaceAll(",", "").replace(/\.+$/, "")));
}
