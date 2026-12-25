import type { CategoryKey, SourceKind, TrendSource } from "@/types/db";

/**
 * 디자인 원본(AI 뉴스레터.dc.html)의 SECTIONS / SRC 상수를 옮긴 것.
 * 화면 여러 곳에서 같은 라벨과 색을 써야 하므로 한 곳에 모은다.
 */

// ---------------------------------------------------------------------------
// 출처 배지 (원본 1378~1383행)
// ---------------------------------------------------------------------------

export interface SourceStyle {
  tag: string;
  bg: string;
  fg: string;
  label: string;
}

export const SRC: Record<SourceKind, SourceStyle> = {
  gh: {
    tag: "GITHUB",
    bg: "var(--gray-100)",
    fg: "var(--gray-800)",
    label: "GitHub Trending",
  },
  hn: {
    tag: "HN",
    bg: "var(--yellow-50)",
    fg: "var(--yellow-800)",
    label: "Hacker News",
  },
  ax: {
    tag: "ARXIV",
    bg: "var(--red-50)",
    fg: "var(--red-700)",
    label: "arXiv",
  },
  gk: {
    tag: "GEEKNEWS",
    bg: "var(--blue-50)",
    fg: "var(--blue-800)",
    label: "긱뉴스",
  },
  sh: {
    tag: "SHOW",
    bg: "var(--green-50)",
    fg: "var(--green-700)",
    label: "쇼케이스",
  },
};

/** trend_items.source(DB 값) → 배지 키 */
export const TREND_SOURCE_TO_KIND: Record<TrendSource, SourceKind> = {
  github: "gh",
  hn: "hn",
  arxiv: "ax",
  geeknews: "gk",
};

export function sourceStyleOf(source: TrendSource): SourceStyle {
  return SRC[TREND_SOURCE_TO_KIND[source]];
}

// ---------------------------------------------------------------------------
// 카테고리 — 앱의 탭과 같은 세 갈래 + 수집을 멈춘 둘
// ---------------------------------------------------------------------------

export interface CategoryDef {
  key: CategoryKey;
  ko: string;
  en: string;
  note: string;
  badge: SourceStyle;
  /** 트렌드 카테고리면 trend_items.source 값, 긱뉴스 · 쇼케이스는 null */
  trendSource: TrendSource | null;
  /**
   * 수집을 멈춘 카테고리 (supabase 0024, app_settings.trend_sources). 메뉴 · 1면 · 검색에서는
   * 빠지지만 목록과 옛 글 주소는 계속 열린다 — 북마크가 404 가 되지 않게.
   * 다시 켜려면 수집 스위치를 켜고 이 표시를 지운 뒤 NAV_ITEMS 에 되돌린다.
   */
  retired?: true;
}

export const CATEGORIES: readonly CategoryDef[] = [
  {
    key: "geek",
    ko: "긱뉴스",
    en: "GeekNews",
    note: "news.hada.io 에 올라온 글 — 매일 07:00 · 11:30 수집, 본문까지 이 사이트에서 읽는다",
    badge: SRC.gk,
    trendSource: null,
  },
  {
    key: "show",
    ko: "쇼케이스",
    en: "Show GN",
    note: "news.hada.io/show — 직접 만든 것을 소개하는 글",
    badge: SRC.sh,
    trendSource: null,
  },
  {
    key: "github",
    ko: "GitHub",
    en: "GitHub Trending",
    note: "GitHub Trending 에 오른 저장소 — 처음 오른 날로 묶는다. AI 가 한국어로 정리한 것은 이 사이트에서 읽는다",
    badge: SRC.gh,
    trendSource: "github",
  },
  {
    key: "hn",
    ko: "Hacker News",
    en: "Hacker News",
    note: "수집을 멈췄다 — 그동안 모은 글만 남아 있다",
    badge: SRC.hn,
    trendSource: "hn",
    retired: true,
  },
  {
    key: "arxiv",
    ko: "arXiv",
    en: "arXiv",
    note: "수집을 멈췄다 — 그동안 모은 글만 남아 있다",
    badge: SRC.ax,
    trendSource: "arxiv",
    retired: true,
  },
] as const;

/** 지금 수집하는 카테고리 — 1면 · 탭 · 검색이 쓴다 */
export const ACTIVE_CATEGORIES: readonly CategoryDef[] = CATEGORIES.filter((c) => !c.retired);

export const CATEGORY_MAP: Record<CategoryKey, CategoryDef> = Object.fromEntries(
  CATEGORIES.map((c) => [c.key, c]),
) as Record<CategoryKey, CategoryDef>;

export function isCategoryKey(v: string): v is CategoryKey {
  return CATEGORIES.some((c) => c.key === v);
}

/** 트렌드 항목이 속한 카테고리. trend_items.source 가 geeknews 인 행은 긱뉴스로 보낸다. */
export function categoryOfTrend(source: TrendSource): CategoryKey {
  return source === "geeknews" ? "geek" : source;
}

// ---------------------------------------------------------------------------
// 헤더 내비게이션 (원본 1898~1905행)
// ---------------------------------------------------------------------------

export interface NavItem {
  label: string;
  href: string;
  /** 활성 판정에 쓰는 경로 접두사들 — 목록과 그 상세가 같은 탭에 불이 들어온다 */
  match: readonly string[];
}

export const NAV_ITEMS: readonly NavItem[] = [
  { label: "1면", href: "/", match: ["/"] },
  { label: "긱뉴스", href: "/sections/geek", match: ["/sections/geek", "/articles/geek"] },
  { label: "쇼케이스", href: "/sections/show", match: ["/sections/show", "/articles/show"] },
  { label: "GitHub", href: "/sections/github", match: ["/sections/github"] },
] as const;
