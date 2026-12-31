-- 家事合作任務板｜資料庫更新 9：推播通知（一份就好，包含更新 1～8）
-- 用法：Supabase 左側 SQL Editor → New query → 整份貼上 → Run。
--       可重複執行，不會刪掉任何既有資料。沒跑過更新 1～8 也沒關係，這份都包含了。
-- 內容：
--   第 1～8 部分（＝更新 8）編輯、週期、備註、標準照片、每日重置、區域、家庭成員、頭像、派工、區域圖像
--   第 9 部分（新）推播通知：手機訂閱（私有表）、有人被指派家事／感謝留言板有新留言時，由資料庫呼叫 Edge Function 送通知
-- 注意：推播的金鑰（PUSH_SECRET、VAPID 私鑰）不在這份檔案裡，另外設定。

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

-- ════ 第 5 部分：每家自己的區域（同 supabase-update-5.sql） ════

-- 家庭的區域清單（null = 還沒改過，用預設 10 區）
alter table public.families add column if not exists areas jsonb;

create or replace function public._default_areas() returns jsonb
language sql immutable as $$
  select '["廚房","浴室","臥室","客廳","玄關","後陽臺","洗衣","孩子","採買補貨","其他"]'::jsonb
$$;

-- 新增一個區域：去掉前後空白、不可空白、不可重複、最多 8 個字、每家最多 20 區；排在「其他」前面
create or replace function public.chores_area_add(p_code text, p_name text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; nm text := trim(coalesce(p_name, '')); pos int;
begin
  if nm = '' or char_length(nm) > 8 then raise exception 'bad_area'; end if;
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid for update;
  if cur ? nm then raise exception 'area_exists'; end if;
  if jsonb_array_length(cur) >= 20 then raise exception 'area_limit'; end if;
  select min(i - 1) into pos from jsonb_array_elements_text(cur) with ordinality as e(v, i) where v = '其他';
  if pos is null then
    cur := cur || jsonb_build_array(nm);
  else
    cur := (select coalesce(jsonb_agg(v order by i), '[]'::jsonb) from jsonb_array_elements(cur) with ordinality as e(v, i) where i - 1 < pos)
           || jsonb_build_array(nm)
           || (select coalesce(jsonb_agg(v order by i), '[]'::jsonb) from jsonb_array_elements(cur) with ordinality as e(v, i) where i - 1 >= pos);
  end if;
  update public.families set areas = cur where id = fid;
  return cur;
end $$;

-- 刪除一個區域：「其他」不能刪；這區未完成的家事（含已認領、還沒到期）在同一個操作裡移到「其他」
create or replace function public.chores_area_delete(p_code text, p_name text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; nm text := trim(coalesce(p_name, '')); moved int;
begin
  if nm = '其他' then raise exception 'area_keep_other'; end if;
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid for update;
  if not cur ? nm then raise exception 'area_not_found'; end if;
  update public.tasks set area = '其他', updated_at = now()
   where family_id = fid and area = nm and status <> 'done';
  get diagnostics moved = row_count;
  cur := (select coalesce(jsonb_agg(v order by i), '[]'::jsonb) from jsonb_array_elements(cur) with ordinality as e(v, i) where v #>> '{}' <> nm);
  if not cur ? '其他' then cur := cur || '["其他"]'::jsonb; end if;
  update public.families set areas = cur where id = fid;
  return jsonb_build_object('areas', cur, 'moved', moved);
end $$;

-- 讀取任務板：保留更新 4 的每日重置與既有欄位，多回傳這家的區域清單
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
                              order by created_at desc limit 100) h), '[]'::jsonb),
    'areas', (select coalesce(areas, public._default_areas()) from public.families where id = fid)
  );
end $$;

grant execute on function
  public.chores_area_add(text, text),
  public.chores_area_delete(text, text),
  public.chores_list(text)
to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 6 部分：家庭成員（成年兒女、阿公阿嬤、室友…）、自訂頭像、派工
-- 原本的「媽媽 mom／爸爸 dad」直接變成兩位成員，家事、照片、成果、感謝都沿用原本的紀錄。
-- 成員代號只用來記錄是誰；名字可以改。移除成員只是標記移除，歷史紀錄保留。
-- ════════════════════════════════════════════════════════════════

create table if not exists public.family_members (
  family_id  uuid not null references public.families(id) on delete cascade,
  key        text not null check (key ~ '^[a-z0-9_]{2,20}$'),
  name       text not null check (char_length(name) between 1 and 10),
  pos        int  not null default 0,
  removed    boolean not null default false,
  avatar     bytea check (avatar is null or octet_length(avatar) between 100 and 60000),
  avatar_v   bigint not null default 0,
  created_at timestamptz not null default now(),
  primary key (family_id, key)
);
alter table public.family_members enable row level security;
revoke all on public.family_members from anon, authenticated;

-- 既有家庭：媽媽、爸爸變成兩位成員（已經有的不重複加）
insert into public.family_members(family_id, key, name, pos) select id, 'mom', '媽媽', 0 from public.families on conflict do nothing;
insert into public.family_members(family_id, key, name, pos) select id, 'dad', '爸爸', 1 from public.families on conflict do nothing;

-- 之後新建立的家庭也自動有媽媽、爸爸
create or replace function public._family_default_members() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into public.family_members(family_id, key, name, pos) values (new.id, 'mom', '媽媽', 0), (new.id, 'dad', '爸爸', 1)
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists families_default_members on public.families;
create trigger families_default_members after insert on public.families
  for each row execute function public._family_default_members();

-- 「誰」的欄位不再只限 mom／dad，改成成員代號格式
alter table public.tasks drop constraint if exists tasks_claimed_by_check;
alter table public.tasks add constraint tasks_claimed_by_check check (claimed_by is null or claimed_by ~ '^[a-z0-9_]{2,20}$');
alter table public.tasks drop constraint if exists tasks_done_by_check;
alter table public.tasks add constraint tasks_done_by_check check (done_by is null or done_by ~ '^[a-z0-9_]{2,20}$');
alter table public.tasks drop constraint if exists tasks_created_by_check;
alter table public.tasks add constraint tasks_created_by_check check (created_by is null or created_by ~ '^[a-z0-9_]{2,20}$');
alter table public.thanks drop constraint if exists thanks_from_role_check;
alter table public.thanks add constraint thanks_from_role_check check (from_role ~ '^[a-z0-9_]{2,20}$');
alter table public.thanks drop constraint if exists thanks_to_role_check;
alter table public.thanks add constraint thanks_to_role_check check (to_role ~ '^[a-z0-9_]{2,20}$');
alter table public.task_photos drop constraint if exists task_photos_created_by_check;
alter table public.task_photos add constraint task_photos_created_by_check check (created_by is null or created_by ~ '^[a-z0-9_]{2,20}$');

-- 派工：記下是誰派的
alter table public.tasks add column if not exists assigned_by text;
alter table public.tasks drop constraint if exists tasks_assigned_by_check;
alter table public.tasks add constraint tasks_assigned_by_check check (assigned_by is null or assigned_by ~ '^[a-z0-9_]{2,20}$');

create or replace function public._role(p text) returns text
language plpgsql immutable as $$
begin
  if p is null or p !~ '^[a-z0-9_]{2,20}$' then raise exception 'bad_role'; end if;
  return p;
end $$;

-- 這個代號是不是這個家目前的成員
create or replace function public._is_member(fid uuid, k text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from public.family_members where family_id = fid and key = k and not removed)
$$;

-- 新增成員：名字 1～10 字、不和現有成員重複；每家最多 12 位。之前移除過同名的就恢復他（保留紀錄）
create or replace function public.chores_member_add(p_code text, p_name text) returns text
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); nm text := trim(coalesce(p_name, '')); k text;
begin
  if nm = '' or char_length(nm) > 10 then raise exception 'bad_member_name'; end if;
  perform 1 from public.families where id = fid for update;
  if exists (select 1 from public.family_members where family_id = fid and name = nm and not removed) then raise exception 'member_exists'; end if;
  if (select count(*) from public.family_members where family_id = fid and not removed) >= 12 then raise exception 'member_limit'; end if;
  select key into k from public.family_members where family_id = fid and name = nm and removed limit 1;
  if k is not null then
    update public.family_members set removed = false where family_id = fid and key = k;
    return k;
  end if;
  loop
    k := 'm' || substr(md5(gen_random_uuid()::text), 1, 8);
    exit when not exists (select 1 from public.family_members where family_id = fid and key = k);
  end loop;
  insert into public.family_members(family_id, key, name, pos)
  values (fid, k, nm, coalesce((select max(pos) + 1 from public.family_members where family_id = fid), 0));
  return k;
end $$;

create or replace function public.chores_member_rename(p_code text, p_key text, p_name text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); nm text := trim(coalesce(p_name, ''));
begin
  if nm = '' or char_length(nm) > 10 then raise exception 'bad_member_name'; end if;
  if exists (select 1 from public.family_members where family_id = fid and name = nm and key <> p_key and not removed) then raise exception 'member_exists'; end if;
  update public.family_members set name = nm where family_id = fid and key = p_key and not removed;
  return found;
end $$;

-- 移除成員：只標記移除，成果、感謝、照片紀錄都保留；他認領中的家事放回待認領
create or replace function public.chores_member_remove(p_code text, p_key text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  perform 1 from public.families where id = fid for update;
  if not public._is_member(fid, p_key) then return false; end if;
  if (select count(*) from public.family_members where family_id = fid and not removed) <= 1 then raise exception 'member_last'; end if;
  update public.family_members set removed = true where family_id = fid and key = p_key;
  update public.tasks set status = 'open', claimed_by = null, claimed_at = null, assigned_by = null, updated_at = now()
   where family_id = fid and claimed_by = p_key and status = 'claimed';
  return true;
end $$;

-- 頭像：網頁先在手機上壓縮成小 JPEG（去掉定位資訊）；空白 = 改回預設頭像
create or replace function public.chores_member_avatar(p_code text, p_key text, p_img text) returns bigint
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); b bytea; v bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  if not public._is_member(fid, p_key) then raise exception 'not_found'; end if;
  if coalesce(p_img, '') = '' then
    update public.family_members set avatar = null, avatar_v = 0 where family_id = fid and key = p_key;
    return 0;
  end if;
  b := public._jpeg(p_img, 60000);
  update public.family_members set avatar = b, avatar_v = v where family_id = fid and key = p_key;
  return v;
end $$;

create or replace function public.chores_member_avatars(p_code text, p_keys text[]) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  if coalesce(array_length(p_keys, 1), 0) > 30 then raise exception 'bad_input'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('key', key, 'v', avatar_v, 'img', public._b64(avatar)))
                   from public.family_members where family_id = fid and key = any(p_keys) and avatar is not null), '[]'::jsonb);
end $$;

-- 新增家事：可以直接派給某位成員（assign_to），不派就放待認領
create or replace function public.chores_add(p_code text, p_role text, p_tasks jsonb) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t jsonb; n int := 0; d int; who text;
begin
  if jsonb_typeof(p_tasks) <> 'array' or jsonb_array_length(p_tasks) > 40 then raise exception 'bad_input'; end if;
  if (select count(*) from public.tasks where family_id = fid and status <> 'done') + jsonb_array_length(p_tasks) > 300 then
    raise exception 'too_many';
  end if;
  for t in select * from jsonb_array_elements(p_tasks) loop
    d := nullif(t->>'repeat_days', '')::int;
    who := nullif(t->>'assign_to', '');
    if who is not null and not public._is_member(fid, who) then who := null; end if;
    insert into public.tasks(family_id, title, area, steps, repeat, repeat_days, due_on, note, created_by,
                             status, claimed_by, claimed_at, assigned_by)
    values (fid, left(trim(t->>'title'), 60), left(coalesce(t->>'area','其他'), 20),
            coalesce(t->'steps','[]'::jsonb), coalesce(nullif(t->>'repeat',''),'none'), d,
            case when d is not null or nullif(t->>'start_in','') is not null
                 then public._today() + coalesce(nullif(t->>'start_in','')::int, 0) end,
            left(nullif(trim(t->>'note'), ''), 300),
            r,
            case when who is null then 'open' else 'claimed' end, who,
            case when who is null then null else now() end,
            case when who is null then null else r end);
    n := n + 1;
  end loop;
  return n;
end $$;

-- 編輯家事：多了改派（assign_to：成員代號＝派給他；空白＝放回待認領；沒傳＝不動）
create or replace function public.chores_edit(p_code text, p_id uuid, p_task jsonb) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); old public.tasks; d int; rp text; s jsonb; who text; by_ text;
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
  if p_task ? 'assign_to' then
    who := nullif(p_task->>'assign_to', '');
    by_ := nullif(p_task->>'assigned_by', '');
    if by_ is not null and by_ !~ '^[a-z0-9_]{2,20}$' then by_ := null; end if;
    if who is null then
      if old.status = 'claimed' then
        update public.tasks set status = 'open', claimed_by = null, claimed_at = null, assigned_by = null where id = old.id;
      end if;
    elsif public._is_member(fid, who) and who is distinct from old.claimed_by then
      update public.tasks set status = 'claimed', claimed_by = who, claimed_at = now(), assigned_by = by_ where id = old.id;
    end if;
  end if;
  return true;
end $$;

-- 自己認領、接手、放回：不再是「被派的」
create or replace function public.chores_claim(p_code text, p_role text, p_ids uuid[]) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); n int;
begin
  update public.tasks set status = 'claimed', claimed_by = r, claimed_at = now(), assigned_by = null, updated_at = now()
   where family_id = fid and id = any(p_ids) and status = 'open';
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.chores_takeover(p_code text, p_role text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role);
begin
  update public.tasks set status = 'claimed', claimed_by = r, claimed_at = now(), assigned_by = null, updated_at = now()
   where family_id = fid and id = p_id and status <> 'done';
  return found;
end $$;

create or replace function public.chores_release(p_code text, p_id uuid) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  update public.tasks set status = 'open', claimed_by = null, claimed_at = null, assigned_by = null, updated_at = now()
   where family_id = fid and id = p_id and status = 'claimed';
  return found;
end $$;

create or replace function public._daily_reset(fid uuid) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare n int;
begin
  update public.tasks set status = 'open', claimed_by = null, claimed_at = null, assigned_by = null, updated_at = now(),
         steps = coalesce((select jsonb_agg(jsonb_build_object('text', s->>'text', 'done', false))
                           from jsonb_array_elements(steps) s), '[]'::jsonb)
   where family_id = fid and status = 'claimed'
     and (repeat = 'daily' or repeat_days = 1)
     and (coalesce(claimed_at, updated_at) at time zone 'Asia/Taipei')::date < public._today();
  get diagnostics n = row_count;
  return n;
end $$;

-- 感謝：寫給指定的成員
create or replace function public.chores_thank_to(p_code text, p_role text, p_to text, p_message text, p_task_title text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t text := public._role(p_to);
begin
  if coalesce(trim(p_message), '') = '' then raise exception 'bad_input'; end if;
  insert into public.thanks(family_id, from_role, to_role, message, task_title)
  values (fid, r, t, left(trim(p_message), 200), left(p_task_title, 60));
  return true;
end $$;

-- 讀取任務板：保留更新 4、5 的內容，多回傳成員清單（頭像另外讀）
create or replace function public.chores_list(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  perform public._daily_reset(fid);
  insert into public.family_members(family_id, key, name, pos) values (fid, 'mom', '媽媽', 0), (fid, 'dad', '爸爸', 1)
    on conflict do nothing;
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) - 'family_id' order by t.created_at)
                       from public.tasks t where t.family_id = fid
                         and (t.status <> 'done' or t.done_at > now() - interval '60 days')), '[]'::jsonb),
    'thanks', coalesce((select jsonb_agg(to_jsonb(h) - 'family_id' order by h.created_at desc)
                        from (select * from public.thanks where family_id = fid
                              order by created_at desc limit 100) h), '[]'::jsonb),
    'areas', (select coalesce(areas, public._default_areas()) from public.families where id = fid),
    'members', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'name', name, 'removed', removed, 'av', avatar_v) order by pos, created_at)
                         from public.family_members where family_id = fid), '[]'::jsonb)
  );
end $$;

revoke all on function public._is_member(uuid, text), public._family_default_members() from public, anon, authenticated;
grant execute on function
  public.chores_member_add(text, text),
  public.chores_member_rename(text, text, text),
  public.chores_member_remove(text, text),
  public.chores_member_avatar(text, text, text),
  public.chores_member_avatars(text, text[]),
  public.chores_add(text, text, jsonb),
  public.chores_edit(text, uuid, jsonb),
  public.chores_claim(text, text, uuid[]),
  public.chores_takeover(text, text, uuid),
  public.chores_release(text, uuid),
  public.chores_thank_to(text, text, text, text, text),
  public.chores_list(text)
to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 7 部分：多選後一次派給某位成員（只派還沒人認領的，記下派工人）
-- ════════════════════════════════════════════════════════════════
create or replace function public.chores_assign(p_code text, p_role text, p_ids uuid[], p_to text) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role); t text := public._role(p_to); n int;
begin
  if not public._is_member(fid, t) then raise exception 'not_found'; end if;
  if coalesce(array_length(p_ids, 1), 0) > 100 then raise exception 'bad_input'; end if;
  update public.tasks set status = 'claimed', claimed_by = t, claimed_at = now(), assigned_by = case when t = r then null else r end, updated_at = now()
   where family_id = fid and id = any(p_ids) and status = 'open';
  get diagnostics n = row_count;
  return n;
end $$;

grant execute on function public.chores_assign(text, text, uuid[], text) to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 8 部分：區域改名、調整順序、自訂區域圖像（內建 emoji 或自己的照片）
-- ════════════════════════════════════════════════════════════════
create table if not exists public.family_area_meta (
  family_id uuid not null references public.families(id) on delete cascade,
  name      text not null check (char_length(name) between 1 and 8),
  emoji     text check (emoji is null or char_length(emoji) <= 8),
  img       bytea check (img is null or octet_length(img) between 100 and 45000),
  img_v     bigint not null default 0,
  primary key (family_id, name)
);
alter table public.family_area_meta enable row level security;
revoke all on public.family_area_meta from anon, authenticated;

-- 改名：清單、家事（含已完成的紀錄）、圖像一起改，同一個操作完成。「其他」不能改名
create or replace function public.chores_area_rename(p_code text, p_old text, p_new text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; o text := trim(coalesce(p_old, '')); n text := trim(coalesce(p_new, ''));
begin
  if o = '其他' then raise exception 'area_keep_other'; end if;
  if n = '' or char_length(n) > 8 then raise exception 'bad_area'; end if;
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid for update;
  if not cur ? o then raise exception 'area_not_found'; end if;
  if o = n then return cur; end if;
  if cur ? n then raise exception 'area_exists'; end if;
  cur := (select jsonb_agg(case when v #>> '{}' = o then to_jsonb(n) else v end order by i) from jsonb_array_elements(cur) with ordinality as e(v, i));
  update public.families set areas = cur where id = fid;
  update public.tasks set area = n where family_id = fid and area = o;
  delete from public.family_area_meta where family_id = fid and name = n;
  update public.family_area_meta set name = n where family_id = fid and name = o;
  return cur;
end $$;

-- 調整順序：往前（-1）或往後（+1）移一格；「其他」固定在最後
create or replace function public.chores_area_move(p_code text, p_name text, p_dir int) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; arr text[]; i int; j int; tmp text;
begin
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid for update;
  select array_agg(v order by k) into arr from jsonb_array_elements_text(cur) with ordinality as e(v, k);
  i := array_position(arr, trim(coalesce(p_name, '')));
  if i is null then raise exception 'area_not_found'; end if;
  j := i + case when p_dir < 0 then -1 else 1 end;
  if j < 1 or j > array_length(arr, 1) or arr[i] = '其他' or arr[j] = '其他' then return cur; end if;
  tmp := arr[i]; arr[i] := arr[j]; arr[j] := tmp;
  cur := to_jsonb(arr);
  update public.families set areas = cur where id = fid;
  return cur;
end $$;

-- 區域圖像：emoji 或照片（網頁先在手機上壓成小 JPEG、去掉定位資訊）；兩個都空白 = 用回預設圖示
create or replace function public.chores_area_icon(p_code text, p_name text, p_emoji text, p_img text) returns bigint
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; nm text := trim(coalesce(p_name, '')); e text := nullif(trim(coalesce(p_emoji, '')), '');
        b bytea; v bigint := 0;
begin
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid;
  if not cur ? nm and not exists (select 1 from public.tasks where family_id = fid and area = nm and status <> 'done') then raise exception 'area_not_found'; end if;
  if e is not null and char_length(e) > 8 then raise exception 'bad_input'; end if;
  if coalesce(p_img, '') <> '' then b := public._jpeg(p_img, 45000); v := floor(extract(epoch from clock_timestamp()) * 1000)::bigint; end if;
  if e is null and b is null then
    delete from public.family_area_meta where family_id = fid and name = nm;
    return 0;
  end if;
  insert into public.family_area_meta(family_id, name, emoji, img, img_v) values (fid, nm, e, b, v)
  on conflict (family_id, name) do update set emoji = excluded.emoji, img = excluded.img, img_v = excluded.img_v;
  return v;
end $$;

create or replace function public.chores_area_icons(p_code text, p_names text[]) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  if coalesce(array_length(p_names, 1), 0) > 30 then raise exception 'bad_input'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('name', name, 'v', img_v, 'img', public._b64(img)))
                   from public.family_area_meta where family_id = fid and name = any(p_names) and img is not null), '[]'::jsonb);
end $$;

-- 刪除區域：保留更新 5 的行為（家事移到「其他」），並一起刪掉這區的圖像
create or replace function public.chores_area_delete(p_code text, p_name text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); cur jsonb; nm text := trim(coalesce(p_name, '')); moved int;
begin
  if nm = '其他' then raise exception 'area_keep_other'; end if;
  select coalesce(areas, public._default_areas()) into cur from public.families where id = fid for update;
  if not cur ? nm then raise exception 'area_not_found'; end if;
  update public.tasks set area = '其他', updated_at = now()
   where family_id = fid and area = nm and status <> 'done';
  get diagnostics moved = row_count;
  cur := (select coalesce(jsonb_agg(v order by i), '[]'::jsonb) from jsonb_array_elements(cur) with ordinality as e(v, i) where v #>> '{}' <> nm);
  if not cur ? '其他' then cur := cur || '["其他"]'::jsonb; end if;
  update public.families set areas = cur where id = fid;
  delete from public.family_area_meta where family_id = fid and name = nm;
  return jsonb_build_object('areas', cur, 'moved', moved);
end $$;

-- 讀取任務板：保留更新 4～7 的內容，多回傳區域圖像資訊（照片另外讀）
create or replace function public.chores_list(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  perform public._daily_reset(fid);
  insert into public.family_members(family_id, key, name, pos) values (fid, 'mom', '媽媽', 0), (fid, 'dad', '爸爸', 1)
    on conflict do nothing;
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) - 'family_id' order by t.created_at)
                       from public.tasks t where t.family_id = fid
                         and (t.status <> 'done' or t.done_at > now() - interval '60 days')), '[]'::jsonb),
    'thanks', coalesce((select jsonb_agg(to_jsonb(h) - 'family_id' order by h.created_at desc)
                        from (select * from public.thanks where family_id = fid
                              order by created_at desc limit 100) h), '[]'::jsonb),
    'areas', (select coalesce(areas, public._default_areas()) from public.families where id = fid),
    'members', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'name', name, 'removed', removed, 'av', avatar_v) order by pos, created_at)
                         from public.family_members where family_id = fid), '[]'::jsonb),
    'area_meta', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'emoji', emoji, 'v', img_v))
                           from public.family_area_meta where family_id = fid), '[]'::jsonb)
  );
end $$;

grant execute on function
  public.chores_area_rename(text, text, text),
  public.chores_area_move(text, text, int),
  public.chores_area_icon(text, text, text, text),
  public.chores_area_icons(text, text[]),
  public.chores_area_delete(text, text),
  public.chores_list(text)
to anon;

-- ════════════════════════════════════════════════════════════════
-- 第 9 部分：推播通知（Web Push）
-- 手機在設定裡按「開啟通知」才會訂閱；訂閱資料只有資料庫自己讀得到（不開放直接讀表）。
-- 送通知：資料庫觸發器 → pg_net 呼叫 Edge Function chores-push（用 push_config 的 secret 驗證）→ 推播服務。
-- 還沒設定 push_config 的 secret 時，什麼都不會送，也不影響原本的功能。
-- ════════════════════════════════════════════════════════════════
do $$ begin
  create extension if not exists pg_net;
exception when others then raise notice 'pg_net 無法啟用：%', sqlerrm;
end $$;

create table if not exists public.push_subs (
  endpoint    text primary key check (char_length(endpoint) <= 1000 and endpoint ~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|push\.services\.mozilla\.com|[a-z0-9.-]+\.push\.apple\.com|[a-z0-9.-]+\.notify\.windows\.com)/'),
  family_id   uuid not null references public.families(id) on delete cascade,
  member_key  text not null check (member_key ~ '^[a-z0-9_]{2,20}$'),
  p256dh      text not null check (char_length(p256dh) between 40 and 200),
  auth        text not null check (char_length(auth) between 10 and 60),
  lang        text not null default 'zh' check (lang in ('zh', 'en')),
  want_assign boolean not null default true,
  want_thanks boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  last_status int,
  last_at     timestamptz
);
create index if not exists push_subs_family_idx on public.push_subs(family_id, member_key);
alter table public.push_subs enable row level security;
revoke all on public.push_subs from anon, authenticated;

create table if not exists public.push_config (k text primary key, v text not null);
alter table public.push_config enable row level security;
revoke all on public.push_config from anon, authenticated;
insert into public.push_config(k, v) values ('url', 'https://ysfvsqssgwcbdttglldr.supabase.co/functions/v1/chores-push')
  on conflict (k) do nothing;

-- 開啟／更新這支手機的通知（同一支手機換家、換身分、換語言都會更新）
create or replace function public.chores_push_sub(p_code text, p_role text, p_endpoint text, p_p256dh text, p_auth text,
                                                  p_lang text, p_assign boolean, p_thanks boolean) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code); r text := public._role(p_role);
begin
  if not public._is_member(fid, r) then raise exception 'not_found'; end if;
  if (select count(*) from public.push_subs where family_id = fid and endpoint <> coalesce(p_endpoint, '')) >= 40 then raise exception 'too_many'; end if;
  insert into public.push_subs(endpoint, family_id, member_key, p256dh, auth, lang, want_assign, want_thanks)
  values (p_endpoint, fid, r, p_p256dh, p_auth, case when p_lang = 'en' then 'en' else 'zh' end, coalesce(p_assign, true), coalesce(p_thanks, true))
  on conflict (endpoint) do update set family_id = excluded.family_id, member_key = excluded.member_key, p256dh = excluded.p256dh,
    auth = excluded.auth, lang = excluded.lang, want_assign = excluded.want_assign, want_thanks = excluded.want_thanks, updated_at = now();
  return (select jsonb_build_object('assign', want_assign, 'thanks', want_thanks, 'last_status', last_status, 'last_at', last_at)
            from public.push_subs where endpoint = p_endpoint);
exception when check_violation then raise exception 'bad_input';
end $$;

create or replace function public.chores_push_unsub(p_code text, p_endpoint text) returns boolean
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  delete from public.push_subs where endpoint = p_endpoint and family_id = fid;
  return found;
end $$;

create or replace function public.chores_push_status(p_code text, p_endpoint text) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  return (select jsonb_build_object('member', member_key, 'lang', lang, 'assign', want_assign, 'thanks', want_thanks, 'last_status', last_status, 'last_at', last_at)
            from public.push_subs where endpoint = p_endpoint and family_id = fid);
end $$;

-- Edge Function 送完回報結果（用 secret 驗證）；推播服務說訂閱已失效（404／410）就刪掉
create or replace function public.chores_push_result(p_secret text, p_results jsonb) returns integer
language plpgsql volatile security definer set search_path = public, extensions as $$
declare s text; x jsonb; n int := 0; st int;
begin
  select v into s from public.push_config where k = 'secret';
  if s is null or p_secret is distinct from s then raise exception 'forbidden'; end if;
  for x in select * from jsonb_array_elements(coalesce(p_results, '[]'::jsonb)) limit 100 loop
    st := coalesce((x->>'status')::int, 0);
    if st in (404, 410) then delete from public.push_subs where endpoint = x->>'endpoint';
    else update public.push_subs set last_status = st, last_at = now() where endpoint = x->>'endpoint'; end if;
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public._member_name(fid uuid, k text) returns text
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select name from public.family_members where family_id = fid and key = k),
                  case k when 'mom' then '媽媽' when 'dad' then '爸爸' else '家人' end)
$$;

create or replace function public._push_send(p jsonb) returns void
language plpgsql volatile security definer set search_path = public, extensions as $$
declare u text; s text;
begin
  if jsonb_array_length(coalesce(p->'to', '[]'::jsonb)) = 0 then return; end if;
  select v into u from public.push_config where k = 'url';
  select v into s from public.push_config where k = 'secret';
  if u is null or s is null then return; end if;
  perform net.http_post(url := u, body := p,
                        headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', s),
                        timeout_milliseconds := 10000);
exception when others then raise warning 'push 沒送出：%', sqlerrm;
end $$;

create or replace function public._push_targets(fid uuid, keys text[], kind text, skip text) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('endpoint', endpoint, 'p256dh', p256dh, 'auth', auth, 'lang', lang, 'member_key', member_key)), '[]'::jsonb)
    from public.push_subs
   where family_id = fid
     and (keys is null or member_key = any(keys))
     and (skip is null or member_key <> skip)
     and case kind when 'assign' then want_assign else want_thanks end
$$;

-- 指派：同一次操作指派很多項只送一則（「媽媽派給你 5 項：…」）；自己認領、自己派給自己不送
-- 做法：先記到 push_outbox，交易結束時（deferred）同一次操作、同一位收件人合併成一則送出
create table if not exists public.push_outbox (
  id         bigserial primary key,
  txid       bigint not null default txid_current(),
  family_id  uuid not null references public.families(id) on delete cascade,
  to_key     text not null,
  from_key   text not null,
  title      text not null,
  created_at timestamptz not null default now()
);
alter table public.push_outbox enable row level security;
revoke all on public.push_outbox from anon, authenticated;

create or replace function public._push_on_assign() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    if new.status = 'claimed' and new.claimed_by is not null and new.assigned_by is not null and new.assigned_by <> new.claimed_by
       and (tg_op = 'INSERT' or old.status <> 'claimed' or old.claimed_by is distinct from new.claimed_by or old.assigned_by is distinct from new.assigned_by)
       and exists (select 1 from public.push_subs where family_id = new.family_id and member_key = new.claimed_by and want_assign) then
      insert into public.push_outbox(family_id, to_key, from_key, title) values (new.family_id, new.claimed_by, new.assigned_by, new.title);
    end if;
  exception when others then raise warning 'push 指派通知略過：%', sqlerrm;
  end;
  return null;
end $$;

create or replace function public._push_flush() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare c int; t text[];
begin
  begin
    with d as (delete from public.push_outbox
                where txid = new.txid and family_id = new.family_id and to_key = new.to_key and from_key = new.from_key
                returning id, title)
    select count(*)::int, (array_agg(title order by id))[1:3] into c, t from d;
    if c > 0 then
      perform public._push_send(jsonb_build_object('kind', 'assign', 'from', public._member_name(new.family_id, new.from_key), 'count', c, 'titles', to_jsonb(t),
                                                   'to', public._push_targets(new.family_id, array[new.to_key], 'assign', null)));
    end if;
  exception when others then raise warning 'push 指派通知略過：%', sqlerrm;
  end;
  return null;
end $$;

drop trigger if exists tasks_push_assign_ins on public.tasks;
drop trigger if exists tasks_push_assign_upd on public.tasks;
drop trigger if exists tasks_push_assign on public.tasks;
create trigger tasks_push_assign after insert or update on public.tasks for each row execute function public._push_on_assign();
drop trigger if exists push_outbox_flush on public.push_outbox;
create constraint trigger push_outbox_flush after insert on public.push_outbox deferrable initially deferred
  for each row execute function public._push_flush();

-- 感謝留言：通知其他所有開了留言通知的人（留言的人自己不收）
create or replace function public._push_on_thanks() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    perform public._push_send(jsonb_build_object('kind', 'thanks', 'from', public._member_name(new.family_id, new.from_role),
                                                 'to_key', new.to_role, 'to_name', public._member_name(new.family_id, new.to_role),
                                                 'message', left(new.message, 120),
                                                 'to', public._push_targets(new.family_id, null, 'thanks', new.from_role)));
  exception when others then raise warning 'push 留言通知略過：%', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists thanks_push on public.thanks;
create trigger thanks_push after insert on public.thanks for each row execute function public._push_on_thanks();

-- 讀取任務板：保留更新 4～8 的內容，多回傳「通知功能是否已設定好」
create or replace function public.chores_list(p_code text) returns jsonb
language plpgsql volatile security definer set search_path = public, extensions as $$
declare fid uuid := public._family(p_code);
begin
  perform public._daily_reset(fid);
  insert into public.family_members(family_id, key, name, pos) values (fid, 'mom', '媽媽', 0), (fid, 'dad', '爸爸', 1)
    on conflict do nothing;
  return jsonb_build_object(
    'tasks', coalesce((select jsonb_agg(to_jsonb(t) - 'family_id' order by t.created_at)
                       from public.tasks t where t.family_id = fid
                         and (t.status <> 'done' or t.done_at > now() - interval '60 days')), '[]'::jsonb),
    'thanks', coalesce((select jsonb_agg(to_jsonb(h) - 'family_id' order by h.created_at desc)
                        from (select * from public.thanks where family_id = fid
                              order by created_at desc limit 100) h), '[]'::jsonb),
    'areas', (select coalesce(areas, public._default_areas()) from public.families where id = fid),
    'members', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'name', name, 'removed', removed, 'av', avatar_v) order by pos, created_at)
                         from public.family_members where family_id = fid), '[]'::jsonb),
    'area_meta', coalesce((select jsonb_agg(jsonb_build_object('name', name, 'emoji', emoji, 'v', img_v))
                           from public.family_area_meta where family_id = fid), '[]'::jsonb),
    'push_ready', exists (select 1 from public.push_config where k = 'secret') and exists (select 1 from public.push_config where k = 'url')
  );
end $$;

revoke all on function public._push_send(jsonb), public._push_targets(uuid, text[], text, text), public._member_name(uuid, text) from public, anon, authenticated;
grant execute on function
  public.chores_push_sub(text, text, text, text, text, text, boolean, boolean),
  public.chores_push_unsub(text, text),
  public.chores_push_status(text, text),
  public.chores_push_result(text, jsonb),
  public.chores_list(text)
to anon;

notify pgrst, 'reload schema';
