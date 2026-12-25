import * as cheerio from "cheerio";
import type { Element } from "domhandler";
import type { Cheerio } from "cheerio";
import { isHttpUrl } from "@/lib/url";
import { capMarkdown, htmlToMarkdown } from "../html-markdown";
import { fetchJson, fetchText, HttpError, type FetchOptions } from "../http";

/**
 * GitHub REST API — 저장소 메타(토픽 · 홈페이지)와 README.
 *
 * README 를 raw 파일이 아니라 **렌더된 HTML** 로 받는 이유
 *   - 파일 이름(README.md · readme.rst · docs/README.md …)을 맞혀 보지 않아도 된다.
 *   - md · rst · adoc 이 한 가지 HTML 로 온다. 이미 있는 변환기 하나로 끝난다.
 *   - 마크다운에 섞인 생 HTML(가운데 정렬, details)을 GitHub 이 정리해 준다.
 */

const API = "https://api.github.com";

/** 저장하는 README 의 상한. 긱뉴스 본문(hada-topic.ts)과 같은 값이다. */
export const MAX_README_CHARS = 20_000;

export interface RepoMeta {
  topics: string[];
  homepage: string | null;
}

export interface Readme {
  /** 이미지뿐인 README 는 빈 문자열이 된다. */
  markdown: string;
  truncated: boolean;
}

/** `owner/name` 이나 저장소 주소에서 `owner/name` 을 뽑는다. 아니면 null. */
export function parseRepoName(input: string): string | null {
  const m = /^(?:https?:\/\/github\.com\/)?([\w.-]+\/[\w.-]+?)(?:\.git)?\/?$/.exec(input.trim());
  return m?.[1] ?? null;
}

/**
 * 토큰이 있으면 시간당 1,000회(Actions 의 GITHUB_TOKEN), 없으면 60회다.
 *
 * fetchText 는 403 을 다시 시도할 만한 것으로 본다 — 긱뉴스에서는 맞지만 GitHub 의 403 은
 * 한도 초과나 막힌 저장소라 기다려도 풀리지 않는다. 기본값으로 두면 저장소 하나에 몇 분씩
 * 붙잡히므로 재시도와 대기를 짧게 자른다.
 */
function apiOptions(accept: string): FetchOptions {
  const token = process.env.GITHUB_TOKEN;
  return {
    accept,
    delayMs: 250,
    retries: 1,
    maxBackoffMs: 5_000,
    headers: {
      "x-github-api-version": "2022-11-28",
      ...(token ? { authorization: `Bearer ${token}` } : {}),
    },
  };
}

/** 홈페이지 칸은 자유 입력이다. 스킴을 빼고 적은 것은 살리고, http(s) 가 아니면 버린다. */
function cleanHomepage(raw: string | null | undefined): string | null {
  const v = raw?.trim();
  if (!v) return null;
  const url = /^[a-z][a-z\d+.-]*:/i.test(v) ? v : `https://${v}`;
  return isHttpUrl(url) ? url : null;
}

export async function fetchRepoMeta(fullName: string): Promise<RepoMeta> {
  const repo = await fetchJson<{ topics?: string[]; homepage?: string | null }>(
    `${API}/repos/${fullName}`,
    apiOptions("application/vnd.github+json"),
  );
  return { topics: repo.topics ?? [], homepage: cleanHomepage(repo.homepage) };
}

/** README 를 마크다운으로. README 가 없는 저장소면 null. */
export async function fetchReadme(fullName: string): Promise<Readme | null> {
  let html: string;
  try {
    html = await fetchText(
      `${API}/repos/${fullName}/readme`,
      apiOptions("application/vnd.github.html+json"),
    );
  } catch (e) {
    if (e instanceof HttpError && e.status === 404) return null;
    throw e;
  }

  const { body, truncated } = capMarkdown(readmeHtmlToMarkdown(html, fullName), MAX_README_CHARS);
  return { markdown: body, truncated };
}

/**
 * 글로 옮길 수 없는 것들 — 이미지 · 동영상, 제목 옆 앵커 아이콘, 코드 복사 버튼, 체크박스.
 * 이미지를 먼저 걷으면 배지 줄도 함께 사라진다. 변환기가 글자 없는 링크를 버리기 때문이다.
 * 동영상은 파일 이름을 summary 로 단 details 로 감싸여 와서 통째로 뺀다.
 */
const NOISE_SELECTORS = [
  "img",
  "picture",
  "svg",
  "details:has(> video)",
  "video",
  "audio",
  "script",
  "style",
  "input",
  "a.anchor",
  "clipboard-copy",
  ".zeroclipboard-container",
].join(", ");

/** 배지 사이의 구분 기호만 남은 문단. */
const ONLY_SEPARATORS = /^[\s|/·•,–—-]*$/;

/**
 * GitHub 이 렌더한 README HTML → 마크다운.
 *
 * html-markdown.ts 의 규칙은 긱뉴스 본문도 쓰므로 건드리지 않고, README 에만 있는 것은
 * 여기서 DOM 을 다듬어 넘긴다.
 */
export function readmeHtmlToMarkdown(html: string, fullName: string): string {
  const $ = cheerio.load(html);
  const article = $("article.markdown-body").first() as Cheerio<Element>;
  const root = article.length > 0 ? article : ($("body") as Cheerio<Element>);

  root.find(NOISE_SELECTORS).remove();

  // summary 는 변환기가 인라인으로 보아 뒤 본문에 붙는다. 문단으로 바꾼다.
  root.find("summary").each((_, el) => {
    el.tagName = "p";
  });

  // 이미지를 걷어 내고 빈 껍데기만 남은 표 · 행 · 문단.
  root.find("table, tr").filter((_, el) => !$(el).text().trim()).remove();
  root.find("p, div").filter((_, el) => ONLY_SEPARATORS.test($(el).text())).remove();

  // 목차 링크(#install)는 파일이 아니라 저장소 첫 화면의 README 로 보낸다.
  root.find('a[href^="#"]').each((_, el) => {
    el.attribs.href = `https://github.com/${fullName}${el.attribs.href}`;
  });

  return htmlToMarkdown($, root, `https://github.com/${fullName}/blob/HEAD/`);
}
