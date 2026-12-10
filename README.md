# 개발 현황판 (dev-board)

김시헌 님의 개발 진행 현황판. **https://netsmendev.github.io/dev-board/**

- 비밀번호를 넣으면 열린다. 브라우저별로 비밀번호를 기억할 수 있다.
- 데이터는 Supabase(Postgres, Seoul)에 있고, 폰·PC·다백이 같은 판을 본다.
- 화면은 60초마다 자동으로 새로 읽는다. 다백이 작업을 밀어 넣으면 1분 안에 보인다.
- 상단 `💬 대화방` 탭에서 시헌·피둥이·다백 셋이 실시간으로 말한다(5초마다 새 메시지).

## 구성
| 파일 | 내용 |
| --- | --- |
| `index.html` | 잠금 화면 + 현황판(진행 중인 것만·상태·경과 시간·메모·새 작업·확인 대기·일별 활동 그래프·게시 기록) + 📦 완료·기록 + 대화방 |
| `config.js` | Supabase URL과 publishable 키 (공개되어도 되는 값) |
| `schema.sql` | Supabase에 넣는 스키마 — `dev_items` / `releases` / `dev_messages` / `dev_activity_log`, RPC 10개, 기존 36건 |

## 보안
- `dev_items` · `releases` · `dev_messages` · `dev_activity_log` 는 anon 키로 **직접 읽고 쓸 수 없다** (권한 회수 + RLS, 정책 0건).
- 접근은 비밀번호를 검증하는 RPC 만: `dev_board_get / dev_board_upsert / dev_board_bulk / dev_board_delete / dev_board_release / dev_board_set_pass / dev_board_stats` + `dev_chat_list / dev_chat_send / dev_chat_ack`
- 비밀번호는 Supabase `dev_board_config.pass_hash` 에 **bcrypt 해시**로만 있다. 이 저장소에는 없다.
- 비밀번호를 15분에 8번 틀리면 그 IP는 15분 잠긴다.

## 상태값
`기획` `승인대기` `진행중` `검사` `테스트게시` `라이브게시` `보류` (+ 기존 자료용 `완료`)

## 화면
- **🛠️ 현황판** — 아직 안 끝난 작업만(`기획·승인대기·진행중·검사·테스트게시`) + 시헌 님 확인이 필요한 건.
  카드 제목 아래에 읽기 전용 **경과 시간** — `created_at`이 있으면 `시작 N일째`, 마지막 수정은 `수정 N시간 전`(3일 넘으면 주황 강조 ⚠).
  진행률 슬라이더는 모바일 오터치 때문에 뺐다. `progress` 값은 DB 호환용으로만 남아 있다.
- **📦 완료·기록** — `완료`·`라이브게시`·`보류` 로 넘어간 작업을 월별 시간순으로 보관. 되돌리기/지우기 가능.
- **📊 일별 활동** — 최근 14일 수정(edit)·커밋(commit)·게시(release) 횟수. `dev_activity_log` 트리거가 KST 날짜로 자동 집계.
