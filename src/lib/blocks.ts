import type { Block, BlockColor, BlockSize } from "@/types/db";

/**
 * 본문 블록을 다루는 공용 규칙.
 *
 * "비어 있으면 버린다" 판정이 작성 화면·저장 API·동기화 세 곳에 흩어져 있었고,
 * 셋 다 `b.t.trim()` 만 봤다. 표 블록은 캡션(t)이 비어도 셀에 내용이 있을 수
 * 있어서 그 판정으로는 저장 직전에 조용히 사라진다. 그래서 한곳에 모았다.
 *
 * 방어적으로 쓴다: body 는 jsonb 라 무엇이든 들어 있을 수 있어서 t 를 옵셔널로 다룬다.
 */

/** 표 크기 상한. 넘치는 행·열·글자는 normalizeBlock 이 잘라 낸다. */
export const TABLE_MAX_COLS = 8;
export const TABLE_MAX_ROWS = 30;
export const TABLE_MAX_CELL_CHARS = 500;

/** 「한눈에 보기」 목록 항목 상한. 프롬프트는 2~3개를 요구한다. */
export const LIST_MAX_ITEMS = 5;

/**
 * 줄머리 글머리 기호 — `•` `·` `-` `*` `1.` `1)`. 프롬프트가 막아도 LLM 이 붙여 온다.
 * `-` `*` 와 번호는 뒤에 공백(또는 줄 끝)이 있을 때만 기호로 본다 — "-50% 비용",
 * "1.5배" 를 깎지 않으려고.
 */
const LIST_MARKER = /^(?:[•·]\s*|[-*](?:\s+|$)|\d{1,2}[.)](?:\s+|$))/;

/**
 * list 블록의 t 를 항목 배열로 편다.
 * 줄 단위로 나누고, 글머리 기호와 빈 줄을 걷어 내고, 상한에서 자른다.
 * 저장 직전(normalizeDraftBody)과 렌더(ArticleBody)가 같은 규칙을 쓴다.
 */
export function listItems(b: Block): string[] {
  return (b.t ?? "")
    .split(/\r?\n/)
    .map((line) => line.trim().replace(LIST_MARKER, "").trim())
    .filter((line) => line.length > 0)
    .slice(0, LIST_MAX_ITEMS);
}

/**
 * 「라벨: 내용」 꼴의 항목을 둘로 나눈다. 라벨이 없으면 key 가 null.
 *
 * 라벨로 보지 않는 것: 10자를 넘는 앞부분(문장 속 콜론), 숫자뿐인 앞부분("10:30"),
 * 콜론 뒤가 // 인 것("https://…").
 */
export function splitListLabel(item: string): { key: string | null; rest: string } {
  const m = /^([^:：]{1,10}?)\s*[:：]\s*(.+)$/.exec(item);
  if (!m || /^\d+$/.test(m[1].trim()) || m[2].startsWith("//")) {
    return { key: null, rest: item };
  }
  return { key: m[1].trim(), rest: m[2] };
}

function cells(b: Block): string[] {
  return (b.rows ?? []).flat();
}

/**
 * 저장·표시할 만한 내용이 있는가. 표는 셀 하나라도 채워져 있으면 true,
 * 목록은 글머리 기호를 걷어 낸 뒤 항목이 하나라도 남으면 true ("- \n- " 는 빈 것).
 */
export function blockHasContent(b: Block): boolean {
  if (b.type === "table") {
    return cells(b).some((c) => (c ?? "").trim().length > 0);
  }
  if (b.type === "list") {
    return listItems(b).length > 0;
  }
  return (b.t ?? "").trim().length > 0;
}

/** 소제목으로 볼 길이의 상한. 넘으면 문장을 통째로 굵게 쓴 것이다. */
const HEAD_MAX_CHARS = 40;

/**
 * LLM 이 낸 본문 블록을 저장할 모양으로 다듬는다.
 *
 * 스키마로 모양을 요구하지만 Gemini 는 어길 때가 있다 — t 를 빼먹거나, 없는 타입
 * ("bullets" 따위)을 만들거나, list 항목에 글머리 기호를 붙인다. LLM 의 글은 모두 이
 * 함수를 지나 저장되고 웹 · 앱은 body 를 그대로 읽으므로 여기서 거른다.
 *   - t 가 문자열이 아니면 버린다.
 *   - NUL 문자를 지운다. Postgres 가 받지 않아서 한 글자 때문에 함께 저장하던 글이 모두
 *     버려진 적이 있다.
 *   - 모르는 타입은 text 로 바꾼다 (내용은 살린다). 40자가 넘는 head 도 text 로 바꾼다.
 *   - type · t 말고 다른 속성은 떼어 낸다.
 *   - list 는 listItems 로 정리한 항목을 줄바꿈으로 다시 잇는다. 이 타입을 모르는 예전
 *     앱은 줄바꿈 문단으로 보여 주므로 저장값이 깨끗해야 한다.
 *   - 빈 블록은 필터와 같은 기준(blockHasContent)으로 버린다. 예전에는 length 만
 *     봐서, 공백만 든 블록으로 채워진 draft 가 통과해 body: [] 로 발행됐다.
 */
export function normalizeDraftBody(raw: unknown): Block[] {
  if (!Array.isArray(raw)) return [];
  const out: Block[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const { type, t } = item as { type?: unknown; t?: unknown };
    if (typeof t !== "string") continue;

    const block: Block = {
      type: type === "head" || type === "quote" || type === "list" ? type : "text",
      t: t.replaceAll("\0", "").trim(),
    };
    if (block.type === "head" && block.t.length > HEAD_MAX_CHARS) block.type = "text";
    if (block.type === "list") block.t = listItems(block).join("\n");
    if (blockHasContent(block)) out.push(block);
  }
  return out;
}

/**
 * 렌더 직전 정규화 (BlockTable).
 *
 * body 열은 제약 없는 jsonb 이고 supabase 클라이언트도 untyped 라, 어떤 모양이든
 * 들어와 있을 수 있다. 두 가지를 정리한다.
 *   - table 이 아닌 블록에 붙은 rows 를 떼어 낸다.
 *   - 들쭉날쭉한 행을 머리행 길이에 맞춘다. 안 맞추면 렌더할 때 td 개수가
 *     행마다 달라져 표가 어긋난다.
 */
export function normalizeBlock(b: Block): Block {
  if (b.type !== "table") {
    if (b.rows === undefined) return b;
    const rest = { ...b };
    delete rest.rows;
    return rest;
  }

  const raw = (b.rows ?? []).slice(0, TABLE_MAX_ROWS);
  const width = Math.min(
    Math.max(raw[0]?.length ?? 0, 1),
    TABLE_MAX_COLS,
  );
  const rows = raw.map((r) =>
    Array.from({ length: width }, (_, i) =>
      (r[i] ?? "").slice(0, TABLE_MAX_CELL_CHARS),
    ),
  );

  return { ...b, rows };
}

// ---------------------------------------------------------------------------
// 서식 → CSS 모듈 클래스
// ---------------------------------------------------------------------------

/**
 * 클래스 조회를 맵으로 하는 이유: `s[b.align]` 로 쓰면 align 이 없는 기존 행에서
 * `class="p undefined"` 가 나온다. 기본값을 가진 맵으로만 조회한다.
 *
 * 실제 클래스 이름은 blocks.module.css 가 갖고 있고, 이 파일은 키만 정한다.
 */
export const ALIGN_KEY = { left: "alignLeft", center: "alignCenter", right: "alignRight" } as const;
export const SIZE_KEY: Record<BlockSize, string> = { sm: "sizeSm", md: "sizeMd", lg: "sizeLg" };
export const COLOR_KEY: Record<BlockColor, string> = {
  default: "colorDefault",
  purple: "colorPurple",
  blue: "colorBlue",
  green: "colorGreen",
  red: "colorRed",
  yellow: "colorYellow",
  gray: "colorGray",
};

/**
 * 블록의 서식 속성을 CSS 모듈 클래스 목록으로 바꾼다.
 * 지면과 미리보기가 같은 스타일시트를 쓰므로 두 곳이 이 함수를 공유한다.
 */
export function blockFormatClass(
  b: Block,
  s: Record<string, string>,
): string {
  const out: string[] = [];
  if (b.align && b.align !== "left") out.push(s[ALIGN_KEY[b.align]]);
  if (b.size && b.size !== "md") out.push(s[SIZE_KEY[b.size]]);
  if (b.color && b.color !== "default") out.push(s[COLOR_KEY[b.color]]);
  return out.filter(Boolean).join(" ");
}
