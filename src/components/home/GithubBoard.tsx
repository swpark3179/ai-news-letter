import Link from "next/link";
import { CATEGORY_MAP } from "@/lib/domain";
import { routes } from "@/lib/routes";
import type { GithubBoard as Board } from "@/lib/data/feed";
import type { BoardItem, BoardPeriod } from "@/types/feed";
import s from "./home.module.css";
import { slotNote } from "./slotNote";

interface Props {
  board: Board;
  today: Date;
}

const COLUMNS: readonly { period: BoardPeriod; label: string }[] = [
  { period: "daily", label: "오늘" },
  { period: "weekly", label: "이번 주" },
  { period: "monthly", label: "이번 달" },
];

/** 열마다 지표까지 보여 주는 건수. 나머지는 이름과 한 줄 설명만 이어 싣는다. */
const FEATURED = 3;

/**
 * GitHub 순위 3열 (디자인 232~258행).
 *
 * 순위를 끝까지 싣는다 — 머리기사로 올라간 저장소도 빼지 않는다. 순위표에 이가 빠지면
 * 몇 위인지 알 수 없다. 한글로 정리한 저장소는 이 사이트의 상세로, 아직인 것은
 * 영어 설명을 보여 주고 GitHub 으로 보낸다.
 */
export default function GithubBoard({ board, today }: Props) {
  const def = CATEGORY_MAP.github;

  return (
    <div className={s.todayBlock}>
      <div className={s.todayHead}>
        <span className={s.todayTitle}>GitHub 트렌드</span>
        <span className={s.todayNote}>한글 정리는 AI 가 쓴다 · 아직인 것은 원문 설명</span>
      </div>

      <div className={s.groupGrid}>
        {COLUMNS.map(({ period, label }, gi) => {
          const slot = board[period];

          return (
            <section
              key={period}
              className={`${s.group} ${gi === 0 ? s.groupFirst : ""}`}
              aria-label={`GitHub ${label} 순위`}
            >
              <div className={s.groupHead}>
                <span
                  className={s.groupTag}
                  style={{ background: def.badge.bg, color: def.badge.fg }}
                >
                  {label}
                </span>
                <span className={s.groupNote}>{slotNote(slot, today)}</span>
              </div>

              {slot.items.length === 0 && (
                <div className={s.groupEmpty}>아직 받은 순위가 없습니다.</div>
              )}

              {slot.items.slice(0, FEATURED).map((item) => (
                <div key={item.key} className={s.groupItem}>
                  <RepoLink item={item} className={s.groupItemRepo} />
                  {item.title !== item.repo && (
                    <div className={s.groupItemLede}>{item.title}</div>
                  )}
                  <div className={s.groupItemMeta}>
                    {item.meta && <span className={s.metaMono}>{item.meta}</span>}
                    <a
                      href={item.open_url}
                      target="_blank"
                      rel="noreferrer noopener"
                      className={s.originLink}
                    >
                      원문 ↗
                    </a>
                  </div>
                </div>
              ))}

              {slot.items.length > FEATURED && (
                <ul className={s.groupRest}>
                  {slot.items.slice(FEATURED).map((item) => (
                    <li key={item.key} className={s.groupRestItem}>
                      <RepoLink item={item} className={s.groupRestTitle} />
                      {item.title !== item.repo && (
                        <div className={s.groupRestSub}>{item.title}</div>
                      )}
                    </li>
                  ))}
                </ul>
              )}
            </section>
          );
        })}
      </div>

      <Link href={routes.category("github")} className={s.groupMore}>
        {def.ko} 지난 목록 →
      </Link>
    </div>
  );
}

function RepoLink({ item, className }: { item: BoardItem; className: string }) {
  const href = routes.item(item);
  const text = `${item.rank}. ${item.repo ?? item.title}`;
  return href ? (
    <Link href={href} className={className}>
      {text}
    </Link>
  ) : (
    <a href={item.open_url} target="_blank" rel="noreferrer noopener" className={className}>
      {text}
    </a>
  );
}
