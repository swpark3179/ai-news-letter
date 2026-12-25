import { createAdminClient } from "@/lib/supabase/admin-client";
import { DEFAULT_README_BUDGET, backlogLine, readmeLine, syncGithub } from "@/lib/sync/github";
import { fetchReadme, fetchRepoMeta, parseRepoName } from "@/lib/sync/sources/github-api";
import { TRENDING_PERIODS, type TrendingPeriod } from "@/lib/sync/sources/github-trending";
import { fail, parseArgs, requireSupabaseEnv, stepSummary } from "./cli";

/**
 * GitHub 트렌딩 동기화 CLI.
 *
 *   npm run sync:github                          보드 저장 + README 40건
 *   npm run sync:github -- --dry-run --limit=3   받아 보기만 하고 저장하지 않음
 *   npm run sync:github -- --only=daily          기간 하나만
 *   npm run sync:github -- --url=https://github.com/owner/name
 *       진단 모드. 저장소 하나의 메타와 README 를 어떻게 바꾸는지 그대로 보여 준다.
 *       DB 도 Supabase 환경변수도 필요 없다.
 */

const HELP = `
GitHub 트렌딩 동기화 (LLM 미사용)

  --dry-run            저장하지 않고 받은 결과만 출력
  --limit=N            README 를 받을 최대 저장소 수
                       (기본 GITHUB_README_MAX_PER_RUN 또는 ${DEFAULT_README_BUDGET}, 0 이면 순위만)
  --only=daily,weekly  받을 기간 (${TRENDING_PERIODS.join(", ")})
  --url=<저장소>       저장소 하나를 진단한다 (DB 불필요, owner/name 도 됨)

GITHUB_TOKEN 이 없으면 API 한도가 시간당 60회라 README 를 10건까지만 받습니다.
`;

async function probe(input: string): Promise<void> {
  const fullName = parseRepoName(input);
  if (!fullName) {
    console.error(`GitHub 저장소 주소가 아닙니다: ${input}`);
    process.exit(1);
  }

  console.log(`\n▸ https://github.com/${fullName}\n`);

  const meta = await fetchRepoMeta(fullName);
  console.log(`토픽     ${meta.topics.join(", ") || "(없음)"}`);
  console.log(`홈페이지 ${meta.homepage ?? "(없음)"}`);

  const readme = await fetchReadme(fullName);
  if (!readme) {
    console.log("README   none — README 가 없는 저장소입니다\n");
    return;
  }
  console.log(
    `README   ${readme.markdown ? "ok" : "none — 이미지뿐입니다"} · ` +
      `${readme.markdown.length.toLocaleString()}자${readme.truncated ? " (잘림)" : ""}`,
  );
  console.log("\n──────── 마크다운 ────────");
  console.log(readme.markdown || "(비어 있음)");
  console.log("──────────────────────────\n");
}

async function main() {
  const args = parseArgs();

  if (args.help) {
    console.log(HELP);
    return;
  }

  // 진단 모드가 먼저다 — Supabase 없이도 돌아야 한다.
  if (args.url !== null) {
    await probe(args.url);
    return;
  }

  // 잘못된 값은 멈춘다. 오타 난 기간을 조용히 버리면 보드 하나가 빠진 채 성공으로 끝난다.
  const wrong = args.only?.filter((s) => !TRENDING_PERIODS.includes(s as TrendingPeriod)) ?? [];
  if (args.only && (wrong.length > 0 || args.only.length === 0)) {
    console.error(`--only 값이 올바르지 않습니다. 가능: ${TRENDING_PERIODS.join(", ")}`);
    process.exit(1);
  }
  const readmeBudget =
    args.limit ?? Number(process.env.GITHUB_README_MAX_PER_RUN || DEFAULT_README_BUDGET);
  if (!Number.isInteger(readmeBudget) || readmeBudget < 0) {
    console.error("--limit 은 0 이상의 정수입니다.");
    process.exit(1);
  }

  requireSupabaseEnv();

  const result = await syncGithub(createAdminClient(), {
    readmeBudget,
    periods: (args.only as TrendingPeriod[] | null) ?? undefined,
    dryRun: args.dryRun,
    trigger: process.env.GITHUB_ACTIONS ? "schedule" : "manual",
    echo: true,
  });

  const summary = [
    `순위 ${result.fetched}건` +
      (args.dryRun ? " (저장하지 않음)" : ` · 처음 보는 저장소 ${result.fresh}건`),
    result.readme ? readmeLine(result.readme) : "README — 이번에는 받지 못했습니다",
    result.backlog ? backlogLine(result.backlog) : "한글 정리 대기 — 읽지 못했습니다",
  ];
  console.log(`\n${summary.join("\n")}`);
  stepSummary(`## GitHub 트렌딩${args.dryRun ? " (dry-run)" : ""}\n\n${summary.map((l) => `- ${l}`).join("\n")}`);

  // daily 만 받았으면 실패가 아니다(종료 코드 0). 조용히 넘어가지 않게 경고만 남긴다.
  if (result.failedPeriods.length > 0) {
    const msg = `받지 못한 순위표: ${result.failedPeriods.join(", ")} — 지난 것을 그대로 둡니다.`;
    console.warn(process.env.GITHUB_ACTIONS ? `::warning::${msg}` : `! ${msg}`);
  }
}

main().catch(fail);
