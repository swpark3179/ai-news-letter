// /github-digest 스킬의 PreToolUse 훅. SQL 도구가 받은 문장을 검사해 세 모양만 통과시킨다.
//
// 왜 있나 — 스킬은 남이 쓴 README 를 읽으면서 postgres 권한의 SQL 도구를 함께 쥔다. README 에
// 숨은 지시에 속아도 할 수 있는 일이 「목록 보기 · 재료 읽기 · 글 하나 저장」 뿐이게 한다.
// 승인 창만으로는 모자라다. auto 모드에서는 창이 뜨지 않는다.
//
// 막는 방법은 exit 2 다. stderr 의 이유가 Claude 에게 전달된다. SKILL.md 의 onFailure: block
// 때문에 이 파일이 없거나 죽어도 막힌다.
//
// 두 곳에서 부른다. SKILL.md 의 훅은 스킬을 부른 그 대화에만 붙어, 대화를 이어받거나
// 하위 에이전트에 일을 넘기면 사라진다. README 는 대화에 남아 있는데 검사만 없어지는
// 셈이라, .claude/settings.json 이 `--if-called` 로 한 번 더 부른다. 그때는 대화 기록에
// 이 스킬을 부른 자국이 있을 때만 검사한다. 두 저장소(웹 · 앱)의 사본은 똑같아야 한다.
import { existsSync, readFileSync } from "node:fs";

const REPO = "https://github\\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+";
const WAITING = "pending";
const REWRITE = "ready and not pending and digest_provider is distinct from 'claude'";

// 띄어쓰기를 한 칸으로 줄인 뒤 견준다. 그 밖에는 대소문자까지 SKILL.md 에 적힌 그대로여야 한다.
const LIST = new RegExp(
  "^select url, full_name, last_seen, period, rank, readme_chars, digest_provider, digest_title, " +
    "count\\(\\*\\) over \\(\\) as total from public\\.digest_queue " +
    `where (?:${WAITING}|${REWRITE}) ` +
    "order by last_seen desc nulls last, priority limit (?:[1-9]|10) ?;?$",
);
const MATERIAL = new RegExp(
  "^select ready, pending, readme_status, digest_provider, digest_title, material " +
    `from public\\.digest_queue where url = '${REPO}' ?;?$`,
);
const SAVE_HEAD = new RegExp(`^select public\\.digest_save\\( ?'${REPO}', ?$`);
const SAVE_TAIL = /^::jsonb, ?'claude', ?'claude-code', ?(?:true|false) ?\) ?;?$/;

// \s 는 쓰지 않는다. JS 는 빈칸으로 보지만 Postgres 는 그렇지 않은 글자가 여럿이다.
const squeeze = (s) => s.replace(/[ \t\r\n]+/g, " ");

/** 통과면 null, 아니면 막는 이유. */
function problem(sql) {
  if (typeof sql !== "string") return "query 가 없다";

  // 달러 따옴표가 정확히 한 쌍이면 조각은 셋이다. 글 안에 태그가 있으면 더 많아져서, 글을
  // 일찍 닫고 다른 문장을 잇는 일이 여기서 걸린다.
  const parts = sql.split("$digest$");
  if (parts.length === 1) {
    const q = squeeze(sql).replace(/^ | $/g, "");
    return LIST.test(q) || MATERIAL.test(q) ? null : "허용된 조회문이 아니다";
  }
  if (parts.length !== 3) return "글 안에 $digest$ 를 쓸 수 없다. 한 번에 한 건만 저장한다";

  const [head, draft, tail] = parts;
  if (!SAVE_HEAD.test(squeeze(head).replace(/^ /, ""))) return "digest_save 앞부분이 적힌 모양과 다르다";
  if (!SAVE_TAIL.test(squeeze(tail).replace(/ $/, ""))) return "digest_save 뒷부분이 적힌 모양과 다르다";
  try {
    const d = JSON.parse(draft);
    if (!d || typeof d !== "object" || !Array.isArray(d.body)) return "글이 {title, deck, body, tags} 꼴이 아니다";
  } catch (e) {
    return `글이 올바른 JSON 이 아니다 — ${e.message}`;
  }
  return null;
}

/** 이 스킬을 부른 줄인가. 스킬 이름이 글에 나오기만 한 줄은 아니다. */
function isCall({ type, message }) {
  const content = message?.content;
  const blocks = typeof content === "string" ? [{ type: "text", text: content }] : (content ?? []);
  if (type === "assistant") {
    return blocks.some((b) => b.type === "tool_use" && b.name === "Skill" && /^\/?github-digest$/.test(b.input?.skill));
  }
  return (
    type === "user" &&
    blocks.some(
      (b) =>
        b.type === "text" &&
        /^(?:<command-message>[^<]*<\/command-message>\s*)?<command-name>\/github-digest<\/command-name>/.test(b.text),
    )
  );
}

function wasCalled(transcript) {
  // 기록이 아직 없으면 부른 적도 없다. 있는데 못 읽는 것은 던져서 막는다.
  if (!transcript || !existsSync(transcript)) return false;
  return readFileSync(transcript, "utf8")
    .split("\n")
    .some((line) => {
      if (!line.includes("github-digest")) return false;
      try {
        return isCall(JSON.parse(line));
      } catch {
        return false; // 아직 다 쓰이지 않은 마지막 줄
      }
    });
}

let reason;
try {
  const { tool_name: tool, tool_input: input, transcript_path: transcript } = JSON.parse(readFileSync(0, "utf8"));
  if (process.argv.includes("--if-called") && !wasCalled(transcript)) process.exit(0);
  reason = /__execute_sql$/.test(tool ?? "") ? problem(input?.query) : "이 도구는 쓰지 않는다";
} catch (e) {
  reason = `훅 입력을 읽지 못했다 — ${e.message}`;
}

if (reason) {
  console.error(
    `/github-digest: 막았다 — ${reason}. SKILL.md 에 적힌 세 가지 SQL 만 그 모양 그대로 쓴다. ` +
      "이 제한은 스킬을 부른 대화가 끝나거나 /clear 할 때까지 남는다. 다른 SQL 이 필요하면 새 대화에서 한다.",
  );
  process.exit(2);
}
