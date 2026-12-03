alter table public.attendance_records
  drop constraint attendance_records_status_check,
  add constraint attendance_records_status_check check (status in ('present', 'absent', 'late', 'excused')),
  add column note text check (char_length(note) <= 500);

create table public.attendance_sessions (
  school_id uuid not null,
  grade text not null,
  section text not null,
  date date not null,
  version integer not null default 0,
  draft jsonb,
  finalized boolean not null default false,
  updated_at timestamptz not null default now(),
  primary key (school_id, grade, section, date)
);

alter table public.attendance_sessions enable row level security;
grant select, insert, update on public.attendance_sessions to service_role;

create function public.write_class_attendance(
  p_school uuid, p_grade text, p_section text, p_date date, p_actor uuid, p_email text,
  p_mode text, p_entries jsonb, p_version integer, p_can_correct boolean
) returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  session_row public.attendance_sessions;
  written integer;
begin
  insert into public.attendance_sessions (school_id, grade, section, date)
  values (p_school, p_grade, p_section, p_date) on conflict do nothing;

  select * into session_row from public.attendance_sessions
  where school_id = p_school and grade = p_grade and section = p_section and date = p_date
  for update;

  if session_row.finalized and not (p_can_correct and p_mode = 'correct') then
    return jsonb_build_object('conflict', 'Attendance has already been submitted.');
  end if;
  if p_mode = 'correct' and not session_row.finalized then
    return jsonb_build_object('conflict', 'Only submitted attendance can be corrected.');
  end if;
  if p_version is not null and session_row.version <> p_version then
    return jsonb_build_object('conflict', 'Attendance changed since you opened it. Reload to view the latest record.');
  end if;
  if p_mode = 'legacy' and session_row.draft is not null then
    return jsonb_build_object('conflict', 'This class has a saved draft. Open the attendance workspace to continue.');
  end if;
  if p_mode in ('draft', 'submit') and jsonb_array_length(p_entries) <> (
    select count(*) from public.users
    where school_id = p_school and role = 'student' and grade = p_grade and section = p_section and status <> 'archived'
  ) then
    return jsonb_build_object('conflict', 'The class roster changed. Reload before saving.');
  end if;
  if p_mode <> 'correct' and exists (
    select 1 from jsonb_to_recordset(p_entries) as e(student_id uuid)
    where not exists (
      select 1 from public.users u where u.id = e.student_id and u.school_id = p_school and u.role = 'student'
        and u.grade = p_grade and u.section = p_section and u.status <> 'archived'
    )
  ) then
    return jsonb_build_object('conflict', 'The class roster changed. Reload before saving.');
  end if;
  if p_mode = 'correct' and exists (
    select 1 from jsonb_to_recordset(p_entries) as e(student_id uuid)
    where not exists (
      select 1 from public.attendance_records r where r.student_id = e.student_id and r.date = p_date
        and r.school_id = p_school and r.grade = p_grade and r.section = p_section
    )
  ) then
    return jsonb_build_object('conflict', 'Submitted attendance changed. Reload before correcting it.');
  end if;

  if p_mode in ('submit', 'correct', 'legacy') then
    insert into public.attendance_records as existing
      (school_id, grade, section, date, student_id, status, note, marked_by, marked_by_email, updated_at)
    select p_school, p_grade, p_section, p_date, e.student_id, e.status, e.note, p_actor, p_email, now()
    from jsonb_to_recordset(p_entries) as e(student_id uuid, status text, note text)
    on conflict (student_id, date) do update
      set school_id = excluded.school_id, grade = excluded.grade, section = excluded.section,
          status = excluded.status, note = case when p_mode = 'legacy' then existing.note else excluded.note end,
          marked_by = excluded.marked_by, marked_by_email = excluded.marked_by_email, updated_at = excluded.updated_at
      where (existing.school_id is null or existing.school_id = p_school)
        and (existing.grade is null or existing.grade = p_grade)
        and (existing.section is null or existing.section = p_section);
    get diagnostics written = row_count;
    if written <> jsonb_array_length(p_entries) then
      raise exception 'A student already has attendance recorded in a different class for this date.' using errcode = 'P4090';
    end if;
  end if;

  update public.attendance_sessions
  set draft = case when p_mode = 'draft' then p_entries else null end,
      finalized = session_row.finalized or p_mode = 'submit',
      updated_at = now(), version = session_row.version + 1
  where school_id = p_school and grade = p_grade and section = p_section and date = p_date
  returning * into session_row;

  return jsonb_build_object('version', session_row.version, 'finalized', session_row.finalized, 'updatedAt', session_row.updated_at);
end;
$$;

revoke execute on function public.write_class_attendance(uuid, text, text, date, uuid, text, text, jsonb, integer, boolean)
  from public, anon, authenticated;
grant execute on function public.write_class_attendance(uuid, text, text, date, uuid, text, text, jsonb, integer, boolean)
  to service_role;
