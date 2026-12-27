-- 家事合作任務板｜資料庫更新 1：支援「每 N 天」週期與開始日
-- 用法：Supabase 左側 SQL Editor → New query → 整份貼上 → Run。可重複執行，不會刪掉任何資料。
-- 內容：家事多兩個欄位（repeat_days 每幾天一次、due_on 哪天開始／下次哪天），
--       做完週期家事時，下一份會排在 N 天後，而不是馬上又出現。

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
