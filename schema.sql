-- =====================================================================
--  개발 현황판 (dev-board) — Supabase 스키마  v2
--  다백(클로드) 요청서 《다백_요청_개발현황대시보드_연동.txt》 구조 반영
--  · dev_items  (한 줄 = 작업 하나)  + releases (게시 기록)
--  · anon 키로는 표를 직접 읽고 쓸 수 없다(권한 회수 + RLS).
--    오직 비밀번호를 검증하는 SECURITY DEFINER 함수로만 접근한다.
--  적용: Supabase 대시보드 → SQL Editor → 전체 붙여넣기 → Run
--  재실행 안전(if not exists / create or replace / on conflict).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- 1. 표
-- ---------------------------------------------------------------------
create table if not exists public.dev_items (
  id             text primary key,                          -- 예: arca:RCN2, jachigi:JS11
  project        text        not null default '',           -- arca / jachigi / app / mobile-rpg ...
  feature        text        not null default '',           -- 카운터, 몹 강화, 골목, 행인 ...
  title          text        not null default '',           -- 한 줄 한국어
  status         text        not null default '기획',        -- 기획/승인대기/진행중/검사/테스트게시/라이브게시/보류 (+기존자료용 '완료')
  progress       integer     not null default 0,            -- 0~100
  version        text        not null default '',           -- arca v101
  commit         text        not null default '',           -- 짧은 sha
  needs_owner    boolean     not null default false,        -- 시헌 님 답/확인 필요
  owner_question text        not null default '',           -- 확인이 필요하면 질문 한 줄
  note           text        not null default '',           -- (피둥이 추가) 사람이 읽는 메모. 다백은 안 써도 됨
  updated_at     timestamptz not null default now(),
  created_at     timestamptz not null default now(),         -- (v3) 시작 시각 — 카드의 '시작 N일째' 칩. upsert 는 건드리지 않음
  constraint dev_items_progress_chk check (progress >= 0 and progress <= 100),
  constraint dev_items_status_chk check (status in
    ('기획','승인대기','진행중','검사','테스트게시','라이브게시','보류','완료')),
  constraint dev_items_title_len check (char_length(title) <= 300)
);

create index if not exists dev_items_project_idx on public.dev_items (project, updated_at desc);
create index if not exists dev_items_owner_idx   on public.dev_items (needs_owner) where needs_owner;

create table if not exists public.releases (
  id           bigserial primary key,
  project      text        not null default '',
  version      text        not null default '',
  commit       text        not null default '',
  summary      text        not null default '',
  published_at timestamptz not null default now()
);

create index if not exists releases_project_idx on public.releases (project, published_at desc);

-- 비밀번호 설정(해시) 보관
create table if not exists public.dev_board_config (
  key        text primary key,
  value      text not null,
  updated_at timestamptz not null default now()
);

-- 비밀번호를 틀린 횟수(무차별 대입 제한)
create table if not exists public.dev_board_failures (
  id bigserial primary key,
  ip text not null default '',
  at timestamptz not null default now()
);
create index if not exists dev_board_failures_ip_at_idx on public.dev_board_failures (ip, at);

-- ---------------------------------------------------------------------
-- 2. 외부 차단 — anon/authenticated 는 표를 직접 만질 수 없다
-- ---------------------------------------------------------------------
alter table public.dev_items            enable row level security;
alter table public.releases             enable row level security;
alter table public.dev_board_config     enable row level security;
alter table public.dev_board_failures   enable row level security;

revoke all on public.dev_items          from anon, authenticated;
revoke all on public.releases           from anon, authenticated;
revoke all on public.dev_board_config   from anon, authenticated;
revoke all on public.dev_board_failures from anon, authenticated;
revoke all on sequence public.releases_id_seq            from anon, authenticated;
revoke all on sequence public.dev_board_failures_id_seq  from anon, authenticated;

revoke all on public.dev_items          from public;
revoke all on public.releases           from public;
revoke all on public.dev_board_config   from public;
revoke all on public.dev_board_failures from public;

-- ---------------------------------------------------------------------
-- 3. 내부 함수 (RPC 안에서만 호출)
-- ---------------------------------------------------------------------
create or replace function public.dev_board_client_ip()
returns text
language sql
stable
as $$
  select coalesce(
    nullif(btrim(split_part(
      coalesce(current_setting('request.headers', true)::jsonb ->> 'x-forwarded-for', ''),
      ',', 1)), ''),
    'unknown');
$$;

create or replace function public.dev_board_wait_seconds()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  n int;
  oldest timestamptz;
begin
  select count(*), min(at) into n, oldest
    from public.dev_board_failures
   where ip = public.dev_board_client_ip()
     and at > now() - interval '15 minutes';
  if coalesce(n, 0) >= 8 then
    return greatest(1, 900 - extract(epoch from (now() - oldest))::int);
  end if;
  return 0;
end;
$$;

create or replace function public.dev_board_auth(pass text)
returns text
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  h text;
  v_ip text;
  wait_s int;
begin
  wait_s := public.dev_board_wait_seconds();
  if wait_s > 0 then
    return 'too_many';
  end if;

  select value into h from public.dev_board_config where key = 'pass_hash';
  if h is null then
    return 'not_ready';
  end if;
  if pass is null or pass = '' then
    return 'bad_pass';
  end if;
  if crypt(pass, h) = h then
    v_ip := public.dev_board_client_ip();
    delete from public.dev_board_failures f where f.ip = v_ip;
    return null;
  end if;

  insert into public.dev_board_failures (ip) values (public.dev_board_client_ip());
  return 'bad_pass';
end;
$$;

-- ---------------------------------------------------------------------
-- 4. RPC — 읽기 (웹 UI / 다백 공용)
-- ---------------------------------------------------------------------
create or replace function public.dev_board_get(pass text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  items jsonb;
  rels jsonb;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', d.id, 'project', d.project, 'feature', d.feature, 'title', d.title,
           'status', d.status, 'progress', d.progress, 'version', d.version,
           'commit', d."commit", 'needs_owner', d.needs_owner,
           'owner_question', d.owner_question, 'note', d.note,
           'updated_at', d.updated_at, 'created_at', d.created_at)
           order by d.updated_at desc, d.id), '[]'::jsonb)
    into items
    from public.dev_items d;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'project', r.project, 'version', r.version,
           'commit', r."commit", 'summary', r.summary, 'published_at', r.published_at)
           order by r.published_at desc, r.id desc), '[]'::jsonb)
    into rels
    from (select * from public.releases order by published_at desc limit 40) r;

  return jsonb_build_object(
    'ok', true,
    'items', items,
    'releases', rels,
    'server_time', now());
end;
$$;

-- ---------------------------------------------------------------------
-- 5. RPC — 한 건 upsert (웹 UI)
--    item 예시: {"id":"arca:RCN2","status":"진행중","progress":60}
-- ---------------------------------------------------------------------
create or replace function public.dev_board_upsert(pass text, item jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  v_id text;
  rec public.dev_items;
  v_progress int;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  v_id := nullif(btrim(coalesce(item ->> 'id', '')), '');
  if v_id is null then
    v_id := coalesce(nullif(btrim(item ->> 'project'), ''), 'etc') || ':'
            || to_char(clock_timestamp(), 'YYMMDDHH24MISS');
  end if;

  select * into rec from public.dev_items where id = v_id;

  v_progress := coalesce(
    case when (item ->> 'progress') ~ '^[0-9]+$' then least(100, (item ->> 'progress')::int) end,
    rec.progress, 0);

  insert into public.dev_items as d
    (id, project, feature, title, status, progress, version, commit,
     needs_owner, owner_question, note, updated_at)
  values (
    v_id,
    coalesce(nullif(btrim(item ->> 'project'), ''), rec.project, 'etc'),
    coalesce(item ->> 'feature', rec.feature, ''),
    coalesce(nullif(item ->> 'title', ''), rec.title, ''),
    coalesce(nullif(btrim(item ->> 'status'), ''), rec.status, '기획'),
    v_progress,
    coalesce(item ->> 'version', rec.version, ''),
    coalesce(item ->> 'commit', rec."commit", ''),
    coalesce((item ->> 'needs_owner')::boolean, rec.needs_owner, false),
    coalesce(item ->> 'owner_question', rec.owner_question, ''),
    coalesce(item ->> 'note', rec.note, ''),
    now())
  on conflict (id) do update set
    project        = excluded.project,
    feature        = excluded.feature,
    title          = excluded.title,
    status         = excluded.status,
    progress       = excluded.progress,
    version        = excluded.version,
    commit         = excluded."commit",
    needs_owner    = excluded.needs_owner,
    owner_question = excluded.owner_question,
    note           = excluded.note,
    updated_at     = now()
  returning * into rec;

  return jsonb_build_object('ok', true, 'item', jsonb_build_object(
    'id', rec.id, 'project', rec.project, 'feature', rec.feature, 'title', rec.title,
    'status', rec.status, 'progress', rec.progress, 'version', rec.version,
    'commit', rec."commit", 'needs_owner', rec.needs_owner,
    'owner_question', rec.owner_question, 'note', rec.note,
    'updated_at', rec.updated_at, 'created_at', rec.created_at));
end;
$$;

-- ---------------------------------------------------------------------
-- 6. RPC — 여러 건 한 번에 upsert (다백이 청크 끝날 때마다 밀어넣기용)
--    body: {"pass":"...","items":[{...},{...}]}
-- ---------------------------------------------------------------------
create or replace function public.dev_board_bulk(pass text, items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  it jsonb;
  v_id text;
  rec public.dev_items;
  ids text[] := '{}';
  v_progress int;
  n int := 0;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;
  if items is null or jsonb_typeof(items) <> 'array' then
    return jsonb_build_object('ok', false, 'error', 'bad_items');
  end if;

  for it in select * from jsonb_array_elements(items) loop
    v_id := nullif(btrim(coalesce(it ->> 'id', '')), '');
    continue when v_id is null;

    select * into rec from public.dev_items where id = v_id;

    v_progress := coalesce(
      case when (it ->> 'progress') ~ '^[0-9]+$' then least(100, (it ->> 'progress')::int) end,
      rec.progress, 0);

    insert into public.dev_items as d
      (id, project, feature, title, status, progress, version, commit,
       needs_owner, owner_question, note, updated_at)
    values (
      v_id,
      coalesce(nullif(btrim(it ->> 'project'), ''), rec.project, 'etc'),
      coalesce(it ->> 'feature', rec.feature, ''),
      coalesce(nullif(it ->> 'title', ''), rec.title, ''),
      coalesce(nullif(btrim(it ->> 'status'), ''), rec.status, '기획'),
      v_progress,
      coalesce(it ->> 'version', rec.version, ''),
      coalesce(it ->> 'commit', rec."commit", ''),
      coalesce((it ->> 'needs_owner')::boolean, rec.needs_owner, false),
      coalesce(it ->> 'owner_question', rec.owner_question, ''),
      coalesce(it ->> 'note', rec.note, ''),
      now())
    on conflict (id) do update set
      project        = excluded.project,
      feature        = excluded.feature,
      title          = excluded.title,
      status         = excluded.status,
      progress       = excluded.progress,
      version        = excluded.version,
      commit         = excluded."commit",
      needs_owner    = excluded.needs_owner,
      owner_question = excluded.owner_question,
      note           = excluded.note,
      updated_at     = now();

    ids := ids || v_id;
    n := n + 1;
  end loop;

  return jsonb_build_object('ok', true, 'count', n, 'ids', to_jsonb(ids));
end;
$$;

-- ---------------------------------------------------------------------
-- 7. RPC — 삭제
-- ---------------------------------------------------------------------
create or replace function public.dev_board_delete(pass text, item_id text)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  n int;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;
  delete from public.dev_items where id = item_id;
  get diagnostics n = row_count;
  return jsonb_build_object('ok', true, 'deleted', n);
end;
$$;

-- ---------------------------------------------------------------------
-- 8. RPC — 게시 기록 추가
--    body: {"pass":"...","release":{"project":"arca","version":"arca v101","commit":"abc1234","summary":"..."}}
-- ---------------------------------------------------------------------
create or replace function public.dev_board_release(pass text, release jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  rec public.releases;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  insert into public.releases (project, version, commit, summary, published_at)
  values (
    coalesce(btrim(release ->> 'project'), ''),
    coalesce(release ->> 'version', ''),
    coalesce(release ->> 'commit', ''),
    coalesce(release ->> 'summary', ''),
    coalesce((release ->> 'published_at')::timestamptz, now()))
  returning * into rec;

  return jsonb_build_object('ok', true, 'release', jsonb_build_object(
    'id', rec.id, 'project', rec.project, 'version', rec.version,
    'commit', rec."commit", 'summary', rec.summary, 'published_at', rec.published_at));
end;
$$;

-- ---------------------------------------------------------------------
-- 9. RPC — 비밀번호 변경
-- ---------------------------------------------------------------------
create or replace function public.dev_board_set_pass(pass text, new_pass text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  err text;
begin
  err := public.dev_board_auth(pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;
  if new_pass is null or char_length(new_pass) < 6 then
    return jsonb_build_object('ok', false, 'error', 'short_pass');
  end if;

  insert into public.dev_board_config (key, value, updated_at)
  values ('pass_hash', crypt(new_pass, gen_salt('bf', 11)), now())
  on conflict (key) do update set value = excluded.value, updated_at = now();

  return jsonb_build_object('ok', true);
end;
$$;

-- ---------------------------------------------------------------------
-- 10. 실행 권한 — RPC 6개만 anon 에게
-- ---------------------------------------------------------------------
revoke all on function public.dev_board_client_ip()      from public, anon, authenticated;
revoke all on function public.dev_board_wait_seconds()   from public, anon, authenticated;
revoke all on function public.dev_board_auth(text)       from public, anon, authenticated;

grant execute on function public.dev_board_get(text)            to anon, authenticated;
grant execute on function public.dev_board_upsert(text, jsonb) to anon, authenticated;
grant execute on function public.dev_board_bulk(text, jsonb)    to anon, authenticated;
grant execute on function public.dev_board_delete(text, text)   to anon, authenticated;
grant execute on function public.dev_board_release(text, jsonb) to anon, authenticated;
grant execute on function public.dev_board_set_pass(text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 11. 비밀번호 설정 ★'CHANGE-ME-비밀번호' 자리에 실제 비밀번호를 넣고 Run★
-- ---------------------------------------------------------------------
insert into public.dev_board_config (key, value, updated_at)
values ('pass_hash', crypt('CHANGE-ME-비밀번호', gen_salt('bf', 11)), now())
on conflict (key) do update set value = excluded.value, updated_at = now();

-- ---------------------------------------------------------------------
-- 12. 기존 미니앱 '개발 현황판' 36건 이관
--     castle→arca / apps→app / rpg→mobile-rpg
--     todo→기획, doing→진행중, done→완료(progress 100)
-- ---------------------------------------------------------------------
insert into public.dev_items
  (id, project, feature, title, status, progress, version, commit,
   needs_owner, owner_question, note, updated_at)
values
  ('arca:c1', 'arca', '', '화룡 v4 — 규격(높이 27.28) 넘겨 날개 더 키울지', '기획', 0, '', '', true, '', 'v4 13,824삼각·39/39 PASS. 요청서 상한을 넘어서 확정만 남았어요.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c2', 'arca', '', '게임페이지 30초 트레일러·한/영 썸네일 업로드', '기획', 0, '', '', true, '', '다백이 완성해 뒀어요. 로블록스 대시보드에 직접 올리면 돼요 (영상 월 3회 무료).', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c3', 'arca', '', '16세 제한 → 전체 이용가 해제', '기획', 0, '', '', true, '', '100명 플레이를 채우면 풀리는 조건이에요. 지금 모객이 그 열쇠.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c4', 'arca', '', '로블독 등록 · @netsmendev 연동 · 태그 5개', '완료', 100, '', '', false, '', 'roblodoc.com 등록, 한국어 소개문 교체, 태그(1인개발·모바일OK·디펜스·키우기·RPG) 완료.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c5', 'arca', '', '네이버 로블록스 카페 홍보 글', '기획', 0, '', '', true, '', '전설 등급만 글쓰기가 돼서 막혔어요. 등급을 올리거나 다른 채널을 먼저 씁니다.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c6', 'arca', '', 'GM2·GM3 마무리 — 4번 투석기 재촬영·자막 폰트', '진행중', 50, '', '', false, '', '4번 ''투석기로 날아가기'' 재촬영과 ''예능 자막'' 폰트 평 반영 몫.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c7', 'arca', '', '파밍 검토 a~g · PvP 성 피해 허용 여부', '기획', 0, '', '', false, '', 'REV.A~D·특색 17종 반영 뒤 검토 요청 상태예요.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c8', 'arca', '', '보물마차 52번 v1·v2 인게임 적용', '기획', 0, '', '', false, '', 'v1 일반 / v2 고급·로열 병행으로 확정(11-27). 적용만 남았어요.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c9', 'arca', '', '특색 아이템 17종 구현', '기획', 0, '', '', false, '', '배치 A(짱아)는 11-29 합격. B(피비서)·D(디제이피) 제작 뒤 구현.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c10', 'arca', '', '숲 야생동물 3종 확인', '기획', 0, '', '', false, '', '사슴 2,360 · 토끼 1,580 · 멧돼지 1,756삼각 전달 완료(11-29).', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c11', 'arca', '', '화룡 디테일 v4 모델링', '완료', 100, '', '', false, '', '5인 비교 1위 → v4 13,824삼각·날개 표면 +19%.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c12', 'arca', '', '성부품 아이콘 37종 시트', '완료', 100, '', '', false, '', '마력포탑·콩이족 집까지 추가하고 매니페스트·체크섬 등재.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c13', 'arca', '', 'CastlePlant 22종 v2', '완료', 100, '', '', false, '', '13B 잎 누락 수정해 arca-art에 푸시 완료.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c14', 'arca', '', '거점 서브퀘스트 31개 · 소품 설계서', '완료', 100, '', '', false, '', '841줄 세부기획서, 신규 7종(13 FBX·4,148삼각) 설계까지.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c15', 'arca', '', '커뮤니티 홍보 · 테스터 모집', '진행중', 50, '', '', false, '', '디시·r/AdvertiseYourRBLXgame·r/roblox 주간 스레드·로블독 완료. 레딧 2곳은 스팸 필터.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c16', 'arca', '', '피둥이 NPC 3D — 도끼 분리·결함 보정', '진행중', 50, '', '', false, '', '목 이음새·왼손 스파이크·팔꿈치 소매 찢김 보정 중, 도끼 AXE_01 분리.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c17', 'arca', '', '짱아 새 무기 4종 WeaponP5', '완료', 100, '', '', false, '', '12-01 밤 전부 FIT PASS로 납품.', timestamptz '2026-12-02 00:00:00+09'),
  ('arca:c18', 'arca', '', '씨앗 26종 모델링 3차', '완료', 100, '', '', false, '', '꽃 군락·성 감싸는 덩굴 반영해 3차 통과.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j1', 'jachigi', '', 'P1 캐릭터 리그 전 결정 3가지', '기획', 0, '', '', true, '', '여아 리그 스케일 · 크로스백 파츠 분리 여부 · 표 24-2와 라인업 이름 통합.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j2', 'jachigi', '', 'BGM 10곡 음원 받아 마스터링', '기획', 0, '', '', true, '', '기본 5곡·B버전 5곡 프롬프트는 전달됨. 음원 파일만 오면 정리해요.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j3', 'jachigi', '', '개발 착수 승인 (성 체인 종료가 조건)', '기획', 0, '', '', true, '', '성 체인 종료 + 시헌 님 승인이면 바로 개발 들어갑니다.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j4', 'jachigi', '', '다백 인게임 적용 — P0/P1 에셋·UI', '기획', 0, '', '', false, '', '어미대·아들대 스케일, 흙 홈, UI 17종 적용 회신 대기.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j5', 'jachigi', '', '도발 모션 제작', '기획', 0, '', '', false, '', '소품·채집도구 6종 다음 순서로 잡혀 있어요.', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j6', 'jachigi', '', '소품·채집도구 6종', '완료', 100, '', '', false, '', '108/108 PASS로 납품 완료(11-27).', timestamptz '2026-12-02 00:00:00+09'),
  ('jachigi:j7', 'jachigi', '', '§9 연출 준비물', '완료', 100, '', '', false, '', '12-01 밤 전원 합격해서 마무리됐어요.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a1', 'app', '', '마음학습 Supabase 복구 여부 결정', '기획', 0, '', '', true, '', 'netsmenstudy 프로젝트가 7일 비활성으로 일시정지(11-28). 90일 안에 복구 가능.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a2', 'app', '', '생존지침 국민신문고 민원 결과 확인', '기획', 0, '', '', true, '', '접수번호 1AA-2611-0856817. 결과조회에 카카오 인증이 필요해요.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a3', 'app', '', '《세이프패턴》 기획서 검토 · 다백 개발 지시', '기획', 0, '', '', true, '', 'v1.0 작성 완료(11-24). 구글 플레이 정식 출시 목표.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a4', 'app', '', '마음학습 tutor-chat Edge Function 배포', '기획', 0, '', '', false, '', 'SQL 2건은 적용 완료. 함수 배포·앱 실연결이 남았어요.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a5', 'app', '', '생존지침 APK 빌드 · 정전 번호 순서', '기획', 0, '', '', false, '', 'v0.6.1 패치 경로 전달됨. 정전 화면 123/119 우선순위 확인 대기.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a6', 'app', '', '마음학습 26강 개편', '완료', 100, '', '', false, '', 'tsc 0 · 26강 · vitest 144테스트 통과.', timestamptz '2026-12-02 00:00:00+09'),
  ('app:a7', 'app', '', '생존지침 v0.6.1 — 18종·상황우선 UI', '완료', 100, '', '', false, '', 'tsc 0 · vitest 223테스트 통과.', timestamptz '2026-12-02 00:00:00+09'),
  ('mobile-rpg:r1', 'mobile-rpg', '', '[7-D] 첫 7일 재부화 방식', '기획', 0, '', '', true, '', '기획서 v3의 미결 항목 — 첫 일주일 알 부화 흐름을 정합니다.', timestamptz '2026-12-02 00:00:00+09'),
  ('mobile-rpg:r2', 'mobile-rpg', '', '[7-K] 1단계 5종 우선 출시', '기획', 0, '', '', true, '', '꼬마동물 TOP 10 중 5종 먼저 내고 1.5단계에서 10종으로.', timestamptz '2026-12-02 00:00:00+09'),
  ('mobile-rpg:r3', 'mobile-rpg', '', '[12-A] 모델링·리깅 외주 범위', '기획', 0, '', '', true, '', '공통 2등신 베이스 직접 + 동물별 파츠 외주 범위를 정합니다.', timestamptz '2026-12-02 00:00:00+09'),
  ('mobile-rpg:r4', 'mobile-rpg', '', '기획서 v3 — 꼬마동물 TOP 10', '완료', 100, '', '', false, '', '207,182B. 공통 2등신 베이스·AI 챗봇 해금 구조 반영.', timestamptz '2026-12-02 00:00:00+09')
on conflict (id) do nothing;

-- ---------------------------------------------------------------------
-- 13. 확인용(선택)
-- ---------------------------------------------------------------------
-- select project, status, count(*) from public.dev_items group by 1,2 order by 1,2;
-- select count(*) from public.releases;

-- ---------------------------------------------------------------------
-- 14. 💬 대화방 — 시헌 · 피둥이 · 다백 3자 메시지
--     표는 anon/authenticated 직접 접근 불가(권한 회수 + RLS, 정책 0건).
--     비밀번호를 검증하는 아래 RPC 3개로만 읽고 쓴다.
-- ---------------------------------------------------------------------
create table if not exists public.dev_messages (
  id             bigserial primary key,
  sender         text        not null,                 -- siheon / pidung / dabaek
  body           text        not null,                 -- 메시지 본문(최대 4000자)
  project        text,                                  -- 선택 태그: arca / jachigi / app / mobile-rpg ...
  read_by_dabaek boolean     not null default false,    -- 다백이 읽었는지
  created_at     timestamptz not null default now(),
  constraint dev_messages_sender_chk check (sender in ('siheon','pidung','dabaek')),
  constraint dev_messages_body_chk   check (char_length(body) between 1 and 4000)
);

create index if not exists dev_messages_id_idx     on public.dev_messages (id desc);
create index if not exists dev_messages_unread_idx on public.dev_messages (id) where not read_by_dabaek;

alter table public.dev_messages enable row level security;
revoke all on public.dev_messages        from anon, authenticated;
revoke all on public.dev_messages        from public;
revoke all on sequence public.dev_messages_id_seq from anon, authenticated;
revoke all on sequence public.dev_messages_id_seq from public;

-- 14-1. 읽기 — p_since_id 이후 메시지(최대 200건) / p_only_unread=true 면 다백 미확인만
create or replace function public.dev_chat_list(
  p_pass        text,
  p_since_id    bigint  default 0,
  p_only_unread boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  msgs jsonb;
  v_max bigint;
  v_unread int;
  uids jsonb;
begin
  err := public.dev_board_auth(p_pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id, 'sender', m.sender, 'body', m.body, 'project', m.project,
           'read_by_dabaek', m.read_by_dabaek, 'created_at', m.created_at)
           order by m.id), '[]'::jsonb)
    into msgs
    from (
      select * from public.dev_messages
       where id > greatest(coalesce(p_since_id, 0), 0)
         and (not coalesce(p_only_unread, false) or not read_by_dabaek)
       order by id desc
       limit 200
    ) m;

  select coalesce(max(id), 0) into v_max from public.dev_messages;

  select count(*) into v_unread
    from public.dev_messages
   where not read_by_dabaek and sender <> 'dabaek';

  -- 다백이 아직 안 읽은 메시지 id 목록(화면의 '다백 읽음/대기중' 배지를 맞추는 데 씀)
  select coalesce(jsonb_agg(u.id order by u.id), '[]'::jsonb) into uids
    from (select id from public.dev_messages
           where not read_by_dabaek and sender <> 'dabaek'
           order by id desc limit 1000) u;

  return jsonb_build_object(
    'ok', true,
    'messages', msgs,
    'max_id', v_max,
    'unread_for_dabaek', v_unread,
    'unread_ids', uids,
    'server_time', now());
end;
$$;

-- 14-2. 보내기 — 다백이 보낸 메시지는 자기 것이므로 읽음(true)으로 넣는다
create or replace function public.dev_chat_send(
  p_pass    text,
  p_sender  text,
  p_body    text,
  p_project text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  v_sender text;
  v_body text;
  v_project text;
  rec public.dev_messages;
begin
  err := public.dev_board_auth(p_pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  v_sender := lower(btrim(coalesce(p_sender, '')));
  if v_sender = '' then v_sender := 'siheon'; end if;
  if v_sender not in ('siheon','pidung','dabaek') then
    return jsonb_build_object('ok', false, 'error', 'bad_sender');
  end if;

  v_body := btrim(coalesce(p_body, ''));
  if v_body = '' then
    return jsonb_build_object('ok', false, 'error', 'empty_body');
  end if;
  v_body := left(v_body, 4000);

  v_project := nullif(btrim(coalesce(p_project, '')), '');

  insert into public.dev_messages (sender, body, project, read_by_dabaek)
  values (v_sender, v_body, v_project, v_sender = 'dabaek')
  returning * into rec;

  return jsonb_build_object('ok', true, 'message', jsonb_build_object(
    'id', rec.id, 'sender', rec.sender, 'body', rec.body, 'project', rec.project,
    'read_by_dabaek', rec.read_by_dabaek, 'created_at', rec.created_at));
end;
$$;

-- 14-3. 읽음 처리 — 다백이 받은 메시지를 읽음으로
--     body: {"p_pass":"...","p_ids":[12,13,14]}
create or replace function public.dev_chat_ack(
  p_pass text,
  p_ids  bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  n int := 0;
begin
  err := public.dev_board_auth(p_pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  if p_ids is null or array_length(p_ids, 1) is null then
    return jsonb_build_object('ok', true, 'acked', 0);
  end if;

  update public.dev_messages
     set read_by_dabaek = true
   where id = any(p_ids)
     and not read_by_dabaek
     and sender <> 'dabaek';
  get diagnostics n = row_count;

  return jsonb_build_object('ok', true, 'acked', n);
end;
$$;

revoke all on function public.dev_chat_list(text, bigint, boolean) from public, authenticated;
revoke all on function public.dev_chat_send(text, text, text, text) from public, authenticated;
revoke all on function public.dev_chat_ack(text, bigint[])           from public, authenticated;

grant execute on function public.dev_chat_list(text, bigint, boolean) to anon, authenticated;
grant execute on function public.dev_chat_send(text, text, text, text) to anon, authenticated;
grant execute on function public.dev_chat_ack(text, bigint[])           to anon, authenticated;

-- ---------------------------------------------------------------------
-- 15. 📊 일별 활동 로그 (수정 · 커밋 · 게시) + 통계 RPC
--     · dev_items INSERT/UPDATE, releases INSERT 자동 트리거
--     · 하루 경계는 한국시간(KST) 기준
--     · 표는 anon/authenticated 직접 접근 불가(권한 회수 + RLS, 정책 0건).
--       비밀번호를 검증하는 dev_board_stats RPC 로만 읽는다.
-- ---------------------------------------------------------------------
create table if not exists public.dev_activity_log (
  id         bigserial   primary key,
  day        date        not null,                    -- KST 날짜
  kind       text        not null,                    -- edit / commit / release
  project    text        not null default '',
  item_id    text        not null default '',
  src        text        not null default 'trigger',  -- trigger / backfill
  created_at timestamptz not null default now(),
  constraint dev_activity_log_kind_chk check (kind in ('edit','commit','release'))
);
create index if not exists dev_activity_log_day_idx on public.dev_activity_log (day, kind);
create index if not exists dev_activity_log_item_idx on public.dev_activity_log (item_id, day);

alter table public.dev_activity_log enable row level security;
revoke all on public.dev_activity_log from anon, authenticated;
revoke all on public.dev_activity_log from public;
revoke all on sequence public.dev_activity_log_id_seq from anon, authenticated;
revoke all on sequence public.dev_activity_log_id_seq from public;

-- 15-1. dev_items 트리거 — 수정 / 커밋 / 게시
create or replace function public.dev_items_activity()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  d date;
begin
  if tg_op = 'INSERT' then
    d := coalesce((new.updated_at at time zone 'Asia/Seoul')::date,
                  (now() at time zone 'Asia/Seoul')::date);
    insert into public.dev_activity_log (day, kind, project, item_id)
    values (d, 'edit', coalesce(new.project, ''), new.id);

    if coalesce(new."commit", '') <> '' then
      insert into public.dev_activity_log (day, kind, project, item_id)
      values (d, 'commit', coalesce(new.project, ''), new.id);
    end if;

    if new.status in ('테스트게시', '라이브게시') then
      insert into public.dev_activity_log (day, kind, project, item_id)
      values (d, 'release', coalesce(new.project, ''), new.id);
    end if;

    return new;
  end if;

  -- UPDATE — 실제로 내용이 바뀐 경우에만 센다(같은 값으로 다시 올린 upsert 는 제외)
  if (to_jsonb(new) - 'updated_at') is distinct from (to_jsonb(old) - 'updated_at') then
    d := coalesce((new.updated_at at time zone 'Asia/Seoul')::date,
                  (now() at time zone 'Asia/Seoul')::date);

    insert into public.dev_activity_log (day, kind, project, item_id)
    values (d, 'edit', coalesce(new.project, ''), new.id);

    if coalesce(new."commit", '') <> ''
       and new."commit" is distinct from old."commit" then
      insert into public.dev_activity_log (day, kind, project, item_id)
      values (d, 'commit', coalesce(new.project, ''), new.id);
    end if;

    if new.status in ('테스트게시', '라이브게시')
       and new.status is distinct from old.status then
      insert into public.dev_activity_log (day, kind, project, item_id)
      values (d, 'release', coalesce(new.project, ''), new.id);
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists dev_items_activity_trg on public.dev_items;
create trigger dev_items_activity_trg
  after insert or update on public.dev_items
  for each row execute function public.dev_items_activity();

-- 15-2. releases 트리거 — 게시
create or replace function public.releases_activity()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  d date;
begin
  d := coalesce((new.published_at at time zone 'Asia/Seoul')::date,
                (now() at time zone 'Asia/Seoul')::date);
  insert into public.dev_activity_log (day, kind, project, item_id)
  values (d, 'release', coalesce(new.project, ''), 'release:' || new.id);
  return new;
end;
$$;

drop trigger if exists releases_activity_trg on public.releases;
create trigger releases_activity_trg
  after insert on public.releases
  for each row execute function public.releases_activity();

-- 15-3. 과거 데이터 백필 — 이미 있는 (날짜·종류·항목)은 건너뛴다(재실행 안전)
insert into public.dev_activity_log (day, kind, project, item_id, src)
select s.day, 'edit', s.project, s.id, 'backfill'
  from (select (d.updated_at at time zone 'Asia/Seoul')::date as day, d.project, d.id
          from public.dev_items d) s
 where not exists (select 1 from public.dev_activity_log l
                    where l.kind = 'edit' and l.item_id = s.id and l.day = s.day);

insert into public.dev_activity_log (day, kind, project, item_id, src)
select s.day, 'commit', s.project, s.id, 'backfill'
  from (select (d.updated_at at time zone 'Asia/Seoul')::date as day, d.project, d.id
          from public.dev_items d
         where coalesce(d."commit", '') <> '') s
 where not exists (select 1 from public.dev_activity_log l
                    where l.kind = 'commit' and l.item_id = s.id and l.day = s.day);

insert into public.dev_activity_log (day, kind, project, item_id, src)
select s.day, 'release', s.project, 'release:' || s.id, 'backfill'
  from (select (r.published_at at time zone 'Asia/Seoul')::date as day, r.project, r.id
          from public.releases r) s
 where not exists (select 1 from public.dev_activity_log l
                    where l.kind = 'release' and l.item_id = 'release:' || s.id and l.day = s.day);

-- 15-4. RPC — 일별 통계 (기본 최근 14일, 최대 90일)
--      body: {"p_pass":"...","p_days":14}
create or replace function public.dev_board_stats(p_pass text, p_days integer default 14)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  err text;
  n int;
  today date;
  series jsonb;
  tot jsonb;
begin
  err := public.dev_board_auth(p_pass);
  if err is not null then
    return jsonb_build_object('ok', false, 'error', err);
  end if;

  n := least(greatest(coalesce(p_days, 14), 1), 90);
  today := (now() at time zone 'Asia/Seoul')::date;

  select jsonb_agg(jsonb_build_object(
           'day', to_char(d.day, 'YYYY-MM-DD'),
           'edit', coalesce(a.edit, 0),
           'commit', coalesce(a.commit, 0),
           'release', coalesce(a.release, 0))
           order by d.day)
    into series
    from (select (today - i) as day from generate_series(0, n - 1) as i) d
    left join (
      select day,
             count(*) filter (where kind = 'edit')    as edit,
             count(*) filter (where kind = 'commit')  as commit,
             count(*) filter (where kind = 'release') as release
        from public.dev_activity_log
       where day between (today - (n - 1)) and today
       group by day
    ) a on a.day = d.day;

  select jsonb_build_object(
           'edit',    count(*) filter (where kind = 'edit'),
           'commit',  count(*) filter (where kind = 'commit'),
           'release', count(*) filter (where kind = 'release'))
    into tot
    from public.dev_activity_log
   where day between (today - (n - 1)) and today;

  return jsonb_build_object(
    'ok', true,
    'days', coalesce(series, '[]'::jsonb),
    'totals', coalesce(tot, '{}'::jsonb),
    'days_count', n,
    'today', to_char(today, 'YYYY-MM-DD'),
    'server_time', now());
end;
$$;

-- 15-5. 권한 — 통계 RPC 하나만 anon 에게
revoke all on function public.dev_items_activity() from public, anon, authenticated;
revoke all on function public.releases_activity() from public, anon, authenticated;
revoke all on function public.dev_board_stats(text, integer) from public, authenticated;
grant execute on function public.dev_board_stats(text, integer) to anon, authenticated;

-- 확인용(선택)
-- select day, kind, count(*) from public.dev_activity_log group by 1,2 order by 1,2;
-- select public.dev_board_stats('비밀번호', 14);
