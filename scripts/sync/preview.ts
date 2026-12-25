import { fixLine } from "@/lib/sync/digest";
import type { TrendPreview } from "@/lib/sync/trend";

/**
 * 미리보기 기사를 마크다운으로. 콘솔과 Actions Step Summary 가 같이 쓴다.
 * 트렌드 브리핑(sync:trend)과 GitHub 한글 정리(digest)가 함께 쓴다.
 */
export function previewMarkdown(
  previews: TrendPreview[],
  heading = "트렌드 브리핑 미리보기",
): string {
  const out: string[] = [`## ${heading} — ${previews.length}건 (저장하지 않음)`];
  previews.forEach((p, n) => {
    out.push("", "---", "", `### ${n + 1}. [${p.source}] ${p.title}`, "", `<${p.sourceUrl}> · ${p.sourceLabel}`);
    if (p.deck) out.push("", `**덱** ${p.deck}`);
    if (p.previous) {
      out.push("", `> 지금 실린 것 — **${p.previous.title}**${p.previous.deck ? ` / ${p.previous.deck}` : ""}`);
    }
    for (const b of p.body) {
      if (b.type === "head") out.push("", `#### ${b.t}`);
      else if (b.type === "quote") out.push("", `> ${b.t}`);
      else if (b.type === "list") out.push("", "*한눈에 보기*", ...b.t.split("\n").map((l) => `- ${l}`));
      else out.push("", b.t);
    }
    if (p.tags.length > 0) out.push("", `\`${p.tags.join("` `")}\``);
    if (p.fixes?.length) out.push("", "*검토에서 고친 것*", ...p.fixes.map((f) => `- ${fixLine(f)}`));
  });
  return out.join("\n");
}
