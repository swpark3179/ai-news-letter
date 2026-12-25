import * as cheerio from "cheerio";
import { fetchText } from "../http";

/**
 * GitHub Trending.
 *
 * 공식 API 가 없어 https://github.com/trending 을 파싱한다.
 * daily / weekly / monthly 는 서로 다른 순위표라 합치지 않고 하나씩 돌려준다.
 */

export type TrendingPeriod = "daily" | "weekly" | "monthly";

export const TRENDING_PERIODS: TrendingPeriod[] = ["daily", "weekly", "monthly"];

export interface TrendingRepo {
  /** 페이지에 놓인 순서. 1부터 센다. */
  rank: number;
  /** https://github.com/{owner}/{repo} */
  url: string;
  fullName: string;
  description: string | null;
  language: string | null;
  /** 누적 별 수. 못 읽었으면 null — 0 으로 적으면 DB 의 멀쩡한 값을 덮는다. */
  stars: number | null;
  /** 기간 동안 받은 별. 못 읽었으면 null — 누적으로 대신하면 "오늘 4만 개" 가 된다. */
  starsInPeriod: number | null;
}

export class EmptyBoardError extends Error {
  constructor(url: string) {
    super(
      `순위표에서 저장소를 하나도 찾지 못했습니다 — ${url}\n` +
        `마크업(article.Box-row)이 바뀌었거나 요청이 막혔을 수 있습니다.`,
    );
    this.name = "EmptyBoardError";
  }
}

function parseNum(s: string): number | null {
  const digits = s.replace(/[^\d]/g, "");
  return digits ? Number(digits) : null;
}

export function parseTrendingHtml(html: string): TrendingRepo[] {
  const $ = cheerio.load(html);
  const out: TrendingRepo[] = [];

  $("article.Box-row").each((_, el) => {
    const row = $(el);

    // DB 의 github_repos.url 검사와 같은 모양만 받는다. 이상한 주소 하나가 섞이면
    // 보드 전체의 저장이 거부된다.
    const href = row.find("h2 a").first().attr("href")?.trim() ?? "";
    const fullName = /^\/([\w.-]+\/[\w.-]+)$/.exec(href)?.[1];
    if (!fullName) return;

    out.push({
      rank: out.length + 1,
      url: `https://github.com/${fullName}`,
      fullName,
      description: row.find("p").first().text().trim() || null,
      language: row.find('[itemprop="programmingLanguage"]').first().text().trim() || null,
      stars: parseNum(row.find('a[href$="/stargazers"]').first().text()),
      // "4,812 stars this week" 형태의 우측 텍스트
      starsInPeriod: parseNum(row.find("span.d-inline-block.float-sm-right").first().text()),
    });
  });

  return out;
}

/**
 * 순위표 하나를 받는다.
 *
 * 0행이면 실패다. "오늘은 순위가 없다" 는 날은 실측에 없었고(217회 최소 8행), 셀렉터가
 * 깨진 것과 구분되지 않는다. 별 수가 대부분 비어도 같은 이유로 실패다.
 */
export async function fetchTrending(period: TrendingPeriod): Promise<TrendingRepo[]> {
  const url = `https://github.com/trending?since=${period}`;
  const repos = parseTrendingHtml(await fetchText(url, { delayMs: 800 }));

  if (repos.length === 0) throw new EmptyBoardError(url);

  const blind = repos.filter((r) => r.stars === null).length;
  if (blind > repos.length / 2) {
    throw new Error(
      `${repos.length}행 중 ${blind}행에서 별 수를 읽지 못했습니다 — ${url}\n` +
        `별 링크(a[href$="/stargazers"])의 마크업이 바뀌었을 수 있습니다.`,
    );
  }

  return repos;
}
