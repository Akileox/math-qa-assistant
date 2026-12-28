// 학원 사업자 정보 — 실제 값으로 채워야 함 (학원법상 표기 의무 정보 + SEO 구조화 데이터에 공용 사용)
// 값을 채우면 footer, JSON-LD 구조화 데이터에 자동 반영됨
export const SITE_CONFIG = {
  siteName: "TeamMJ",
  academyName: "주식회사 엠제이에듀", // 포트폴리오 공개용 가칭 (실제 상호명 아님)
  ceoName: "김민준", // 대표자명 — 포트폴리오 공개용 가칭
  bizRegNo: "000-00-00000", // 사업자등록번호 — 포트폴리오 공개용 예시값 (실제 값 아님)
  academyRegNo: "", // 학원등록번호 (교육청 등록번호) — 사업자등록증과 별개로 학원법상 등록 필요, 별도로 채워야 함
  address: "대구광역시 동구 OO로 00 (예시 주소)", // 도로명 주소 — 포트폴리오 공개용 예시값
  phone: "010-0000-0000", // 대표 전화번호 (고객센터 연락처 겸용) — 포트폴리오 공개용 예시값
  url: "https://math-qa-demo.vercel.app", // 포트폴리오 데모 배포 도메인
  kakaoChannelUrl: "", // 카카오톡 채널 개설 후 친구 추가 링크 (예: https://pf.kakao.com/_xxxxx/friend)
};
