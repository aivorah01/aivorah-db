-- 0040_timetable_management.sql
-- Timetable management: separate Teacher and Class timetables with drafts,
-- version history, a school bell schedule (Period Settings) and one atomic
-- publish step that keeps the live class timetables in step.
--
-- What stays the same: public.class_timetables + public.timetable_slots are
-- still THE live class timetables. The attendance, school-admin (class
-- portfolio) and schedule services read them directly, so they keep working
-- unchanged. They are now written only by the publish functions below (and by
-- the legacy edit endpoints, which go through the same functions).
--
-- What is new:
--   * timetable_period_settings  the school's bell schedule (working days, periods,
--                                breaks, lunch, assembly...), optionally per programme/grade
--   * timetable_versions         every draft and published version of a class or
--                                teacher timetable (entries kept as a snapshot)
--   * timetable_school_state     a per-school publish counter: publishing checks
--                                that nothing else was published since the
--                                admin's conflict check ran (optimistic concurrency)
--   * timetable_publish()        publishes several drafts in ONE transaction; a
--                                failure leaves every published timetable as it was
--   * timetable_activate_due()   makes versions scheduled for a future date live
--   * notification type 'timetable_updated'
-- Existing class timetables are copied into timetable_versions as published
-- version 1 (source 'legacy'), so their history starts from what is live today.
-- Additive only; nothing is dropped or rewritten.

-- ------------------------------------------------------------ period settings
create table if not exists "public"."timetable_period_settings" (
  "id"           uuid primary key default gen_random_uuid(),
  "school_id"    uuid not null references public.schools(id) on delete cascade,
  -- '' = the whole school; otherwise a programme (e.g. 'PYP') or a grade name
  -- that has its own bell schedule.
  "scope"        text not null default '',
  "working_days" text[] not null default array['MON','TUE','WED','THU','FRI']::text[],
  -- [{ id, code, name, start 'HH:MM', end 'HH:MM', type }] in day order.
  -- type: class | break | lunch | assembly | activity | free
  "periods"      jsonb not null default '[]'::jsonb,
  "revision"     integer not null default 1,
  "updated_by"   text,
  "created_at"   timestamptz not null default now(),
  "updated_at"   timestamptz not null default now(),
  constraint timetable_period_settings_scope_uniq unique (school_id, scope),
  constraint timetable_period_settings_days_check
    check (working_days <@ array['MON','TUE','WED','THU','FRI','SAT','SUN']::text[] and cardinality(working_days) > 0),
  constraint timetable_period_settings_periods_array check (jsonb_typeof(periods) = 'array')
);
alter table "public"."timetable_period_settings" enable row level security;
revoke all on "public"."timetable_period_settings" from anon, authenticated;
grant select, insert, update, delete on "public"."timetable_period_settings" to service_role;

-- ------------------------------------------------------------ publish counter
create table if not exists "public"."timetable_school_state" (
  "school_id"        uuid primary key references public.schools(id) on delete cascade,
  "publish_revision" bigint not null default 0,
  "updated_at"       timestamptz not null default now()
);
alter table "public"."timetable_school_state" enable row level security;
revoke all on "public"."timetable_school_state" from anon, authenticated;
grant select, insert, update on "public"."timetable_school_state" to service_role;

-- ------------------------------------------------------------------ versions
create table if not exists "public"."timetable_versions" (
  "id"                  uuid primary key default gen_random_uuid(),
  "school_id"           uuid not null references public.schools(id) on delete cascade,
  "kind"                text not null check (kind in ('class', 'teacher')),
  "grade"               text,
  "section"             text,
  "teacher_id"          uuid references public.users(id) on delete cascade,
  -- 'class:<grade>|<section>' or 'teacher:<teacher uuid>'; one timeline per target.
  "target_key"          text not null,
  "version_no"          integer not null,
  "status"              text not null default 'draft'
                        check (status in ('draft', 'scheduled', 'published', 'superseded', 'discarded')),
  "title"               text,
  -- Snapshot of the bell schedule this version was made with (same shape as settings periods).
  "period_defs"         jsonb not null default '[]'::jsonb,
  "working_days"        text[] not null default array['MON','TUE','WED','THU','FRI']::text[],
  -- [{ id, sessionKey, day, periodId, periodCode, type, subject, teacherId, grade, section, room, notes, ... }]
  "entries"             jsonb not null default '[]'::jsonb,
  -- Null = live as soon as it is published; a future date = scheduled until then.
  "effective_from"      date,
  -- The version that was live when this one went live (history chain).
  "previous_version_id" uuid references public.timetable_versions(id) on delete set null,
  -- The published/scheduled version this draft was started from. Publishing
  -- fails if another version was published for the same target since.
  "based_on_version_id" uuid references public.timetable_versions(id) on delete set null,
  "restored_from_id"    uuid references public.timetable_versions(id) on delete set null,
  "source"              text not null default 'edit' check (source in ('upload', 'edit', 'pdf', 'restore', 'legacy')),
  "source_file_name"    text,
  "validation"          jsonb,
  -- Bumped on every save: a stale editor cannot overwrite newer changes.
  "revision"            integer not null default 1,
  "created_by"          text,
  "updated_by"          text,
  "published_by"        text,
  "created_at"          timestamptz not null default now(),
  "updated_at"          timestamptz not null default now(),
  "published_at"        timestamptz,
  constraint timetable_versions_number_uniq unique (school_id, target_key, version_no),
  constraint timetable_versions_target_check check (
    (kind = 'class' and grade is not null and section is not null and teacher_id is null and target_key = 'class:' || grade || '|' || section)
    or (kind = 'teacher' and teacher_id is not null and target_key = 'teacher:' || teacher_id::text)
  ),
  constraint timetable_versions_entries_array check (jsonb_typeof(entries) = 'array' and jsonb_typeof(period_defs) = 'array')
);
-- At most one open draft per class / teacher.
create unique index if not exists timetable_versions_one_draft
  on "public"."timetable_versions" (school_id, target_key) where status = 'draft';
create index if not exists timetable_versions_school_status_idx
  on "public"."timetable_versions" (school_id, kind, status);
create index if not exists timetable_versions_target_idx
  on "public"."timetable_versions" (school_id, target_key, version_no desc);
create index if not exists timetable_versions_teacher_idx
  on "public"."timetable_versions" (teacher_id) where teacher_id is not null;
alter table "public"."timetable_versions" enable row level security;
revoke all on "public"."timetable_versions" from anon, authenticated;
grant select, insert, update, delete on "public"."timetable_versions" to service_role;

-- ----------------------------------------------- live tables: two new columns
alter table "public"."class_timetables" add column if not exists "live_version_id" uuid
  references public.timetable_versions(id) on delete set null;
alter table "public"."timetable_slots" add column if not exists "session_type" text not null default 'class';

-- -------------------------------------------------------------- make live
-- Makes one version the live timetable of its target. Class versions are
-- copied into class_timetables / timetable_slots (what the other services read).
-- p_supersede_scheduled: an immediate publish replaces pending scheduled versions
-- too; activating a scheduled version only replaces versions dated before it.
create or replace function public.timetable_make_live(p_version_id uuid, p_actor text, p_now timestamptz, p_supersede_scheduled boolean)
returns void
language plpgsql
set search_path = public
as $$
declare
  v        timetable_versions%rowtype;
  v_prev   uuid;
  v_tt     uuid;
begin
  select * into v from timetable_versions where id = p_version_id for update;
  if not found then
    raise exception 'TT_NOT_FOUND:%', p_version_id using errcode = 'P0002';
  end if;

  select id into v_prev
    from timetable_versions
   where school_id = v.school_id and target_key = v.target_key and status = 'published' and id <> v.id
   order by published_at desc nulls last, version_no desc
   limit 1;

  update timetable_versions
     set status = 'superseded', updated_at = p_now
   where school_id = v.school_id and target_key = v.target_key and id <> v.id
     and (status = 'published'
          or (status = 'scheduled' and (p_supersede_scheduled
              or coalesce(effective_from, '-infinity'::date) <= coalesce(v.effective_from, '-infinity'::date))));

  update timetable_versions
     set status = 'published',
         published_at = coalesce(published_at, p_now),
         published_by = coalesce(published_by, p_actor),
         previous_version_id = coalesce(previous_version_id, v_prev),
         updated_at = p_now,
         revision = revision + 1
   where id = v.id;

  if v.kind = 'class' then
    insert into class_timetables (school_id, grade, section, title, period_defs, updated_by, updated_at, live_version_id)
    values (
      v.school_id, v.grade, v.section, v.title,
      coalesce((
        select jsonb_agg(jsonb_build_object(
                 'code', p->>'code',
                 'start', coalesce(p->>'start', ''),
                 'end', coalesce(p->>'end', ''),
                 'isBreak', coalesce(p->>'type', '') in ('break', 'lunch') or coalesce((p->>'isBreak')::boolean, false)
               ) order by ord)
          from jsonb_array_elements(v.period_defs) with ordinality as x(p, ord)), '[]'::jsonb),
      p_actor, p_now, v.id)
    on conflict (school_id, grade, section) do update
      set title = excluded.title, period_defs = excluded.period_defs,
          updated_by = excluded.updated_by, updated_at = excluded.updated_at, live_version_id = excluded.live_version_id
    returning id into v_tt;

    delete from timetable_slots where timetable_id = v_tt;
    insert into timetable_slots (id, timetable_id, day_of_week, period_code, subject_name, room_name, teacher_id,
                                 material_url, material_name, color, session_type, updated_by, updated_at)
    select distinct on (e->>'day', e->>'periodCode')
           case when coalesce(e->>'id', '') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                then (e->>'id')::uuid else gen_random_uuid() end,
           v_tt, e->>'day', e->>'periodCode',
           coalesce(nullif(trim(e->>'subject'), ''), initcap(coalesce(e->>'type', 'class'))),
           nullif(trim(e->>'room'), ''),
           nullif(e->>'teacherId', '')::uuid,
           nullif(e->>'materialUrl', ''), nullif(e->>'materialName', ''), nullif(e->>'color', ''),
           coalesce(nullif(e->>'type', ''), 'class'), p_actor, p_now
      from jsonb_array_elements(v.entries) e
     where coalesce(e->>'type', 'class') <> 'free'
       and coalesce(e->>'day', '') <> '' and coalesce(e->>'periodCode', '') <> '';
  end if;
end;
$$;

-- ------------------------------------------------------------------ publish
-- Publishes the given drafts together, or none of them.
--   p_revisions        each draft's revision as the admin last saw it
--   p_school_revision  timetable_school_state.publish_revision when the conflict
--                      check ran; null skips this check (single legacy edits)
-- Errors (SQLSTATE 40001, message prefix): TT_STALE_SCHOOL, TT_STALE_DRAFT:<id>,
-- TT_STALE_HEAD:<id>, TT_NOT_DRAFT:<id>. The caller re-validates and retries.
create or replace function public.timetable_publish(
  p_school_id uuid, p_version_ids uuid[], p_revisions integer[], p_school_revision bigint, p_actor text, p_today date
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  v        timetable_versions%rowtype;
  v_head   uuid;
  v_state  bigint;
  v_now    timestamptz := now();
  v_out    jsonb := '[]'::jsonb;
  i        integer;
begin
  if p_version_ids is null or cardinality(p_version_ids) = 0 then
    raise exception 'TT_NOTHING_TO_PUBLISH' using errcode = '22023';
  end if;
  if p_revisions is not null and cardinality(p_revisions) <> cardinality(p_version_ids) then
    raise exception 'TT_BAD_REVISIONS' using errcode = '22023';
  end if;

  insert into timetable_school_state (school_id) values (p_school_id) on conflict (school_id) do nothing;
  select publish_revision into v_state from timetable_school_state where school_id = p_school_id for update;
  if p_school_revision is not null and v_state <> p_school_revision then
    raise exception 'TT_STALE_SCHOOL' using errcode = '40001';
  end if;

  for i in 1 .. cardinality(p_version_ids) loop
    select * into v from timetable_versions where id = p_version_ids[i] and school_id = p_school_id for update;
    if not found then
      raise exception 'TT_NOT_FOUND:%', p_version_ids[i] using errcode = 'P0002';
    end if;
    if v.status <> 'draft' then
      raise exception 'TT_NOT_DRAFT:%', v.id using errcode = '40001';
    end if;
    if p_revisions is not null and v.revision <> p_revisions[i] then
      raise exception 'TT_STALE_DRAFT:%', v.id using errcode = '40001';
    end if;
    select id into v_head
      from timetable_versions
     where school_id = p_school_id and target_key = v.target_key and status in ('published', 'scheduled')
     order by version_no desc
     limit 1;
    if v_head is distinct from v.based_on_version_id then
      raise exception 'TT_STALE_HEAD:%', v.id using errcode = '40001';
    end if;

    if v.effective_from is not null and v.effective_from > p_today then
      update timetable_versions
         set status = 'scheduled', published_at = v_now, published_by = p_actor,
             previous_version_id = (select id from timetable_versions
                                     where school_id = p_school_id and target_key = v.target_key and status = 'published'
                                     order by published_at desc nulls last limit 1),
             updated_at = v_now, updated_by = p_actor, revision = revision + 1
       where id = v.id;
    else
      update timetable_versions set updated_by = p_actor where id = v.id;
      perform timetable_make_live(v.id, p_actor, v_now, true);
    end if;
    v_out := v_out || jsonb_build_object('id', v.id, 'target_key', v.target_key,
      'status', (select status from timetable_versions where id = v.id), 'version_no', v.version_no);
  end loop;

  update timetable_school_state set publish_revision = publish_revision + 1, updated_at = v_now where school_id = p_school_id;
  return jsonb_build_object('school_revision', v_state + 1, 'versions', v_out);
end;
$$;

-- ----------------------------------------------------- scheduled -> live
-- Makes every scheduled version whose date has come live (oldest first).
-- Returns how many went live. Safe to call on every read.
create or replace function public.timetable_activate_due(p_school_id uuid, p_today date)
returns integer
language plpgsql
set search_path = public
as $$
declare
  r      record;
  v_n    integer := 0;
  v_now  timestamptz := now();
begin
  for r in
    select id, published_by from timetable_versions
     where school_id = p_school_id and status = 'scheduled' and effective_from <= p_today
     order by effective_from, version_no
  loop
    -- Skip versions an earlier iteration superseded.
    if (select status from timetable_versions where id = r.id) = 'scheduled' then
      perform timetable_make_live(r.id, r.published_by, v_now, false);
      v_n := v_n + 1;
    end if;
  end loop;
  if v_n > 0 then
    insert into timetable_school_state (school_id, publish_revision) values (p_school_id, 1)
      on conflict (school_id) do update set publish_revision = timetable_school_state.publish_revision + 1, updated_at = v_now;
  end if;
  return v_n;
end;
$$;

revoke all on function public.timetable_make_live(uuid, text, timestamptz, boolean) from public, anon, authenticated;
revoke all on function public.timetable_publish(uuid, uuid[], integer[], bigint, text, date) from public, anon, authenticated;
revoke all on function public.timetable_activate_due(uuid, date) from public, anon, authenticated;
grant execute on function public.timetable_make_live(uuid, text, timestamptz, boolean) to service_role;
grant execute on function public.timetable_publish(uuid, uuid[], integer[], bigint, text, date) to service_role;
grant execute on function public.timetable_activate_due(uuid, date) to service_role;

-- ------------------------------------------------- existing data: version 1
-- Every live class timetable becomes published version 1 of its class, with
-- the same slot ids, so nothing changes for anyone reading it today.
insert into timetable_versions (school_id, kind, grade, section, target_key, version_no, status, title,
                                period_defs, working_days, entries, source, created_by, updated_by, published_by,
                                created_at, updated_at, published_at)
select ct.school_id, 'class', ct.grade, ct.section, 'class:' || ct.grade || '|' || ct.section, 1, 'published', ct.title,
       coalesce((
         select jsonb_agg(jsonb_build_object(
                  'id', p->>'code', 'code', p->>'code', 'name', '',
                  'start', coalesce(p->>'start', ''), 'end', coalesce(p->>'end', ''),
                  'type', case when coalesce((p->>'isBreak')::boolean, false)
                               then case when p->>'code' ilike '%lunch%' then 'lunch' else 'break' end
                               else 'class' end) order by ord)
           from jsonb_array_elements(ct.period_defs) with ordinality as x(p, ord)), '[]'::jsonb),
       case when exists (select 1 from timetable_slots s where s.timetable_id = ct.id and s.day_of_week = 'SAT')
            then array['MON','TUE','WED','THU','FRI','SAT']::text[]
            else array['MON','TUE','WED','THU','FRI']::text[] end,
       coalesce((
         select jsonb_agg(jsonb_build_object(
                  'id', s.id::text, 'day', s.day_of_week, 'periodId', s.period_code, 'periodCode', s.period_code,
                  'type', 'class', 'subject', coalesce(s.subject_name, ''), 'room', coalesce(s.room_name, ''),
                  'teacherId', s.teacher_id, 'grade', ct.grade, 'section', ct.section,
                  'materialUrl', s.material_url, 'materialName', s.material_name, 'color', s.color))
           from timetable_slots s where s.timetable_id = ct.id), '[]'::jsonb),
       'legacy', ct.updated_by, ct.updated_by, ct.updated_by, ct.created_at, ct.updated_at, ct.updated_at
  from class_timetables ct
 where ct.grade is not null
   and not exists (select 1 from timetable_versions tv
                    where tv.school_id = ct.school_id and tv.target_key = 'class:' || ct.grade || '|' || ct.section);

update class_timetables ct
   set live_version_id = tv.id
  from timetable_versions tv
 where tv.school_id = ct.school_id and tv.target_key = 'class:' || ct.grade || '|' || ct.section
   and tv.version_no = 1 and tv.source = 'legacy' and ct.live_version_id is null;

-- ------------------------------------------------------------ notifications
-- Keeps every type from 0019 and entity type from 0016.
alter table "public"."notifications" drop constraint if exists "notifications_type_check";
alter table "public"."notifications" add constraint "notifications_type_check"
  check (type in ('challenge_assigned', 'assignment_assigned', 'challenge_due', 'assignment_due', 'event_scheduled',
                  'account_updated', 'class_post', 'announcement', 'assignment_feedback', 'timetable_updated'));
alter table "public"."notifications" drop constraint if exists "notifications_entity_type_check";
alter table "public"."notifications" add constraint "notifications_entity_type_check"
  check (entity_type in ('challenge_assignment', 'assignment', 'schedule_event', 'user', 'class_post', 'announcement', 'timetable'));
