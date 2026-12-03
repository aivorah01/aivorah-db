-- 0039_student_school_enrollment.sql
-- School Admin -> Students: add an existing Aivorah student, move a student
-- between schools with the current school's approval, and remove a student
-- from a school without deleting their account.
--
-- Membership model (unchanged): a student belongs to at most one school,
-- users.school_id. Everything that is school-private (rosters, class
-- channels, timetables, class feed, attendance views) is authorised from that
-- column at request time, so changing it is what grants or revokes access.
-- This migration adds no second membership table. It adds:
--   * school_student_events      append-only audit trail per school
--   * student_transfer_requests  a transfer the new school asks for and the
--                                current school approves or rejects
--   * functions that make each membership change in ONE transaction, so a
--     failure leaves nothing half-done and a retry is safe.
-- Additive only. The functions are executable by the service role alone
-- (aivorah-school-admin-service), never by anon/authenticated browsers.

-- ---------------------------------------------------------------- audit trail
create table if not exists "public"."school_student_events" (
  "id"          uuid primary key default gen_random_uuid(),
  "school_id"   uuid not null references public.schools(id) on delete cascade,
  "student_id"  uuid references public.users(id) on delete set null,
  "actor_email" text not null,
  "event"       text not null check (event in (
                  'lookup', 'enrolled_existing', 'transfer_requested', 'transfer_cancelled',
                  'transfer_rejected', 'transfer_completed', 'transfer_out', 'removed')),
  -- What changed (grade, section, admission number, reason...). Never another school's private data.
  "details"     jsonb not null default '{}'::jsonb,
  "created_at"  timestamptz not null default now()
);
create index if not exists school_student_events_school_idx on "public"."school_student_events" (school_id, created_at desc);
create index if not exists school_student_events_student_idx on "public"."school_student_events" (student_id, created_at desc);
-- Lookup rate limit: recent lookups by one admin.
create index if not exists school_student_events_lookup_idx on "public"."school_student_events" (actor_email, created_at desc) where event = 'lookup';
alter table "public"."school_student_events" enable row level security;
revoke all on "public"."school_student_events" from anon, authenticated;

-- ---------------------------------------------------------- transfer requests
create table if not exists "public"."student_transfer_requests" (
  "id"               uuid primary key default gen_random_uuid(),
  "student_id"       uuid not null references public.users(id) on delete cascade,
  "from_school_id"   uuid not null references public.schools(id) on delete cascade,
  "to_school_id"     uuid not null references public.schools(id) on delete cascade,
  "status"           text not null default 'pending'
                       check (status in ('requested', 'pending', 'approved', 'rejected', 'cancelled', 'completed')),
  -- Placement at the new school, applied when the transfer completes.
  "grade"            text not null,
  "section"          text,
  "curriculum"       text,
  "admission_number" text,
  -- The requesting admin confirms the parent/guardian asked for the move.
  "guardian_consent" boolean not null check (guardian_consent),
  "requested_by"     text not null,
  "reviewed_by"      text,
  "review_note"      text,
  "created_at"       timestamptz not null default now(),
  "updated_at"       timestamptz not null default now(),
  "reviewed_at"      timestamptz,
  "completed_at"     timestamptz,
  check (from_school_id <> to_school_id)
);
-- At most one open transfer per student, whichever school asked.
create unique index if not exists student_transfer_requests_one_open
  on "public"."student_transfer_requests" (student_id) where status in ('requested', 'pending', 'approved');
create index if not exists student_transfer_requests_from_idx on "public"."student_transfer_requests" (from_school_id, status);
create index if not exists student_transfer_requests_to_idx on "public"."student_transfer_requests" (to_school_id, status);
alter table "public"."student_transfer_requests" enable row level security;
revoke all on "public"."student_transfer_requests" from anon, authenticated;

-- ------------------------------------------------------------------ helpers

-- Re-point the student's guardians after the student's school changed.
-- A guardian keeps their school while one of their children is still enrolled
-- there (archived does not count). Otherwise they move to the school of a
-- child who is enrolled (p_prefer first) or, with none, to no school. The
-- parent_children link itself is never touched.
create or replace function "public"."school_relink_guardians"(p_student_id uuid, p_prefer uuid)
returns integer
language plpgsql
set search_path = public
as $$
declare
  p record;
  target uuid;
  changed integer := 0;
begin
  for p in
    select u.id, u.email, u.school_id
      from parent_children pc join users u on u.email = pc.parent_email and u.role = 'parent'
     where pc.child_id = p_student_id
     for update of u
  loop
    if p.school_id is not null and exists (
      select 1 from parent_children c join users k on k.id = c.child_id
       where c.parent_email = p.email and k.role = 'student' and k.school_id = p.school_id and k.status <> 'archived'
    ) then
      continue;
    end if;

    select k.school_id into target
      from parent_children c join users k on k.id = c.child_id
     where c.parent_email = p.email and k.role = 'student' and k.school_id is not null and k.status <> 'archived'
     order by (k.school_id = p_prefer) desc nulls last, k.school_id
     limit 1;

    if target is distinct from p.school_id then
      update users set school_id = target, school = (select name from schools where id = target) where id = p.id;
      if p.school_id is not null then
        delete from chat_channel_members m using chat_channels ch
         where m.channel_id = ch.id and ch.school_id = p.school_id and m.user_email = p.email;
      end if;
      update user_preferences
         set data = case when target is null then data - 'school' - 'schoolId'
                         else data || jsonb_build_object('school', (select name from schools where id = target), 'schoolId', target) end
       where user_email = p.email;
      changed := changed + 1;
    end if;
  end loop;
  return changed;
end;
$$;

-- Take a student off one school: class-teacher links, that school's class
-- channels, and the approved join request (so they may ask another school).
create or replace function "public"."school_detach_student"(p_student_id uuid, p_email text, p_school_id uuid)
returns void
language plpgsql
set search_path = public
as $$
begin
  if p_school_id is null then return; end if;
  delete from teacher_student where student_id = p_student_id;
  delete from teacher_students where student_id = p_student_id;
  delete from chat_channel_members m using chat_channels ch
   where m.channel_id = ch.id and ch.school_id = p_school_id and m.user_email = p_email;
  -- school_access_requests is unique on (user_email, school_id, status).
  delete from school_access_requests where user_email = p_email and school_id = p_school_id and status = 'archived';
  update school_access_requests set status = 'archived' where user_email = p_email and school_id = p_school_id and status = 'approved';
end;
$$;

-- Move a locked student row to p_to with a new placement. Callers have
-- already checked eligibility and the admission number.
create or replace function "public"."school_place_student"(
  p_student users, p_to uuid, p_grade text, p_section text, p_curriculum text, p_admission text
) returns integer
language plpgsql
set search_path = public
as $$
declare
  to_name text;
begin
  select name into to_name from schools where id = p_to;
  perform school_detach_student(p_student.id, p_student.email, p_student.school_id);
  update users
     set school_id = p_to, school = to_name, status = 'active',
         grade = p_grade, section = nullif(btrim(coalesce(p_section, '')), ''),
         curriculum = coalesce(nullif(btrim(coalesce(p_curriculum, '')), ''), curriculum),
         admission_number = p_admission
   where id = p_student.id;
  insert into user_preferences (user_email, data)
  values (p_student.email, jsonb_build_object('school', to_name, 'schoolId', p_to, 'accountStatus', 'active',
                                              'grade', p_grade, 'section', nullif(btrim(coalesce(p_section, '')), '')))
  on conflict (user_email) do update
    set data = user_preferences.data || excluded.data;
  return school_relink_guardians(p_student.id, p_to);
end;
$$;

create or replace function "public"."school_admission_taken"(p_school uuid, p_admission text, p_student uuid)
returns boolean
language sql
stable
set search_path = public
as $$
  select p_admission is not null and exists (
    select 1 from users where school_id = p_school and role = 'student'
       and admission_number = p_admission and id <> p_student);
$$;

-- ------------------------------------------------------- enroll an existing
-- Eligible: a student with no school, or archived (withdrawn) by another
-- school. Already here, or still enrolled elsewhere, is refused with a code.
create or replace function "public"."school_enroll_existing_student"(
  p_school_id uuid, p_email text, p_grade text, p_section text, p_curriculum text,
  p_admission text, p_actor text
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  s users%rowtype;
  old_school uuid;
  guardians integer;
begin
  select * into s from users where email = lower(btrim(p_email)) for update;
  if not found or s.role <> 'student' then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;
  if s.school_id = p_school_id then
    return jsonb_build_object('ok', false, 'code', case when s.status = 'archived' then 'archived_here' else 'already_enrolled' end, 'studentId', s.id);
  end if;
  if s.school_id is not null and s.status <> 'archived' then
    return jsonb_build_object('ok', false, 'code', 'enrolled_elsewhere');
  end if;
  if coalesce(btrim(p_grade), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'grade_required');
  end if;
  if school_admission_taken(p_school_id, p_admission, s.id) then
    return jsonb_build_object('ok', false, 'code', 'admission_taken');
  end if;

  old_school := s.school_id;
  guardians := school_place_student(s, p_school_id, btrim(p_grade), p_section, p_curriculum, p_admission);
  -- A withdrawn student's stale open transfer (if any) no longer applies.
  update student_transfer_requests set status = 'cancelled', updated_at = now(), review_note = 'Student enrolled elsewhere'
   where student_id = s.id and status in ('requested', 'pending', 'approved');

  insert into school_student_events (school_id, student_id, actor_email, event, details)
  values (p_school_id, s.id, p_actor, 'enrolled_existing', jsonb_build_object(
    'grade', btrim(p_grade), 'section', p_section, 'admissionNumber', p_admission,
    'previouslyWithdrawn', old_school is not null or exists (
      select 1 from school_student_events where student_id = s.id and event in ('removed', 'transfer_out'))));
  if old_school is not null then
    insert into school_student_events (school_id, student_id, actor_email, event, details)
    values (old_school, s.id, p_actor, 'transfer_out', jsonb_build_object('reason', 'enrolled_at_another_school_after_archive'));
  end if;
  return jsonb_build_object('ok', true, 'code', 'enrolled', 'studentId', s.id, 'guardiansUpdated', guardians);
end;
$$;

-- --------------------------------------------------------- request transfer
create or replace function "public"."school_request_student_transfer"(
  p_to_school uuid, p_email text, p_grade text, p_section text, p_curriculum text,
  p_admission text, p_guardian_consent boolean, p_actor text
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  s users%rowtype;
  open_req student_transfer_requests%rowtype;
  new_id uuid;
begin
  select * into s from users where email = lower(btrim(p_email)) for update;
  if not found or s.role <> 'student' then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;
  if s.school_id = p_to_school then
    return jsonb_build_object('ok', false, 'code', 'already_enrolled', 'studentId', s.id);
  end if;
  if s.school_id is null or s.status = 'archived' then
    return jsonb_build_object('ok', false, 'code', 'eligible'); -- enroll directly instead
  end if;
  if not coalesce(p_guardian_consent, false) then
    return jsonb_build_object('ok', false, 'code', 'consent_required');
  end if;
  if coalesce(btrim(p_grade), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'grade_required');
  end if;
  if school_admission_taken(p_to_school, p_admission, s.id) then
    return jsonb_build_object('ok', false, 'code', 'admission_taken');
  end if;
  select * into open_req from student_transfer_requests
   where student_id = s.id and status in ('requested', 'pending', 'approved');
  if found then
    return jsonb_build_object('ok', false, 'code', 'transfer_open',
      'requestId', case when open_req.to_school_id = p_to_school then open_req.id end,
      'mine', open_req.to_school_id = p_to_school);
  end if;

  insert into student_transfer_requests
    (student_id, from_school_id, to_school_id, status, grade, section, curriculum, admission_number, guardian_consent, requested_by)
  values (s.id, s.school_id, p_to_school, 'pending', btrim(p_grade), nullif(btrim(coalesce(p_section, '')), ''),
          nullif(btrim(coalesce(p_curriculum, '')), ''), p_admission, true, p_actor)
  returning id into new_id;

  insert into school_student_events (school_id, student_id, actor_email, event, details) values
    (p_to_school, s.id, p_actor, 'transfer_requested', jsonb_build_object('requestId', new_id, 'direction', 'incoming_to_us')),
    (s.school_id, s.id, p_actor, 'transfer_requested', jsonb_build_object('requestId', new_id, 'direction', 'outgoing_from_us'));
  return jsonb_build_object('ok', true, 'code', 'requested', 'requestId', new_id);
end;
$$;

-- ------------------------------------------ approve / reject (current school)
-- Approve = end the old enrollment and create the new one, in one
-- transaction. Re-running an approve that already completed returns ok.
create or replace function "public"."school_review_student_transfer"(
  p_request_id uuid, p_from_school uuid, p_decision text, p_actor text, p_note text
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  r student_transfer_requests%rowtype;
  s users%rowtype;
  guardians integer;
begin
  if p_decision not in ('approve', 'reject') then
    return jsonb_build_object('ok', false, 'code', 'bad_decision');
  end if;
  select * into r from student_transfer_requests where id = p_request_id for update;
  if not found or r.from_school_id <> p_from_school then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;
  if r.status = 'completed' and p_decision = 'approve' then
    return jsonb_build_object('ok', true, 'code', 'completed', 'alreadyDone', true, 'studentId', r.student_id);
  end if;
  if r.status = 'rejected' and p_decision = 'reject' then
    return jsonb_build_object('ok', true, 'code', 'rejected', 'alreadyDone', true);
  end if;
  if r.status not in ('requested', 'pending', 'approved') then
    return jsonb_build_object('ok', false, 'code', r.status);
  end if;

  if p_decision = 'reject' then
    update student_transfer_requests
       set status = 'rejected', reviewed_by = p_actor, reviewed_at = now(), updated_at = now(), review_note = nullif(btrim(coalesce(p_note, '')), '')
     where id = r.id;
    insert into school_student_events (school_id, student_id, actor_email, event, details) values
      (r.from_school_id, r.student_id, p_actor, 'transfer_rejected', jsonb_build_object('requestId', r.id)),
      (r.to_school_id,   r.student_id, p_actor, 'transfer_rejected', jsonb_build_object('requestId', r.id));
    return jsonb_build_object('ok', true, 'code', 'rejected');
  end if;

  select * into s from users where id = r.student_id for update;
  if not found or s.role <> 'student' or s.school_id is distinct from r.from_school_id then
    update student_transfer_requests set status = 'cancelled', updated_at = now(), review_note = 'Student is no longer enrolled at this school'
     where id = r.id;
    return jsonb_build_object('ok', false, 'code', 'student_moved');
  end if;
  if school_admission_taken(r.to_school_id, r.admission_number, s.id) then
    return jsonb_build_object('ok', false, 'code', 'admission_taken');
  end if;

  update student_transfer_requests set status = 'approved', reviewed_by = p_actor, reviewed_at = now(), updated_at = now(),
         review_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = r.id;
  guardians := school_place_student(s, r.to_school_id, r.grade, r.section, r.curriculum, r.admission_number);
  update student_transfer_requests set status = 'completed', completed_at = now(), updated_at = now() where id = r.id;

  insert into school_student_events (school_id, student_id, actor_email, event, details) values
    (r.from_school_id, s.id, p_actor, 'transfer_out', jsonb_build_object('requestId', r.id,
       'grade', s.grade, 'section', s.section, 'admissionNumber', s.admission_number)),
    (r.to_school_id, s.id, p_actor, 'transfer_completed', jsonb_build_object('requestId', r.id,
       'grade', r.grade, 'section', r.section, 'admissionNumber', r.admission_number));
  return jsonb_build_object('ok', true, 'code', 'completed', 'studentId', s.id, 'guardiansUpdated', guardians);
end;
$$;

-- ---------------------------------------------- cancel (requesting school)
create or replace function "public"."school_cancel_student_transfer"(
  p_request_id uuid, p_to_school uuid, p_actor text
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  r student_transfer_requests%rowtype;
begin
  select * into r from student_transfer_requests where id = p_request_id for update;
  if not found or r.to_school_id <> p_to_school then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;
  if r.status = 'cancelled' then
    return jsonb_build_object('ok', true, 'code', 'cancelled', 'alreadyDone', true);
  end if;
  if r.status not in ('requested', 'pending') then
    return jsonb_build_object('ok', false, 'code', r.status);
  end if;
  update student_transfer_requests set status = 'cancelled', updated_at = now() where id = r.id;
  insert into school_student_events (school_id, student_id, actor_email, event, details) values
    (r.to_school_id,   r.student_id, p_actor, 'transfer_cancelled', jsonb_build_object('requestId', r.id)),
    (r.from_school_id, r.student_id, p_actor, 'transfer_cancelled', jsonb_build_object('requestId', r.id));
  return jsonb_build_object('ok', true, 'code', 'cancelled');
end;
$$;

-- ------------------------------------------------- remove from this school
-- Ends the student's membership: off the roster, class-teacher links and
-- class channels, school-only guardian access revoked, open transfers
-- cancelled. The account, login, parent_children link, learning history and
-- any other school's data stay. School-specific fields (section, admission
-- number) are cleared and kept in the audit event for this school.
create or replace function "public"."school_remove_student"(
  p_school_id uuid, p_student_id uuid, p_actor text, p_reason text
) returns jsonb
language plpgsql
set search_path = public
as $$
declare
  s users%rowtype;
  guardians integer;
begin
  select * into s from users where id = p_student_id for update;
  if not found or s.role <> 'student' or s.school_id is distinct from p_school_id then
    return jsonb_build_object('ok', false, 'code', 'not_found');
  end if;

  perform school_detach_student(s.id, s.email, p_school_id);
  update users set school_id = null, school = null, section = null, admission_number = null, status = 'active'
   where id = s.id;
  update user_preferences set data = (data - 'school' - 'schoolId' - 'section') || jsonb_build_object('accountStatus', 'active')
   where user_email = s.email;
  update student_transfer_requests set status = 'cancelled', updated_at = now(), review_note = 'Student removed from school'
   where student_id = s.id and status in ('requested', 'pending', 'approved');
  guardians := school_relink_guardians(s.id, null);

  insert into school_student_events (school_id, student_id, actor_email, event, details)
  values (p_school_id, s.id, p_actor, 'removed', jsonb_build_object(
    'name', s.name, 'grade', s.grade, 'section', s.section, 'curriculum', s.curriculum,
    'admissionNumber', s.admission_number, 'reason', nullif(btrim(coalesce(p_reason, '')), ''),
    'guardiansRevoked', guardians));
  return jsonb_build_object('ok', true, 'code', 'removed', 'guardiansRevoked', guardians);
end;
$$;

-- Service role only.
revoke all on function "public"."school_relink_guardians"(uuid, uuid) from public, anon, authenticated;
revoke all on function "public"."school_detach_student"(uuid, text, uuid) from public, anon, authenticated;
revoke all on function "public"."school_place_student"(users, uuid, text, text, text, text) from public, anon, authenticated;
revoke all on function "public"."school_admission_taken"(uuid, text, uuid) from public, anon, authenticated;
revoke all on function "public"."school_enroll_existing_student"(uuid, text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function "public"."school_request_student_transfer"(uuid, text, text, text, text, text, boolean, text) from public, anon, authenticated;
revoke all on function "public"."school_review_student_transfer"(uuid, uuid, text, text, text) from public, anon, authenticated;
revoke all on function "public"."school_cancel_student_transfer"(uuid, uuid, text) from public, anon, authenticated;
revoke all on function "public"."school_remove_student"(uuid, uuid, text, text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function "public"."school_enroll_existing_student"(uuid, text, text, text, text, text, text) to service_role;
    grant execute on function "public"."school_request_student_transfer"(uuid, text, text, text, text, text, boolean, text) to service_role;
    grant execute on function "public"."school_review_student_transfer"(uuid, uuid, text, text, text) to service_role;
    grant execute on function "public"."school_cancel_student_transfer"(uuid, uuid, text) to service_role;
    grant execute on function "public"."school_remove_student"(uuid, uuid, text, text) to service_role;
    -- The functions above run as the caller, so the helpers they call need it too.
    grant execute on function "public"."school_relink_guardians"(uuid, uuid) to service_role;
    grant execute on function "public"."school_detach_student"(uuid, text, uuid) to service_role;
    grant execute on function "public"."school_place_student"(users, uuid, text, text, text, text) to service_role;
    grant execute on function "public"."school_admission_taken"(uuid, text, uuid) to service_role;
    grant all on "public"."school_student_events" to service_role;
    grant all on "public"."student_transfer_requests" to service_role;
  end if;
end $$;
