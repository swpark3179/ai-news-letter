import { GoogleGenAI, ThinkingLevel, type GenerateContentResponse } from "@google/genai";
import { RateLimiter } from "./rate-limiter";
import { LlmError, type JsonSchema, type LlmProvider } from "./types";

/** 요청 한 번의 제한 시간과 시도 횟수. SDK 의 기본값은 둘 다 「없음」 이다. */
const REQUEST_TIMEOUT_MS = 120_000;
const REQUEST_ATTEMPTS = 4;

/**
 * Google AI Studio (generativelanguage) 백엔드.
 *
 * 기본 모델은 gemini-3.5-flash-lite 다. 예전 기본값 gemini-2.5-flash 는 2026-12-01 이후
 * 호출이 실패할 수 있다. thinkingLevel 을 보내므로 2.5 계열은 이제 쓰지 못한다.
 *
 * 무료 티어의 한도는 모델 · 프로젝트마다 다르고 예고 없이 바뀐다. AI Studio 의 Rate limit
 * 화면이 유일하게 믿을 값이다. 기본 간격 13초는 분당 5회까지 견디게 잡았다.
 * 무료 티어는 입력이 Google 제품 개선에 쓰일 수 있으므로 공개 웹 콘텐츠만 보낸다.
 */
export class GeminiProvider implements LlmProvider {
  readonly name = "gemini" as const;
  readonly model: string;

  private readonly client: GoogleGenAI;
  private readonly limiter: RateLimiter;

  constructor(opts: { apiKey: string; model?: string; minIntervalMs?: number }) {
    this.model = opts.model || "gemini-3.5-flash-lite";
    this.client = new GoogleGenAI({
      apiKey: opts.apiKey,
      httpOptions: {
        timeout: REQUEST_TIMEOUT_MS,
        // 다시 시도하는 것은 408 · 429 · 5xx 와 시간 초과다.
        retryOptions: { attempts: REQUEST_ATTEMPTS },
      },
    });
    this.limiter = new RateLimiter(opts.minIntervalMs ?? 13_000);
  }

  async generateJson<T>(args: {
    system: string;
    user: string;
    schema: JsonSchema;
    maxOutputTokens?: number;
    thinkHard?: boolean;
  }): Promise<T> {
    const res = await this.limiter.run(async () => {
      try {
        return await this.client.models.generateContent({
          model: this.model,
          contents: [{ role: "user", parts: [{ text: args.user }] }],
          config: {
            systemInstruction: args.system,
            responseMimeType: "application/json",
            // responseJsonSchema 가 표준 JSON Schema 를 그대로 받는다.
            responseJsonSchema: args.schema,
            // 생각하는 데 쓴 토큰도 이 상한에서 나간다. 빡빡하면 JSON 이 중간에 끊겨
            // 글이 통째로 버려진다. openai.ts 의 상한 주석과 같은 이유.
            maxOutputTokens: args.maxOutputTokens ?? 16384,
            // Lite 의 기본값은 minimal 이다. 지킬 규칙이 길어서 한 단계 올려 둔다.
            // temperature 는 보내지 않는다. 3.x 는 무시하고 그다음 세대는 400 을 낸다.
            thinkingConfig: { thinkingLevel: args.thinkHard ? ThinkingLevel.HIGH : ThinkingLevel.MEDIUM },
          },
        });
      } catch (e) {
        throw LlmError.fromRequest("gemini", e);
      }
    });

    const text = res.text ?? "";
    if (!text.trim()) {
      throw new LlmError("gemini", `빈 응답을 받았습니다${stopNote(res)}`);
    }

    try {
      return JSON.parse(text) as T;
    } catch (e) {
      throw new LlmError("gemini", `JSON 파싱 실패${stopNote(res)}: ${text.slice(0, 200)}`, {
        cause: e,
      });
    }
  }
}

/** 왜 거기서 끝났는지. 안전 필터에 막힌 것과 상한에서 잘린 것은 대응이 다르다. */
function stopNote(res: GenerateContentResponse): string {
  const reasons = [res.promptFeedback?.blockReason, res.candidates?.[0]?.finishReason].filter(Boolean);
  return reasons.length > 0 ? ` (${reasons.join(", ")})` : "";
}
