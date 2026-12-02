-- 👊 전과빵 (벅샷): 전과 n개를 걸고(전과 1개당 $150, 낸 돈은 사라짐) 이기면 전과 n개를 지우고, 지면 n개가 늘어난다. 여러 번 실행해도 된다.
-- 혼자 하기: 사이트가 시작(seed10k_bbang_start)·끝(seed10k_bbang_end)을 알린다. 시작할 때 낸 돈($150×n)은 돈 기록('bbang' 줄)으로 확인한다.
-- 같이 하기(2명): 게임 서버가 판이 끝나면 seed10k_bbang_mp로 이긴 사람 n개 지우고 진 사람 n개 늘린다.
create table if not exists public.seed10k_bbang (
  id bigserial primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  at timestamptz not null default now(),
  mode text, n int not null check (n between 1 and 100),
  code text,                                   -- 같이 하기 방 코드 (혼자 하기는 null)
  status text not null default 'open' check (status in ('open', 'win', 'lose')),
  ledger_id bigint unique,                     -- 혼자 하기: 낸 돈 기록 줄 (한 번만 쓴다)
  settled_at timestamptz
);
create index if not exists seed10k_bbang_user on public.seed10k_bbang (user_id, at desc);
alter table public.seed10k_bbang enable row level security;
drop policy if exists "seed10k_bbang_select" on public.seed10k_bbang;
create policy "seed10k_bbang_select" on public.seed10k_bbang for select using (user_id = auth.uid() or public.seed10k_is_admin());
revoke all on public.seed10k_bbang from anon, authenticated;
grant select on public.seed10k_bbang to authenticated;

-- 전과 늘리기·줄이기 (안에서만 쓴다). 줄일 때는 최근 것부터 지우고, 0개가 되면 랭킹의 빨간 줄도 없앤다. 늘릴 때는 빨간 줄을 붙인다
create or replace function public.seed10k_bust_add(p_uid uuid, p_d int) returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_d > 0 then
    insert into public.seed10k_busts (user_id, game) select p_uid, 'bbang' from generate_series(1, p_d);
    insert into public.seed10k_busted (user_id) select p_uid where not exists (select 1 from public.seed10k_busted where user_id = p_uid);
  elsif p_d < 0 then
    delete from public.seed10k_busts where id in (select id from public.seed10k_busts where user_id = p_uid order by at desc, id desc limit -p_d);
  end if;
  select count(*) into n from public.seed10k_busts where user_id = p_uid;
  if n = 0 then delete from public.seed10k_busted where user_id = p_uid; end if;
  return n;
end $$;
revoke all on function public.seed10k_bust_add(uuid, int) from public, anon, authenticated;

-- 혼자 하기 시작: 전과가 n개 이상이고, 최근 30분 안에 $150×n을 낸 돈 기록('bbang')이 있어야 한다. 끝내지 않은 판이 있으면 진 것으로 먼저 정산
create or replace function public.seed10k_bbang_start(p_mode text, p_n int) returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); have int; lid bigint; o record; id bigint;
begin
  if uid is null then return jsonb_build_object('ok', false, 'err', '로그인해야 합니다'); end if;
  if p_n is null or p_n < 1 or p_n > 100 then return jsonb_build_object('ok', false, 'err', '거는 전과 수가 잘못됐습니다'); end if;
  for o in select * from public.seed10k_bbang where user_id = uid and code is null and status = 'open' loop
    update public.seed10k_bbang set status = 'lose', settled_at = now() where seed10k_bbang.id = o.id;
    perform public.seed10k_bust_add(uid, o.n);
  end loop;
  select count(*) into have from public.seed10k_busts where user_id = uid;
  if have < p_n then return jsonb_build_object('ok', false, 'err', format('전과가 %s개라 %s개를 걸 수 없습니다', have, p_n)); end if;
  select l.id into lid from public.seed10k_ledger l
    where l.user_id = uid and l.why = 'bbang' and l.amt <= -150 * p_n + 0.01 and l.at > now() - interval '30 minutes'
      and not exists (select 1 from public.seed10k_bbang b where b.ledger_id = l.id)
    order by l.id desc limit 1;
  if lid is null then return jsonb_build_object('ok', false, 'err', '낸 돈 기록을 찾지 못했습니다'); end if;
  insert into public.seed10k_bbang (user_id, mode, n, ledger_id) values (uid, p_mode, p_n, lid) returning seed10k_bbang.id into id;
  return jsonb_build_object('ok', true, 'id', id);
end $$;
revoke all on function public.seed10k_bbang_start(text, int) from public, anon;
grant execute on function public.seed10k_bbang_start(text, int) to authenticated;

-- 혼자 하기 끝
create or replace function public.seed10k_bbang_end(p_id bigint, p_win boolean) returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); b record; left_n int;
begin
  select * into b from public.seed10k_bbang where id = p_id and user_id = uid and code is null and status = 'open' for update;
  if b is null then return jsonb_build_object('ok', false, 'err', '끝낼 판이 없습니다'); end if;
  update public.seed10k_bbang set status = case when p_win then 'win' else 'lose' end, settled_at = now() where id = p_id;
  left_n := public.seed10k_bust_add(uid, case when p_win then -b.n else b.n end);
  return jsonb_build_object('ok', true, 'left', left_n);
end $$;
revoke all on function public.seed10k_bbang_end(bigint, boolean) from public, anon;
grant execute on function public.seed10k_bbang_end(bigint, boolean) to authenticated;

-- 같이 하기 (게임 서버만): 이긴 사람 n개 지우고 진 사람 n개 늘린다
create or replace function public.seed10k_bbang_mp(p_win uuid, p_lose uuid, p_n int, p_code text, p_mode text) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  insert into public.seed10k_bbang (user_id, mode, n, code, status, settled_at) values (p_win, p_mode, p_n, p_code, 'win', now()), (p_lose, p_mode, p_n, p_code, 'lose', now());
  return jsonb_build_object('ok', true, 'win', public.seed10k_bust_add(p_win, -p_n), 'lose', public.seed10k_bust_add(p_lose, p_n));
end $$;
revoke all on function public.seed10k_bbang_mp(uuid, uuid, int, text, text) from public, anon, authenticated;
grant execute on function public.seed10k_bbang_mp(uuid, uuid, int, text, text) to service_role;
