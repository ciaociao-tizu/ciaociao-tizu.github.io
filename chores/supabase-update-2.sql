-- 家事合作任務板｜資料庫更新 2：家事備註（用什麼清潔劑、工具）
-- 用法：Supabase 左側 SQL Editor → New query → 整份貼上 → Run。可重複執行，不會刪掉任何資料。
-- 需要先執行過 supabase-update-1.sql。
-- 內容：tasks 多一個 note 欄位（最多 300 字）；新增、編輯、讀取都帶備註；
--       週期家事做完產生下一次時，備註一起帶過去。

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

notify pgrst, 'reload schema';
