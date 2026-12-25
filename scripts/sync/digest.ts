import { getLlm } from "@/lib/llm";
import { createAdminClient } from "@/lib/supabase/admin-client";
import { writeDigests, type DigestResult } from "@/lib/sync/digest";
import { parseRepoName } from "@/lib/sync/sources/github-api";
import { fail, parseArgs, requireSupabaseEnv, stepSummary } from "./cli";
import { previewMarkdown } from "./preview";

/**
 * GitHub 한글 정리 CLI.
 *
 *   npm run digest                                대기 목록 앞에서 10건을 쓰고 저장
 *   npm run digest -- --preview --limit=3         써 보기만 함 (저장 안 함)
 *   npm run digest -- --url=owner/name            저장소 하나만
 *   npm run digest -- --url=owner/name --redo     이미 있는 글을 다시 씀
 *
 * 저장소를 모으는 일은 npm run sync:github 이 한다. 폰이나 클라우드 세션에서는 이 스크립트
 * 대신 Claude Code 스킬 /github-digest 를 쓴다.
 */

const DEFAULT_LIMIT = 10;
const MAX_LIMIT = 20;

const HELP = `
GitHub 한글 정리 (LLM 사용)

  --limit=N            이번에 정리할 최대 건수 (기본 ${DEFAULT_LIMIT}, 상한 ${MAX_LIMIT})
  --url=<저장소>       저장소 하나만 (owner/name 도 됨)
  --redo               이미 정리된 것을 다시 쓴다. --url 이 없으면 다른 작성자가 쓴 글 중
                       보드 위쪽부터. 예전 글은 남지 않는다
  --preview            써서 보여 주기만 하고 저장하지 않는다. 대기가 모자라면 이미 정리된
                       저장소로도 써 본다
  --provider=gemini|openai   LLM_PROVIDER 환경변수를 덮어씀
`;

function summaryLines(r: DigestResult, preview: boolean): string[] {
  const done = preview
    ? `써 본 글 ${r.previews.length}건`
    : `저장 ${r.saved.length}건 · 이미 있음 ${r.exists.length}건`;
  return [
    `${done} · 실패 ${r.failed.length}건${r.stopped ? " · 중간에 멈춤" : ""}`,
    ...r.saved.map((s) => `저장 — ${s.title} (${s.url})`),
    ...r.failed.map((f) => `실패 — ${f.url} · ${f.reason}`),
  ];
}

async function main() {
  const args = parseArgs();

  if (args.help) {
    console.log(HELP);
    return;
  }

  // 다른 스크립트의 인자를 조용히 넘기면, --dry-run 을 붙이고 안심한 실행이 그대로 저장한다.
  if (args.dryRun || args.only || args.source || args.days !== null) {
    console.error("쓸 수 없는 인자가 있습니다. 저장하지 않고 보려면 --preview 를 씁니다.");
    process.exit(1);
  }

  const asked = args.limit ?? DEFAULT_LIMIT;
  if (!Number.isInteger(asked) || asked < 1) {
    console.error("--limit 은 1 이상의 정수입니다.");
    process.exit(1);
  }
  const limit = Math.min(asked, MAX_LIMIT);
  if (limit < asked) console.log(`· 한 번에 ${MAX_LIMIT}건까지만 정리합니다.`);

  const repo = args.url === null ? null : parseRepoName(args.url);
  if (args.url !== null && !repo) {
    console.error(`GitHub 저장소 주소가 아닙니다: ${args.url}`);
    process.exit(1);
  }

  requireSupabaseEnv();

  const llm = getLlm(args.provider);
  const result = await writeDigests(createAdminClient(), llm, {
    limit,
    url: repo && `https://github.com/${repo}`,
    redo: args.redo,
    preview: args.preview,
  });

  if (args.preview) {
    const md = previewMarkdown(result.previews, `한글 정리 미리보기 (${llm.model})`);
    console.log(`\n${md}`);
    stepSummary(md);
  }

  const summary = summaryLines(result, args.preview);
  console.log(`\n${summary.join("\n")}`);
  stepSummary(`## 한글 정리${args.preview ? " (미리보기)" : ""}\n\n${summary.map((l) => `- ${l}`).join("\n")}`);

  if (result.failed.length === 0) return;

  // 하나라도 됐으면 실패가 아니다. 못 쓴 것은 대기 목록에 남아 다음 실행이 이어 쓴다.
  const done = result.saved.length + result.exists.length + result.previews.length;
  if (done === 0) {
    throw new Error(`한 건도 정리하지 못했습니다 — ${result.failed[0].reason}`);
  }
  const msg = `정리하지 못한 저장소 ${result.failed.length}건 — 대기 목록에 그대로 남습니다.`;
  console.warn(process.env.GITHUB_ACTIONS ? `::warning::${msg}` : `! ${msg}`);
}

main().catch(fail);
