-- 0041_teacher_class_assignments.sql
-- Teaching Classes: a teacher assigned to teach a subject in one grade +
-- section, independent of the Home Class (academic_structure
-- section.classTeacherEmail, unchanged) and independent of timetable periods.
--
--   * teacher_class_assignments   one row per teacher + grade + section + subject
--   * backfill                    every teacher who has a published timetable
--                                 period today gets an assignment for that class
--                                 and subject (source 'timetable_backfill'), so
--                                 nobody loses access they have today
--   * teacher_assignment_end()    ends an assignment, removes the matching
--                                 teacher_student links and, when timetable
--                                 drafts are given, publishes them through
--                                 timetable_publish() in the SAME transaction
--
-- Assignments never infer other sections: Grade 5 B Mathematics is only 5 B.
-- Additive only. Service role only.

create table if not exists "public"."teacher_class_assignments" (
  "id"            uuid primary key default gen_random_uuid(),
  "school_id"     uuid not null references public.schools(id) on delete cascade,
  "teacher_id"    uuid not null references public.users(id) on delete cascade,
  "grade"         text not null check (length(trim(grade)) > 0),
  "section"       text not null default '',
  "subject"       text not null check (length(trim(subject)) > 0),
  -- Programme / curriculum of the class (e.g. 'IB PYP', 'CBSE'); informative.
  "curriculum"    text,
  "academic_year" text,
  "status"        text not null default 'active' check (status in ('active', 'ended')),
  "source"        text not null default 'admin' check (source in ('admin', 'timetable_backfill')),
  -- Bumped on every change: a stale admin screen cannot overwrite newer changes.
  "revision"      integer not null default 1,
  "created_by"    text,
  "created_at"    timestamptz not null default now(),
  "updated_by"    text,
  "updated_at"    timestamptz not null default now(),
  "ended_by"      text,
  "ended_at"      timestamptz,
  "end_reason"    text
);
-- One active assignment per teacher + class + subject (case-insensitive).
create unique index if not exists teacher_class_assignments_active_uniq
  on "public"."teacher_class_assignments" (school_id, teacher_id, lower(grade), lower(section), lower(subject))
  where status = 'active';
create index if not exists teacher_class_assignments_class_idx
  on "public"."teacher_class_assignments" (school_id, lower(grade), lower(section)) where status = 'active';
create index if not exists teacher_class_assignments_teacher_idx
  on "public"."teacher_class_assignments" (teacher_id) where status = 'active';
alter table "public"."teacher_class_assignments" enable row level security;
revoke all on "public"."teacher_class_assignments" from anon, authenticated;
grant select, insert, update, delete on "public"."teacher_class_assignments" to service_role;

-- ------------------------------------------------------------------ backfill
-- Everyone who teaches a published period today keeps their access as an
-- explicit assignment. Only real teacher + class + subject triples are used.
insert into teacher_class_assignments (school_id, teacher_id, grade, section, subject, academic_year, source, created_by, updated_by)
select distinct on (ct.school_id, ts.teacher_id, lower(ct.grade), lower(ct.section), lower(trim(ts.subject_name)))
       ct.school_id, ts.teacher_id, ct.grade, ct.section, trim(ts.subject_name), s.academic_year,
       'timetable_backfill', 'migration 0041', 'migration 0041'
  from timetable_slots ts
  join class_timetables ct on ct.id = ts.timetable_id
  join users u on u.id = ts.teacher_id and u.role = 'teacher' and u.school_id = ct.school_id
  left join schools s on s.id = ct.school_id
 where ts.teacher_id is not null
   and length(trim(coalesce(ts.subject_name, ''))) > 0
   and coalesce(ts.session_type, 'class') <> 'free'
   and not exists (
     select 1 from teacher_class_assignments a
      where a.school_id = ct.school_id and a.teacher_id = ts.teacher_id and a.status = 'active'
        and lower(a.grade) = lower(ct.grade) and lower(a.section) = lower(ct.section)
        and lower(a.subject) = lower(trim(ts.subject_name)));

-- ------------------------------------------------------------------ end
-- Ends one assignment (revision-checked). Removes the teacher_student links
-- made for that subject in that class (the Homeroom links stay). If timetable
-- drafts are passed (the class's periods reassigned or left without a teacher),
-- they are published by timetable_publish() in this same transaction: either
-- everything happens or nothing does.
-- Errors (SQLSTATE 40001 / P0002): TA_NOT_FOUND, TA_NOT_ACTIVE, TA_STALE, and
-- any TT_* error from timetable_publish().
create or replace function public.teacher_assignment_end(
  p_school_id uuid, p_assignment_id uuid, p_revision integer, p_actor text, p_reason text,
  p_version_ids uuid[], p_version_revisions integer[], p_school_revision bigint, p_today date
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  a        teacher_class_assignments%rowtype;
  v_links  integer := 0;
  v_pub    jsonb := null;
begin
  select * into a from teacher_class_assignments where id = p_assignment_id and school_id = p_school_id for update;
  if not found then raise exception 'TA_NOT_FOUND' using errcode = 'P0002'; end if;
  if a.status <> 'active' then raise exception 'TA_NOT_ACTIVE' using errcode = '40001'; end if;
  if p_revision is not null and a.revision <> p_revision then raise exception 'TA_STALE' using errcode = '40001'; end if;

  update teacher_class_assignments
     set status = 'ended', ended_by = p_actor, ended_at = now(), end_reason = nullif(trim(coalesce(p_reason, '')), ''),
         updated_by = p_actor, updated_at = now(), revision = revision + 1
   where id = a.id;

  with gone as (
    delete from teacher_student ts
     using users st
     where ts.teacher_id = a.teacher_id and ts.student_id = st.id
       and st.school_id = a.school_id and lower(coalesce(st.grade, '')) = lower(a.grade)
       and lower(coalesce(st.section, '')) = lower(a.section)
       and lower(ts.subject) = lower(a.subject)
       -- the same subject may still be taught there under another active assignment row
       and not exists (select 1 from teacher_class_assignments o
                        where o.id <> a.id and o.status = 'active' and o.teacher_id = a.teacher_id and o.school_id = a.school_id
                          and lower(o.grade) = lower(a.grade) and lower(o.section) = lower(a.section) and lower(o.subject) = lower(a.subject))
    returning 1)
  select count(*) into v_links from gone;

  if p_version_ids is not null and cardinality(p_version_ids) > 0 then
    v_pub := timetable_publish(p_school_id, p_version_ids, p_version_revisions, p_school_revision, p_actor, p_today);
  end if;

  return jsonb_build_object('assignment_id', a.id, 'links_removed', v_links, 'published', v_pub);
end;
$$;

revoke all on function public.teacher_assignment_end(uuid, uuid, integer, text, text, uuid[], integer[], bigint, date) from public, anon, authenticated;
grant execute on function public.teacher_assignment_end(uuid, uuid, integer, text, text, uuid[], integer[], bigint, date) to service_role;
