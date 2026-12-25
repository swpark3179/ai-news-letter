import { appendFileSync } from "node:fs";
import { config as loadEnv } from "dotenv";
import { enableEnvProxy } from "@/lib/proxy";

/**
 * CLI 공통 부트스트랩.
 * 로컬에서는 .env.local 을, CI 에서는 이미 주입된 환경변수를 쓴다.
 */
loadEnv({ path: ".env.local", quiet: true });
loadEnv({ quiet: true });

// 사내 프록시 환경이면 내장 fetch 가 이를 따라가도록 켠다 (첫 fetch 이전이어야 함).
const proxy = enableEnvProxy();
if (proxy) console.log(`· 프록시 사용: ${proxy}`);

export interface CliArgs {
  dryRun: boolean;
  /** LLM 으로 만들어 보기만 하고 저장하지 않음 (sync:trend, digest) */
  preview: boolean;
  /** 이미 정리된 저장소를 다시 쓴다 (digest) */
  redo: boolean;
  limit: number | null;
  provider: "gemini" | "openai" | undefined;
  days: number | null;
  only: string[] | null;
  /** 단일 URL 진단 모드 (--url=…) */
  url: string | null;
  /** 소스 선택 (--source=geeknews|showcase) */
  source: "geeknews" | "showcase" | null;
  help: boolean;
}

export function parseArgs(argv: string[] = process.argv.slice(2)): CliArgs {
  const args: CliArgs = {
    dryRun: false,
    preview: false,
    redo: false,
    limit: null,
    provider: undefined,
    days: null,
    only: null,
    url: null,
    source: null,
    help: false,
  };

  for (const raw of argv) {
    // 첫 '=' 에서만 자른다. split("=") 를 쓰면 값 안의 '=' 에서 또 잘려
    // --url=https://news.hada.io/topic?id=33087 이 "…topic?id" 로 뭉개진다.
    const eq = raw.indexOf("=");
    const key = eq >= 0 ? raw.slice(0, eq) : raw;
    const value = eq >= 0 ? raw.slice(eq + 1) : undefined;
    switch (key) {
      case "--dry-run":
        args.dryRun = true;
        break;
      case "--preview":
        args.preview = true;
        break;
      case "--redo":
        args.redo = true;
        break;
      case "--limit":
        args.limit = Number(value);
        break;
      case "--provider":
        // 틀린 값을 무시하면 고른 적 없는 모델로 글을 써서 저장한다.
        if (value !== "gemini" && value !== "openai") {
          console.error("--provider 는 gemini 또는 openai 입니다.");
          process.exit(1);
        }
        args.provider = value;
        break;
      case "--days":
        args.days = Number(value);
        break;
      case "--url":
        // 값을 빠뜨린 --url 을 null 로 두면 진단이 아니라 저장하는 정식 실행이 된다.
        args.url = value ?? "";
        break;
      case "--source":
        if (value === "geeknews" || value === "showcase") args.source = value;
        break;
      case "--only":
        args.only = (value ?? "").split(",").map((s) => s.trim()).filter(Boolean);
        break;
      case "--help":
      case "-h":
        args.help = true;
        break;
      case "":
        break;
      default:
        // 모르는 인자는 멈춘다. 예전에는 조용히 무시했는데, 그러면 오타 난
        // --preveiw 가 저장하는 정식 실행이 되어 운영 DB 에 그대로 쓴다.
        console.error(`알 수 없는 인자: ${raw}  (--help 로 쓸 수 있는 인자를 보세요)`);
        process.exit(1);
    }
  }

  return args;
}

export function requireSupabaseEnv(): void {
  const missing = ["SUPABASE_URL", "SUPABASE_SERVICE_ROLE_KEY"].filter(
    (k) => !process.env[k],
  );
  if (missing.length > 0) {
    console.error(
      `\n환경변수가 없습니다: ${missing.join(", ")}\n` +
        `.env.local 을 만들거나(.env.local.example 참고) GitHub Secrets 를 확인하세요.\n`,
    );
    process.exit(1);
  }
}

/** Actions 실행 화면의 Summary 탭에 렌더된 채로 남긴다. 로컬에서는 아무 일도 하지 않는다. */
export function stepSummary(markdown: string): void {
  const file = process.env.GITHUB_STEP_SUMMARY;
  if (file) appendFileSync(file, `${markdown}\n`);
}

export function fail(e: unknown): never {
  console.error("\n✗ 실패:", e instanceof Error ? e.message : e);
  if (e instanceof Error && e.stack) {
    console.error(e.stack.split("\n").slice(1, 4).join("\n"));
  }
  process.exit(1);
}
