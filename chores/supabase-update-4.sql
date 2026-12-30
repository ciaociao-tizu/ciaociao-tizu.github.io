-- 家事合作任務板｜資料庫更新 4：每日家事每天重新回到「今天」（一份就好，包含更新 1、2、3）
-- 用法：Supabase 左側 SQL Editor → New query → 整份貼上 → Run。
--       可重複執行，不會刪掉任何既有資料。沒跑過更新 1、2、3 也沒關係，這份都包含了。
-- 內容：
--   第 1～3 部分（＝更新 3）編輯、每 N 天週期、備註、標準照片
--   第 4 部分（新）每日家事：昨天以前認領但沒做完的，今天自動放回待認領（認領人清空、細項重置）

-- ════ 第 1 部分：編輯家事、每 N 天週期（同 supabase-update-1.sql） ════

alter table public.tasks add column if not exists repeat_days int check (repeat_days is null or repeat_days between 1 and 365);
alter table public.tasks add column if not exists due_on date;
alter table public.tasks drop constraint if exists tasks_repeat_check;
alter table public.tasks add constraint tasks_repeat_check check (repeat in ('none','daily','weekly','monthly','custom'));

create or replace function public._today() returns date
language sql stable as $$ select (now() at time zone 'Asia/Taipei')::date $$;

create or replace function public.chores_add(p_code text, p_role text, p_tasks jsonb) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t jsonb; n int := 0; d int;
begin
  if jsonb_typeof(p_tasks) <> 'array' or jsonb_array_length(p_tasks) > 40 then raise exception 'bad_input'; end if;
  if (select count(*) from public.tasks where family_id = fid and status <> 'done') + jsonb_array_length(p_tasks) > 300 then
    raise exception 'too_many';
  end if;
  for t in select * from jsonb_array_elements(p_tasks) loop
    d := nullif(t->>'repeat_days', '')::int;
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, created_by)
    values (fid, left(trim(t->>'title'), 60), left(coalesce(t->>'area','其他'), 20),
            coalesce(t->'steps','[]'::jsonb), coalesce(nullif(t->>'repeat',''),'none'), d,
            case when d is not null or nullif(t->>'start_in','') is not null
                 then public._today() + coalesce(nullif(t->>'start_in','')::int, 0) end,
            r);
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.chores_complete(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t public.tasks; gap int;
begin
  update public.tasks set status = 'done', done_by = r, done_at = now(), claimed_by = coalesce(claimed_by, r), updated_at = now()
   where family_id = fid and id = p_id and status <> 'done'
   returning * into t;
  if not found then return false; end if;
  gap := coalesce(t.repeat_days, case t.repeat when 'daily' then 1 when 'weekly' then 7 when 'monthly' then 30 end);
  if gap is not null then
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, created_by)
    values (fid, t.title, t.area,
            coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                      from jsonb_array_elements(t.steps) s), '[]'::jsonb),
            t.repeat, t.repeat_days, public._today() + gap, t.created_by);
  end if;
  return true;
end $$;

revoke execute on function public._today() from public, anon, authenticated;
grant execute on function public.chores_add(text, text, jsonb), public.chores_complete(text, text, uuid) to anon;

-- 編輯家事：名稱、區域、週期、開始日、細項（已完成的不能改；細項文字沒變的保留打勾狀態）
create or replace function public.chores_edit(p_code text, p_id uuid, p_task jsonb) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); old public.tasks; d int; rp text; s jsonb;
begin
  select * into old from public.tasks where family_id = fid and id = p_id and status <> 'done';
  if not found then return false; end if;
  if coalesce(trim(p_task->>'title'), '') = '' or jsonb_typeof(coalesce(p_task->'steps', '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(p_task->'steps', '[]'::jsonb)) > 12 then raise exception 'bad_input'; end if;
  d := nullif(p_task->>'repeat_days', '')::int;
  rp := coalesce(nullif(p_task->>'repeat', ''), 'none');
  if rp = 'none' then d := null; end if;
  select coalesce(jsonb_agg(jsonb_build_object('text', left(x->>'text', 40),
           'done', coalesce((select (o->>'done')::boolean from jsonb_array_elements(old.steps) o
                             where o->>'text' = x->>'text' limit 1), false))), '[]'::jsonb)
    into s from jsonb_array_elements(coalesce(p_task->'steps', '[]'::jsonb)) x
   where coalesce(trim(x->>'text'), '') <> '';
  update public.tasks set
    title = left(trim(p_task->>'title'), 60),
    area = left(coalesce(nullif(p_task->>'area', ''), '其他'), 20),
    repeat = rp, repeat_days = d, steps = s,
    due_on = case when rp = 'none' then null
                  when p_task ? 'start_in' and nullif(p_task->>'start_in', '') is not null
                    then public._today() + (p_task->>'start_in')::int
                  else coalesce(old.due_on, public._today()) end,
    updated_at = now()
  where id = old.id;
  return true;
end $$;
grant execute on function public.chores_edit(text, uuid, jsonb) to anon;

-- ════ 第 2 部分：家事備註（同 supabase-update-2.sql） ════

alter table public.tasks add column if not exists note text;
alter table public.tasks drop constraint if exists tasks_note_len;
alter table public.tasks add constraint tasks_note_len check (note is null or char_length(note) <= 300);

-- 讀取：每筆家事都帶 note（沒有備註時是 null）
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

-- 新增：多收 note
create or replace function public.chores_add(p_code text, p_role text, p_tasks jsonb) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t jsonb; n int := 0; d int;
begin
  if jsonb_typeof(p_tasks) <> 'array' or jsonb_array_length(p_tasks) > 40 then raise exception 'bad_input'; end if;
  if (select count(*) from public.tasks where family_id = fid and status <> 'done') + jsonb_array_length(p_tasks) > 300 then
    raise exception 'too_many';
  end if;
  for t in select * from jsonb_array_elements(p_tasks) loop
    d := nullif(t->>'repeat_days', '')::int;
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, note, created_by)
    values (fid, left(trim(t->>'title'), 60), left(coalesce(t->>'area','其他'), 20),
            coalesce(t->'steps','[]'::jsonb), coalesce(nullif(t->>'repeat',''),'none'), d,
            case when d is not null or nullif(t->>'start_in','') is not null
                 then public._today() + coalesce(nullif(t->>'start_in','')::int, 0) end,
            left(nullif(trim(t->>'note'), ''), 300),
            r);
    n := n + 1;
  end loop;
  return n;
end $$;

-- 編輯：有傳 note 就改（空白 = 清掉備註），沒傳就保留原本的
create or replace function public.chores_edit(p_code text, p_id uuid, p_task jsonb) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); old public.tasks; d int; rp text; s jsonb;
begin
  select * into old from public.tasks where family_id = fid and id = p_id and status <> 'done';
  if not found then return false; end if;
  if coalesce(trim(p_task->>'title'), '') = '' or jsonb_typeof(coalesce(p_task->'steps', '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(p_task->'steps', '[]'::jsonb)) > 12 then raise exception 'bad_input'; end if;
  d := nullif(p_task->>'repeat_days', '')::int;
  rp := coalesce(nullif(p_task->>'repeat', ''), 'none');
  if rp = 'none' then d := null; end if;
  select coalesce(jsonb_agg(jsonb_build_object('text', left(x->>'text', 40),
           'done', coalesce((select (o->>'done')::boolean from jsonb_array_elements(old.steps) o
                             where o->>'text' = x->>'text' limit 1), false))), '[]'::jsonb)
    into s from jsonb_array_elements(coalesce(p_task->'steps', '[]'::jsonb)) x
   where coalesce(trim(x->>'text'), '') <> '';
  update public.tasks set
    title = left(trim(p_task->>'title'), 60),
    area = left(coalesce(nullif(p_task->>'area', ''), '其他'), 20),
    repeat = rp, repeat_days = d, steps = s,
    due_on = case when rp = 'none' then null
                  when p_task ? 'start_in' and nullif(p_task->>'start_in', '') is not null
                    then public._today() + (p_task->>'start_in')::int
                  else coalesce(old.due_on, public._today()) end,
    note = case when p_task ? 'note' then left(nullif(trim(p_task->>'note'), ''), 300) else old.note end,
    updated_at = now()
  where id = old.id;
  return true;
end $$;

-- 完成：週期家事的下一次帶著同樣的備註
create or replace function public.chores_complete(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t public.tasks; gap int;
begin
  update public.tasks set status = 'done', done_by = r, done_at = now(), claimed_by = coalesce(claimed_by, r), updated_at = now()
   where family_id = fid and id = p_id and status <> 'done'
   returning * into t;
  if not found then return false; end if;
  gap := coalesce(t.repeat_days, case t.repeat when 'daily' then 1 when 'weekly' then 7 when 'monthly' then 30 end);
  if gap is not null then
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, note, created_by)
    values (fid, t.title, t.area,
            coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                      from jsonb_array_elements(t.steps) s), '[]'::jsonb),
            t.repeat, t.repeat_days, public._today() + gap, t.note, t.created_by);
  end if;
  return true;
end $$;

grant execute on function
  public.chores_list(text),
  public.chores_add(text, text, jsonb),
  public.chores_edit(text, uuid, jsonb),
  public.chores_complete(text, text, uuid)
to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 3 部分：標準照片（每件家事最多 3 張「收好的樣子」）
-- 照片存在資料庫裡（private），不放公開 bucket、沒有公開網址。
-- 資料表不開放直接讀寫，只能透過下面的函式，而且每次都要用家庭代碼驗證。
-- ════════════════════════════════════════════════════════════════

-- 照片跟著「這件家事」走：週期家事做完產生下一次時沿用同一個 photo_key
alter table public.tasks add column if not exists photo_key uuid;
update public.tasks set photo_key = id where photo_key is null;
alter table public.tasks alter column photo_key set default gen_random_uuid();
alter table public.tasks alter column photo_key set not null;
create index if not exists tasks_photo_key_idx on public.tasks(family_id, photo_key);

create table if not exists public.task_photos (
  id          uuid primary key default gen_random_uuid(),
  family_id   uuid not null references public.families(id) on delete cascade,
  photo_key   uuid not null,
  pos         smallint not null default 0,
  caption     text check (caption is null or char_length(caption) <= 40),
  img         bytea not null check (octet_length(img) between 200 and 460000),
  thumb       bytea not null check (octet_length(thumb) between 100 and 40000),
  created_by  text check (created_by in ('mom','dad')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists task_photos_key_idx on public.task_photos(family_id, photo_key, pos);
alter table public.task_photos enable row level security;
revoke all on public.task_photos from anon, authenticated;

-- 檢查上傳的圖片：必須是 JPEG（網頁已在手機端重新壓縮成 JPEG、去掉定位資訊）
create or replace function public._jpeg(p text, p_max int) returns bytea
language plpgsql immutable as $$
declare b bytea;
begin
  begin
    b := decode(regexp_replace(coalesce(p, ''), '^data:image/jpeg;base64,|\s', '', 'g'), 'base64');
  exception when others then raise exception 'bad_image';
  end;
  if octet_length(b) < 100 or get_byte(b, 0) <> 255 or get_byte(b, 1) <> 216 or get_byte(b, 2) <> 255 then
    raise exception 'bad_image';
  end if;
  if octet_length(b) > p_max then raise exception 'image_too_big'; end if;
  return b;
end $$;

create or replace function public._b64(b bytea) returns text
language sql immutable as $$ select replace(encode(b, 'base64'), E'\n', '') $$;

-- 這件家事的 photo_key（家事必須屬於這個家）
create or replace function public._task_key(fid uuid, p_task uuid) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare k uuid;
begin
  select photo_key into k from public.tasks where family_id = fid and id = p_task;
  if k is null then raise exception 'not_found'; end if;
  return k;
end $$;

-- 讀取：這個家所有標準照片的清單（不含圖片，很輕；v 變了代表照片換過）
create or replace function public.chores_photo_list(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'photo_key', photo_key, 'pos', pos, 'caption', caption,
                                                      'v', floor(extract(epoch from updated_at) * 1000)::bigint)
                                    order by photo_key, pos, created_at)
                   from public.task_photos where family_id = fid), '[]'::jsonb);
end $$;

-- 讀取縮圖（一次最多 60 張）
create or replace function public.chores_photo_thumbs(p_code text, p_ids uuid[]) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  if coalesce(array_length(p_ids, 1), 0) > 60 then raise exception 'bad_input'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'thumb', public._b64(thumb),
                                                      'v', floor(extract(epoch from updated_at) * 1000)::bigint))
                   from public.task_photos where family_id = fid and id = any(p_ids)), '[]'::jsonb);
end $$;

-- 讀取一張大圖
create or replace function public.chores_photo_get(p_code text, p_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r public.task_photos;
begin
  select * into r from public.task_photos where family_id = fid and id = p_id;
  if not found then raise exception 'not_found'; end if;
  return jsonb_build_object('id', r.id, 'caption', r.caption, 'img', public._b64(r.img));
end $$;

-- 新增一張（每件最多 3 張；每個家最多 150 張、合計 40MB）
create or replace function public.chores_photo_add(p_code text, p_role text, p_task uuid, p_img text, p_thumb text, p_caption text)
returns uuid
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); k uuid; b bytea; t bytea; n int; nid uuid;
begin
  k := public._task_key(fid, p_task);
  b := public._jpeg(p_img, 460000);
  t := public._jpeg(p_thumb, 40000);
  perform pg_advisory_xact_lock(hashtext(fid::text));
  select count(*) into n from public.task_photos where family_id = fid and photo_key = k;
  if n >= 3 then raise exception 'photo_limit'; end if;
  if (select count(*) from public.task_photos where family_id = fid) >= 150
     or (select coalesce(sum(octet_length(img)), 0) from public.task_photos where family_id = fid) + octet_length(b) > 40000000 then
    raise exception 'family_photo_limit';
  end if;
  insert into public.task_photos(family_id, photo_key, pos, caption, img, thumb, created_by)
  values (fid, k, coalesce((select max(pos) + 1 from public.task_photos where family_id = fid and photo_key = k), 0),
          left(nullif(trim(coalesce(p_caption, '')), ''), 40), b, t, r)
  returning id into nid;
  return nid;
end $$;

-- 更換一張（保留備註與順序）
create or replace function public.chores_photo_replace(p_code text, p_id uuid, p_img text, p_thumb text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); b bytea := public._jpeg(p_img, 460000); t bytea := public._jpeg(p_thumb, 40000);
        old int;
begin
  select octet_length(img) into old from public.task_photos where family_id = fid and id = p_id;
  if not found then return false; end if;
  if (select coalesce(sum(octet_length(img)), 0) from public.task_photos where family_id = fid) - old + octet_length(b) > 40000000 then
    raise exception 'family_photo_limit';
  end if;
  update public.task_photos set img = b, thumb = t, updated_at = now() where family_id = fid and id = p_id;
  return true;
end $$;

-- 改備註（空白 = 清掉）
create or replace function public.chores_photo_caption(p_code text, p_id uuid, p_caption text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  update public.task_photos set caption = left(nullif(trim(coalesce(p_caption, '')), ''), 40), updated_at = now()
   where family_id = fid and id = p_id;
  return found;
end $$;

-- 刪除一張
create or replace function public.chores_photo_delete(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  delete from public.task_photos where family_id = fid and id = p_id;
  return found;
end $$;

-- 刪除家事：沒有其他還沒完成的同一件家事在用時，標準照片一起刪掉
create or replace function public.chores_delete(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); k uuid;
begin
  delete from public.tasks where family_id = fid and id = p_id returning photo_key into k;
  if not found then return false; end if;
  if not exists (select 1 from public.tasks where family_id = fid and photo_key = k and status <> 'done') then
    delete from public.task_photos where family_id = fid and photo_key = k;
  end if;
  return true;
end $$;

-- 完成：週期家事的下一次沿用同一組標準照片和備註
create or replace function public.chores_complete(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t public.tasks; gap int;
begin
  update public.tasks set status = 'done', done_by = r, done_at = now(), claimed_by = coalesce(claimed_by, r), updated_at = now()
   where family_id = fid and id = p_id and status <> 'done'
   returning * into t;
  if not found then return false; end if;
  gap := coalesce(t.repeat_days, case t.repeat when 'daily' then 1 when 'weekly' then 7 when 'monthly' then 30 end);
  if gap is not null then
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, note, photo_key, created_by)
    values (fid, t.title, t.area,
            coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                      from jsonb_array_elements(t.steps) s), '[]'::jsonb),
            t.repeat, t.repeat_days, public._today() + gap, t.note, t.photo_key, t.created_by);
  end if;
  return true;
end $$;

revoke all on function public._jpeg(text, int), public._b64(bytea), public._task_key(uuid, uuid) from public, anon, authenticated;
grant execute on function
  public.chores_photo_list(text),
  public.chores_photo_thumbs(text, uuid[]),
  public.chores_photo_get(text, uuid),
  public.chores_photo_add(text, text, uuid, text, text, text),
  public.chores_photo_replace(text, uuid, text, text),
  public.chores_photo_caption(text, uuid, text),
  public.chores_photo_delete(text, uuid),
  public.chores_delete(text, uuid),
  public.chores_complete(text, text, uuid)
to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 4 部分：每日家事每天重新回到「今天」的待認領
-- 規則：每日家事（repeat = daily 或 repeat_days = 1）若是「台北時間昨天以前」認領、到今天還沒完成，
--       讀取任務板時自動放回待認領：認領人清空、細項勾選全部重置。今天才認領的不動。
-- ════════════════════════════════════════════════════════════════

alter table public.tasks add column if not exists claimed_at timestamptz;
-- 舊資料沒有認領時間：用最後更新時間推斷（今天才認領或今天剛動過的不會被誤放回）
update public.tasks set claimed_at = updated_at where status = 'claimed' and claimed_at is null;

create or replace function public.chores_claim(p_code text, p_role text, p_ids uuid[]) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); n int;
begin
  update public.tasks set status = 'claimed', claimed_by = r, claimed_at = now(), updated_at = now()
   where family_id = fid and id = any(p_ids) and status = 'open';
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.chores_takeover(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role);
begin
  update public.tasks set status = 'claimed', claimed_by = r, claimed_at = now(), updated_at = now()
   where family_id = fid and id = p_id and status <> 'done';
  return found;
end $$;

create or replace function public.chores_release(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  update public.tasks set status = 'open', claimed_by = null, claimed_at = null, updated_at = now()
   where family_id = fid and id = p_id and status = 'claimed';
  return found;
end $$;

-- 把昨天以前認領、還沒完成的每日家事放回待認領
create or replace function public._daily_reset(fid uuid) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare n int;
begin
  update public.tasks set status = 'open', claimed_by = null, claimed_at = null, updated_at = now(),
         steps = coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                           from jsonb_array_elements(steps) s), '[]'::jsonb)
   where family_id = fid and status = 'claimed'
     and (repeat = 'daily' or repeat_days = 1)
     and (coalesce(claimed_at, updated_at) at time zone 'Asia/Taipei')::date < public._today();
  get diagnostics n = row_count;
  return n;
end $$;

-- 讀取任務板：先做每日重置，再回傳（因此改成 volatile）
create or replace function public.chores_list(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  perform public._daily_reset(fid);
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) - 'family_id' order by t.created_at)
                       from public.tasks t where t.family_id = fid
                         and (t.status <> 'done' or t.done_at > now() - interval '60 days')), '[]'::jsonb),
    'thanks', coalesce((select jsonb_agg(to_jsonb(h) - 'family_id' order by h.created_at desc)
                        from (select * from public.thanks where family_id = fid
                              order by created_at desc limit 100) h), '[]'::jsonb)
  );
end $$;

revoke all on function public._daily_reset(uuid) from public, anon, authenticated;
grant execute on function
  public.chores_claim(text, text, uuid[]),
  public.chores_takeover(text, text, uuid),
  public.chores_release(text, uuid),
  public.chores_list(text)
to anon;

notify pgrst, 'reload schema';
