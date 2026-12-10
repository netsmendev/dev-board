# 개발 현황판 — 카드 진행률 제거 & 경과 시간 표시 (2026-12-10)

## 바뀐 것
- 카드에서 `.prog`(막대·퍼센트·`input[type=range]` 슬라이더)와 진행률 저장 핸들러를 전부 제거.
  → 모바일 스크롤 오터치 원인 없어짐 (라이브 DOM 확인: 카드 21개, `input[type=range]` 0개, `.prog` 0개)
- 제목 `<h3>` 아래에 읽기 전용 경과 시간 칩을 넣음.
  - `시작 N일째` / `시작 N시간째` / `방금 시작` (1시간 미만) — `created_at` 기준
  - `수정 N시간 전` / `수정 N분 전` / `방금 수정` — `updated_at` 기준
  - 마지막 수정이 3일 이상이면 주황 톤 + ⚠ (title="3일 넘게 손대지 않은 항목이에요")
  - 60초 자동 새로고침(renderAll)마다 다시 계산됨
- DB 호환용으로만 남긴 것: `완료로` 누를 때 `progress: 100`, 새 작업 만들 때 `progress: 0`.
- 하단 안내 문구와 README도 "진행률" → "경과 시간"으로 맞춤.

## 해결 (2026-12-10 11:40) — `시작 N일째` 표시됨
Supabase `dev_items.created_at` 컬럼 추가 + 기존 57건 `created_at = updated_at` 백필 + `dev_board_get`·`dev_board_upsert`가 `created_at`을 돌려주도록 갱신 완료. (`dev_items` UPDATE 시 활동 로그가 57건 몰려 쌓이지 않도록 `dev_items_activity_trg`를 잠시 끄고 백필했다.)
아래는 작업 전 기록.

## 남은 제약(해결 전) — `시작 N일째`는 그때 화면에 안 나왔음
`dev_items` 테이블에 `created_at` 컬럼이 없다(PostgREST 확인: `42703 column dev_items.created_at does not exist`).
`dev_board_get` RPC도 `created_at`을 돌려주지 않는다. 그래서 지금은 모든 카드가 `수정 N…` 칩만 보여 준다.
UI 코드는 `created_at`이 오면 자동으로 `시작 N일째`를 붙이게 되어 있다.

적용한 DB 변경(Supabase SQL Editor, 2026-12-10):

```sql
alter table public.dev_items add column if not exists created_at timestamptz not null default now();
alter table public.dev_items disable trigger dev_items_activity_trg;
update public.dev_items set created_at = updated_at;  -- 기존 항목은 시작 시각 기록이 없어 수정 시각으로 대체
alter table public.dev_items enable trigger dev_items_activity_trg;
-- dev_board_get / dev_board_upsert 의 jsonb_build_object 에
--   'created_at', d.created_at  /  'created_at', rec.created_at  추가
```

## 검증
- 라이브: https://netsmendev.github.io/dev-board/ (커밋 ca1365b 반영)
- 스크린샷: `work/dev_board/elapsed_verify.png` (카드 목록), `elapsed_verify_top.png` (상단)
- 데이터 변경 없음 — 테스트로 값을 바꾸지 않았다.
