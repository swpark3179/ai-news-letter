import GeekAside from "@/components/home/GeekAside";
import GithubBoard from "@/components/home/GithubBoard";
import LeadStory from "@/components/home/LeadStory";
import Masthead from "@/components/home/Masthead";
import s from "@/components/home/home.module.css";
import { getEdition, getIssue, getTrendDetail, pickLead } from "@/lib/data/feed";
import { formatIssue } from "@/lib/format";

export const dynamic = "force-dynamic";

/**
 * 1면 — 마지막으로 수집한 것으로 한 장을 채운다 (getEdition).
 *
 *   머리기사   한글로 정리한 저장소 중 순위가 가장 높은 것
 *   3열        GitHub 순위 — 오늘 · 이번 주 · 이번 달
 *   사이드바   긱뉴스 · 쇼케이스 — 그날 것 전부
 */
export default async function HomePage() {
  const today = new Date();

  const [issue, edition] = await Promise.all([getIssue(), getEdition()]);
  const { geek, show, board } = edition;

  const leadItem = pickLead(board);
  const lead = leadItem?.public_id ? await getTrendDetail(leadItem.public_id) : null;

  return (
    <div className={s.wrap}>
      <div className={s.paper}>
        <Masthead
          issueNo={issue.issue_no}
          editionDate={edition.date}
          slots={{ geek, show, github: board.daily }}
          today={today}
        />

        <div className={s.mainGrid}>
          <div className={s.leftCol}>
            <LeadStory lead={lead} />
            <GithubBoard board={board} today={today} />
          </div>

          <div className={s.divider} />

          <GeekAside geek={geek} show={show} today={today} />
        </div>

        <div className={s.paperFooter}>
          <div className={s.footerBrand}>AI 뉴스레터</div>
          <div className={s.footerMeta}>{formatIssue(issue.issue_no)} · 발행인 박세원</div>
          <div className={s.footerRights}>
            긱뉴스·GitHub 원문의 저작권은 각 출처에 있습니다
          </div>
        </div>
      </div>
    </div>
  );
}
