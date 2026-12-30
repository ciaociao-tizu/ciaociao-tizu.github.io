-- 家事合作任務板｜資料庫更新 5：每家自己的區域清單
-- 用法：Supabase 左側 SQL Editor → New query → 整份貼上 → Run。
--       需要先跑過更新 4（或更新 1～4）。可重複執行，不會刪掉任何既有資料。
-- 內容：
--   每個家庭可以新增、刪除自己的區域（例如餐廳、車庫）。
--   沒設定過的家庭照舊用 10 個預設區域；只有「其他」不能刪。
--   刪除有家事的區域時，未完成的家事會在同一個操作裡移到「其他」，家事不會被刪。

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

notify pgrst, 'reload schema';
