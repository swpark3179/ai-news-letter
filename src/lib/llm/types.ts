import type { LlmProviderName } from "@/types/db";

/**
 * 한국어 글쓰기에 쓰는 LLM 인터페이스.
 *
 * Gemini 와 OpenAI 를 같은 모양으로 감싼다. 호출부(src/lib/sync 의 digest.ts · trend.ts)는
 * 어느 쪽이 붙었는지 알 필요가 없고, GitHub Actions 에서 LLM_PROVIDER 환경변수로
 * 갈아끼운다.
 */

export interface JsonSchema {
  type: "object" | "array" | "string" | "number" | "boolean";
  [k: string]: unknown;
}

export interface LlmProvider {
  readonly name: LlmProviderName;
  readonly model: string;

  /**
   * 구조화 JSON 응답을 받는다.
   * 두 제공자 모두 스키마 강제 기능을 지원하므로 파싱 실패는 거의 없지만,
   * 실패 시 LlmError 를 던져 호출부가 건너뛸지 멈출지 정할 수 있게 한다.
   */
  generateJson<T>(args: {
    system: string;
    user: string;
    schema: JsonSchema;
    /** 응답 최대 토큰 (기본값은 구현체가 정함) */
    maxOutputTokens?: number;
    /** 더 오래 생각하게 한다. Gemini 만 따른다. */
    thinkHard?: boolean;
  }): Promise<T>;
}

/**
 * LLM 호출 실패.
 *
 * status 로 두 가지를 가른다. 다음 항목으로 넘어가도 되는지가 여기서 갈린다
 * (sync/digest.ts 의 중단 판단).
 *   - 숫자  요청이 실패했다. HTTP 상태이고, 응답을 아예 받지 못했으면(시간 초과 · 연결
 *           끊김) 0 이다.
 *   - null  응답은 왔는데 쓸 수 없다 (빈 응답, 잘린 JSON). 그 항목만의 문제다.
 *
 * 원인을 메시지에 붙인다. 예전에는 「생성 요청 실패」 만 로그에 남아 할당량인지 키인지
 * 알 수 없었다.
 */
export class LlmError extends Error {
  readonly provider: LlmProviderName;
  readonly status: number | null;

  constructor(
    provider: LlmProviderName,
    message: string,
    opts: { cause?: unknown; status?: number } = {},
  ) {
    const reason = causeText(opts.cause);
    super(`[${provider}] ${message}${reason ? ` — ${reason}` : ""}`, { cause: opts.cause });
    this.name = "LlmError";
    this.provider = provider;
    this.status = opts.status ?? null;
  }

  /** SDK 가 던진 것을 감싼다. 두 SDK 모두 오류 객체의 status 에 HTTP 상태를 담는다. */
  static fromRequest(provider: LlmProviderName, cause: unknown): LlmError {
    const raw = (cause as { status?: unknown } | null)?.status;
    const status = typeof raw === "number" ? raw : 0;
    return new LlmError(provider, `생성 요청 실패 (${status ? `HTTP ${status}` : "응답 없음"})`, {
      cause,
      status,
    });
  }
}

/** 오류의 메시지를 원인까지 따라가며 한 줄로. fetch 는 진짜 이유를 cause 에만 둔다. */
function causeText(e: unknown): string {
  const parts: string[] = [];
  for (let cur = e; cur instanceof Error && parts.length < 3; cur = cur.cause) {
    if (cur.message) parts.push(cur.message);
  }
  return parts.join(" ← ").replace(/\s+/g, " ").slice(0, 400);
}
