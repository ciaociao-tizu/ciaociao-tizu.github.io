-- 家事合作任務板｜Supabase 資料庫設定
-- 用法：在 Supabase 專案左側選 SQL Editor → New query → 整份貼上 → Run。
-- 可以重複執行（已存在的東西會略過或更新）。
-- 安全設計：資料表全部開 RLS 且不開放直接讀寫；網頁只能透過下面這些函式、
-- 並且每次都要帶家庭代碼。代碼和 email 只存雜湊值，不存原文。

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- ── 資料表 ──────────────────────────────────────────
create table if not exists public.families (
  id          uuid primary key default gen_random_uuid(),
  code_hash   text not null unique,
  email_hash  text not null unique,
  created_at  timestamptz not null default now()
);

create table if not exists public.tasks (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families(id) on delete cascade,
  title       text not null check (char_length(title) between 1 and 60),
  area        text not null default '其他',
  steps       jsonb not null default '[]'::jsonb,
  repeat      text not null default 'none' check (repeat in ('none','daily','weekly','monthly')),
  status      text not null default 'open' check (status in ('open','claimed','done')),
  claimed_by  text check (claimed_by in ('mom','dad')),
  done_by     text check (done_by in ('mom','dad')),
  done_at     timestamptz,
  created_by  text check (created_by in ('mom','dad')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists tasks_family_idx on public.tasks(family_id, status);

create table if not exists public.thanks (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families(id) on delete cascade,
  from_role   text not null check (from_role in ('mom','dad')),
  to_role     text not null check (to_role in ('mom','dad')),
  message     text not null check (char_length(message) between 1 and 200),
  task_title  text,
  created_at  timestamptz not null default now()
);
create index if not exists thanks_family_idx on public.thanks(family_id, created_at desc);

alter table public.families enable row level security;
alter table public.tasks    enable row level security;
alter table public.thanks   enable row level security;
revoke all on public.families, public.tasks, public.thanks from anon, authenticated;

-- ── 內部小工具 ──────────────────────────────────────
create or replace function public._norm_code(p_code text) returns text
language sql immutable as $$
  select upper(regexp_replace(coalesce(p_code,''), '[^A-Za-z0-9]', '', 'g'))
$$;

create or replace function public._hash(p text) returns text
language sql immutable as $$
  select encode(extensions.digest(p, 'sha256'), 'hex')
$$;

create or replace function public._family(p_code text) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid;
begin
  if char_length(public._norm_code(p_code)) <> 16 then
    raise exception 'bad_code';
  end if;
  select id into fid from public.families where code_hash = public._hash(public._norm_code(p_code));
  if fid is null then raise exception 'bad_code'; end if;
  return fid;
end $$;

create or replace function public._role(p text) returns text
language plpgsql immutable as $$
begin
  if p not in ('mom','dad') then raise exception 'bad_role'; end if;
  return p;
end $$;

-- ── 對外函式（網頁呼叫） ────────────────────────────
-- 建立我家：一個 email 一個家，回傳 16 碼代碼（只出現這一次）
create or replace function public.chores_create_family(p_email text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  em text := lower(trim(coalesce(p_email,'')));
  code text;
  b bytea;
  i int;
begin
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'bad_email'; end if;
  if exists (select 1 from public.families where email_hash = public._hash(em)) then
    raise exception 'email_exists';
  end if;
  loop
    b := extensions.gen_random_bytes(16);
    code := '';
    for i in 0..15 loop
      code := code || substr(alphabet, (get_byte(b, i) % 32) + 1, 1);
    end loop;
    exit when not exists (select 1 from public.families where code_hash = public._hash(code));
  end loop;
  insert into public.families(code_hash, email_hash) values (public._hash(code), public._hash(em));
  return code;
end $$;

create or replace function public.chores_join(p_code text) returns boolean
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform public._family(p_code);
  return true;
end $$;

create or replace function public.chores_list(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) - 'family_id' order by t.created_at)
                       from public.tasks t where t.family_id = fid
                         and (t.status <> 'done' or t.done_at > now() - interval '60 days')), '[]'::jsonb),
    'thanks', coalesce((select jsonb_agg(to_jsonb(h) - 'family_id' order by h.created_at desc)
                        from (select * from public.thanks where family_id = fid
                              order by created_at desc limit 100) h), '[]'::jsonb)
  );
end $$;

-- 新增多筆任務（一般新增、大掃除清單一鍵加入共用）
create or replace function public.chores_add(p_code text, p_role text, p_tasks jsonb) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t jsonb; n int := 0;
begin
  if jsonb_typeof(p_tasks) <> 'array' or jsonb_array_length(p_tasks) > 40 then raise exception 'bad_input'; end if;
  if (select count(*) from public.tasks where family_id = fid and status <> 'done') + jsonb_array_length(p_tasks) > 300 then
    raise exception 'too_many';
  end if;
  for t in select * from jsonb_array_elements(p_tasks) loop
    insert into public.tasks(family_id, title, area, steps, repeat, created_by)
    values (fid, left(trim(t->>'title'), 60), left(coalesce(t->>'area','其他'), 20),
            coalesce(t->'steps','[]'::jsonb), coalesce(nullif(t->>'repeat',''),'none'), r);
    n := n + 1;
  end loop;
  return n;
end $$;

-- 認領（可一次多筆＝一鍵認領）
create or replace function public.chores_claim(p_code text, p_role text, p_ids uuid[]) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); n int;
begin
  update public.tasks set status = 'claimed', claimed_by = r, updated_at = now()
   where family_id = fid and id = any(p_ids) and status = 'open';
  get diagnostics n = row_count;
  return n;
end $$;

-- 接手（對方認領的，我來做）
create or replace function public.chores_takeover(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role);
begin
  update public.tasks set status = 'claimed', claimed_by = r, updated_at = now()
   where family_id = fid and id = p_id and status <> 'done';
  return found;
end $$;

-- 放回待認領
create or replace function public.chores_release(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  update public.tasks set status = 'open', claimed_by = null, updated_at = now()
   where family_id = fid and id = p_id and status = 'claimed';
  return found;
end $$;

-- 我完成了：週期家事會自動再放一份回待認領池
create or replace function public.chores_complete(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t public.tasks;
begin
  update public.tasks set status = 'done', done_by = r, done_at = now(), claimed_by = coalesce(claimed_by, r), updated_at = now()
   where family_id = fid and id = p_id and status <> 'done'
   returning * into t;
  if not found then return false; end if;
  if t.repeat <> 'none' then
    insert into public.tasks(family_id, title, area, steps, repeat, created_by)
    values (fid, t.title, t.area,
            coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                      from jsonb_array_elements(t.steps) s), '[]'::jsonb),
            t.repeat, t.created_by);
  end if;
  return true;
end $$;

-- 勾選細項
create or replace function public.chores_step(p_code text, p_id uuid, p_index int, p_done boolean) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  update public.tasks
     set steps = jsonb_set(steps, array[p_index::text, 'done'], to_jsonb(p_done)), updated_at = now()
   where family_id = fid and id = p_id and p_index >= 0 and p_index < jsonb_array_length(steps);
  return found;
end $$;

create or replace function public.chores_delete(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  delete from public.tasks where family_id = fid and id = p_id;
  return found;
end $$;

-- 感謝留言
create or replace function public.chores_thank(p_code text, p_role text, p_message text, p_task_title text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role);
begin
  insert into public.thanks(family_id, from_role, to_role, message, task_title)
  values (fid, r, case when r = 'mom' then 'dad' else 'mom' end, left(trim(p_message), 200), left(p_task_title, 60));
  return true;
end $$;

-- ── 權限：只開放上面的對外函式給網頁 ──────────────────
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  public.chores_create_family(text),
  public.chores_join(text),
  public.chores_list(text),
  public.chores_add(text, text, jsonb),
  public.chores_claim(text, text, uuid[]),
  public.chores_takeover(text, text, uuid),
  public.chores_release(text, uuid),
  public.chores_complete(text, text, uuid),
  public.chores_step(text, uuid, int, boolean),
  public.chores_delete(text, uuid),
  public.chores_thank(text, text, text, text)
to anon;
