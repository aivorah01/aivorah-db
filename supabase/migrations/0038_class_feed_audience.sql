alter table public.class_portfolio_posts
  drop constraint class_portfolio_posts_visibility_check,
  drop constraint class_portfolio_posts_kind_check,
  add constraint class_portfolio_posts_visibility_check check (visibility in ('class', 'school', 'private', 'parents', 'targeted')),
  add constraint class_portfolio_posts_kind_check check (kind in ('activity', 'announcement', 'project', 'skill', 'achievement', 'general')),
  add column title text not null default '' check (char_length(title) <= 160),
  add column audience_student_ids uuid[] not null default '{}' check (cardinality(audience_student_ids) <= 200),
  add column referenced_post_id uuid references public.class_portfolio_posts(id) on delete set null,
  add column pinned boolean not null default false,
  add constraint class_portfolio_posts_targeted_audience_check
    check (visibility <> 'targeted' or status <> 'published' or cardinality(audience_student_ids) > 0);

alter table public.class_portfolio_attachments
  drop constraint class_portfolio_attachments_file_type_check,
  add constraint class_portfolio_attachments_file_type_check check (file_type in ('image', 'video', 'audio', 'file'));

alter table public.class_portfolio_comments
  add column reply_to uuid references public.class_portfolio_comments(id) on delete set null,
  add column referenced_post_id uuid references public.class_portfolio_posts(id) on delete set null;

-- The authenticated Class Feed service enforces the audience on every read and write.
revoke all on public.class_portfolio_posts, public.class_portfolio_attachments, public.class_portfolio_comments,
  public.class_portfolio_tags, public.class_portfolio_likes, public.class_portfolio_folders from public, anon, authenticated;

create or replace function public.save_class_portfolio_post(post_data jsonb, media jsonb, tags uuid[], draft_id uuid default null)
returns public.class_portfolio_posts
language plpgsql
set search_path = ''
as $$
declare
  saved public.class_portfolio_posts;
  incoming public.class_portfolio_posts;
begin
  incoming := jsonb_populate_record(null::public.class_portfolio_posts, post_data);
  incoming.title := coalesce(incoming.title, '');
  incoming.audience_student_ids := coalesce(incoming.audience_student_ids, '{}');
  if draft_id is null then
    insert into public.class_portfolio_posts
      (school_id, grade, section, caption, status, created_by, folder_id, visibility, kind, learning_outcomes, title, audience_student_ids, referenced_post_id)
    values
      (incoming.school_id, incoming.grade, incoming.section, incoming.caption, incoming.status, incoming.created_by,
       incoming.folder_id, incoming.visibility, incoming.kind, incoming.learning_outcomes, incoming.title, incoming.audience_student_ids, incoming.referenced_post_id)
    returning * into saved;
  else
    update public.class_portfolio_posts
    set caption = incoming.caption, status = incoming.status, folder_id = incoming.folder_id,
        title = incoming.title, audience_student_ids = incoming.audience_student_ids, referenced_post_id = incoming.referenced_post_id,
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

create function public.update_class_portfolio_post_options(post_id_arg uuid, school_id_arg uuid, author_arg text, tags_arg uuid[], pinned_arg boolean)
returns boolean
language plpgsql
set search_path = ''
as $$
begin
  update public.class_portfolio_posts
     set pinned = coalesce(pinned_arg, pinned), updated_at = now()
   where id = post_id_arg and school_id = school_id_arg and created_by = author_arg and status = 'published';
  if not found then return false; end if;

  if tags_arg is not null then
    delete from public.class_portfolio_tags where post_id = post_id_arg;
    insert into public.class_portfolio_tags (post_id, student_id) select post_id_arg, unnest(tags_arg);
  end if;
  return true;
end;
$$;

revoke execute on function public.update_class_portfolio_post_options(uuid, uuid, text, uuid[], boolean)
  from public, anon, authenticated;
grant execute on function public.update_class_portfolio_post_options(uuid, uuid, text, uuid[], boolean)
  to service_role;
