alter table public.class_portfolio_posts
  add column visibility text not null default 'class' check (visibility in ('class', 'school', 'private')),
  add column kind text not null default 'activity' check (kind in ('activity', 'announcement', 'project', 'skill', 'achievement')),
  add column learning_outcomes text[] not null default '{}';

alter table public.class_portfolio_attachments
  add column storage_key text unique,
  add column file_format text;

create function public.save_class_portfolio_post(post_data jsonb, media jsonb, tags uuid[], draft_id uuid default null)
returns public.class_portfolio_posts
language plpgsql
set search_path = ''
as $$
declare
  saved public.class_portfolio_posts;
  incoming public.class_portfolio_posts;
begin
  incoming := jsonb_populate_record(null::public.class_portfolio_posts, post_data);
  if draft_id is null then
    insert into public.class_portfolio_posts
      (school_id, grade, section, caption, status, created_by, folder_id, visibility, kind, learning_outcomes)
    values
      (incoming.school_id, incoming.grade, incoming.section, incoming.caption, incoming.status, incoming.created_by,
       incoming.folder_id, incoming.visibility, incoming.kind, incoming.learning_outcomes)
    returning * into saved;
  else
    update public.class_portfolio_posts
    set caption = incoming.caption, status = incoming.status, folder_id = incoming.folder_id,
        visibility = incoming.visibility, kind = incoming.kind, learning_outcomes = incoming.learning_outcomes, updated_at = now()
    where id = draft_id and status = 'draft' and school_id = incoming.school_id and created_by = incoming.created_by
      and grade = incoming.grade and section = incoming.section
    returning * into saved;
    if not found then return null; end if;
    delete from public.class_portfolio_attachments where post_id = draft_id;
    delete from public.class_portfolio_tags where post_id = draft_id;
  end if;

  insert into public.class_portfolio_attachments
    (post_id, url, file_type, file_name, file_size, position, storage_key, file_format)
  select saved.id, coalesce(a.url, ''), a.file_type, a.file_name, a.file_size, a.position, a.storage_key, a.file_format
  from jsonb_to_recordset(media)
    as a(url text, file_type text, file_name text, file_size integer, position integer, storage_key text, file_format text);

  insert into public.class_portfolio_tags (post_id, student_id)
  select saved.id, unnest(tags);
  return saved;
end;
$$;

revoke execute on function public.save_class_portfolio_post(jsonb, jsonb, uuid[], uuid) from public, anon, authenticated;
grant execute on function public.save_class_portfolio_post(jsonb, jsonb, uuid[], uuid) to service_role;
