# 개발 현황판 — 카드 진행률 제거 & 경과 시간 표시 (2026-12-10)

## 바뀐 것 (UI, 커밋 402deb0·ca1365b)
- 카드에서 `.prog`(막대·퍼센트·`input[type=range]` 슬라이더)와 진행률 저장 핸들러를 전부 제거.
  → 모바일 스크롤 오터치 원인 없어짐 (라이브 DOM 확인: 카드 21개, `input[type=range]` 0개, `.prog` 0개)
- 제목 `<h3>` 아래에 읽기 전용 경과 시간 칩을 넣음.
  - `시작 N일째` / `시작 N시간째` / `방금 시작` (1시간 미만) — `created_at` 기준
  - `수정 N시간 전` / `수정 N분 전` / `방금 수정` — `updated_at` 기준
  - 마지막 수정이 3일 이상이면 주황 톤 + ⚠ (title="3일 넘게 손대지 않은 항목이에요")
  - 60초 자동 새로고침(renderAll)마다 다시 계산됨
- DB 호환용으로만 남긴 것: `완료로` 누를 때 `progress: 100`, 새 작업 만들 때 `progress: 0`.
- 하단 안내 문구와 README도 "진행률" → "경과 시간"으로 맞춤.

## DB 변경 완료 (2026-12-10 11:36~11:40, 커밋 198dc42)
UI는 원래 `created_at`이 오면 `시작 N일째`를 붙이게 되어 있었지만, `dev_items`에 그 컬럼이 없어
(PostgREST `42703 column dev_items.created_at does not exist`) 모든 카드가 `수정 N…` 칩만 보여 줬다.
Supabase SQL Editor(프로젝트 `fodykhltugbimbnbbhak`)에서 아래를 실행해 해결했다.

```sql
alter table public.dev_items add column if not exists created_at timestamptz not null default now();

-- 기존 항목은 시작 시각 기록이 없어 수정 시각으로 대체.
-- 이 UPDATE가 활동 로그(edit)를 57건 몰아 쓰지 않도록 트리거를 잠시 끈다.
alter table public.dev_items disable trigger dev_items_activity_trg;
update public.dev_items set created_at = updated_at;
alter table public.dev_items enable trigger dev_items_activity_trg;
```

`create or replace function` 두 개는 본문 전체를 다시 타이핑하지 않고 `pg_get_functiondef` + `replace()` 로
해당 줄만 바꿔 재적용했다(시그니처·나머지 JSON 구조 그대로).

- `dev_board_get` 의 items `jsonb_build_object` 에 `'created_at', d.created_at` 추가
- `dev_board_upsert` 가 돌려주는 item 에도 `'created_at', rec.created_at` 추가
  (카드 상태·메모를 저장하면 그 응답으로 카드를 다시 그리기 때문에, 이게 없으면 저장 직후 60초 동안 `시작` 칩이 사라진다)

`schema.sql`(추적)과 `dev_board.sql`(로컬 전용, .gitignore)도 같은 내용으로 맞춰 뒀다.

## 검증 (2026-12-10 11:44~11:47)
- `select count(*) … where created_at = updated_at` → **57 / 57**, `created_at is null` → **0**
- `pg_get_functiondef` 안에서 `'created_at', d.created_at` / `'created_at', rec.created_at` 확인 (위치 728 / 2433)
- `pg_trigger.tgenabled` = **O** (백필 뒤 `dev_items_activity_trg` 정상 복구)
- 최근 1시간 `dev_activity_log` 를 초 단위로 묶어 확인 → 한 초에 최대 4건(다백의 실제 카드 갱신분). 백필로 인한 57건 몰림 없음
- 라이브 https://netsmendev.github.io/dev-board/ 카드마다 `시작 …` + `수정 …` 칩이 함께 표시됨
  - 스크린샷 `elapsed_created_verify.png` (카드 목록), `elapsed_created_verify_top.png` (상단)
  - 예: `시작 17시간째 / 수정 17시간 전`, `시작 9일째 / 수정 8일 전 ⚠`, `방금 시작 / 수정 8분 전`
- 이전 스크린샷 `elapsed_verify.png`, `elapsed_verify_top.png` 는 DB 변경 전(수정 칩만) 기록으로 남겨 둠
