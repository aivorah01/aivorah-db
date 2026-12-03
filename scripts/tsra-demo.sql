-- Executed by seed-tsra-demo.js. A single DO statement keeps the DB writes atomic.
do $tsra_demo$
declare
  fixture constant jsonb := __TSRA_DEMO_INPUT__::jsonb;
  mode constant text := fixture->>'mode';
  demo_school public.schools%rowtype;
  existing_user public.users%rowtype;
  account record;
  classroom record;
  structure jsonb;
  grade_path text[];
  section_path text[];
  section_data jsonb;
  prefs jsonb;
  matches_onboarded_demo boolean;
begin
  select * into strict demo_school from public.schools where lower(btrim(name)) = 'tsra';
  if mode = 'apply' then
    select * into demo_school from public.schools where id = demo_school.id for update;
  end if;
  if not exists (
    select 1 from public.users where school_id = demo_school.id and role = 'school_admin' and status = 'active'
  ) then
    raise exception 'No active school admin found for TSRA';
  end if;

  for account in select * from jsonb_to_recordset(fixture->'accounts') as a(
    email text, name text, role text, grade text, section text, curriculum text,
    gender text, dob date, location text, state text, country text,
    admission_number text, firebase_uid text, preferences jsonb
  ) loop
    select * into existing_user from public.users where lower(email) = account.email;
    select data into prefs from public.user_preferences where user_email = account.email;
    matches_onboarded_demo := existing_user.id is not null
      and existing_user.name = account.name
      and existing_user.dob is not distinct from account.dob
      and existing_user.onboarding_complete is true
      and lower(btrim(existing_user.school)) = lower(btrim(demo_school.name));
    if (existing_user.id is not null and (
        existing_user.email <> account.email or existing_user.school_id is distinct from demo_school.id
        or existing_user.role is distinct from account.role
        or (prefs->>'demoFixture' is distinct from 'tsra' and matches_onboarded_demo is not true)
      )) or (prefs is not null and prefs->>'demoFixture' is distinct from 'tsra'
        and (prefs->>'demoFixture' is not null or matches_onboarded_demo is not true)) then
      raise exception 'Existing account conflicts with %', account.email;
    end if;
    if account.admission_number is not null and exists (
      select 1 from public.users where admission_number = account.admission_number and email <> account.email
    ) then
      raise exception 'Existing student uses admission number %', account.admission_number;
    end if;
    if mode = 'check' then
      continue;
    end if;
    if account.firebase_uid is null or
       (prefs->>'firebaseUid' is not null and prefs->>'firebaseUid' <> account.firebase_uid) then
      raise exception 'Firebase account does not match %', account.email;
    end if;

    if mode = 'apply' then
      if existing_user.id is null then
        insert into public.users (email, name, role, school, school_id, curriculum, grade, section,
                                  gender, dob, location, state, country, admission_number, onboarding_complete, status)
        values (account.email, account.name, account.role, demo_school.name, demo_school.id, account.curriculum,
                account.grade, account.section, account.gender, account.dob, account.location, account.state,
                account.country, account.admission_number, true, 'active');
      else
        update public.users set name = account.name, school = demo_school.name, curriculum = account.curriculum,
          grade = account.grade, section = account.section, gender = account.gender, dob = account.dob,
          location = account.location, state = account.state, country = account.country,
          admission_number = account.admission_number, onboarding_complete = true, status = 'active'
        where id = existing_user.id;
      end if;
      insert into public.user_preferences as p (user_email, data)
      values (account.email, coalesce(account.preferences, '{}'::jsonb) || jsonb_build_object(
        'loginId', account.email, 'school', demo_school.name, 'firebaseUid', account.firebase_uid,
        'demoFixture', 'tsra', 'mustChangePassword', false, 'accountStatus', 'active'
      ))
      on conflict (user_email) do update set data = coalesce(p.data, '{}'::jsonb) || excluded.data;
      if account.role = 'student' then
        insert into public.student_stats (student_id)
        select id from public.users where email = account.email on conflict (student_id) do nothing;
      end if;
    elsif existing_user.id is null or existing_user.status <> 'active' or existing_user.onboarding_complete is distinct from true
       or existing_user.name is distinct from account.name or existing_user.dob is distinct from account.dob
       or existing_user.gender is distinct from account.gender or existing_user.location is distinct from account.location
       or existing_user.state is distinct from account.state or existing_user.country is distinct from account.country
       or existing_user.grade is distinct from account.grade or existing_user.section is distinct from account.section
       or existing_user.curriculum is distinct from account.curriculum
       or prefs->>'firebaseUid' is distinct from account.firebase_uid
       or not (prefs @> coalesce(account.preferences, '{}'::jsonb)) then
      raise exception 'Stored profile does not match %', account.email;
    end if;
  end loop;

  structure := coalesce(demo_school.academic_structure, '{"grades":[]}'::jsonb);
  if jsonb_typeof(structure) <> 'object' or jsonb_typeof(coalesce(structure->'grades', '[]'::jsonb)) <> 'array' then
    raise exception 'TSRA has an unexpected academic structure';
  end if;
  structure := jsonb_set(structure, '{grades}', coalesce(structure->'grades', '[]'::jsonb));
  for classroom in select * from jsonb_to_recordset(fixture->'classes') as c(grade text, section text, teacher text)
  loop
    if exists (
      select 1 from public.users u
      where u.school_id = demo_school.id and u.role = 'student' and u.status <> 'archived'
        and regexp_replace(lower(btrim(u.grade)), '^(grade|class)[[:space:]]*', '') = split_part(classroom.grade, ' ', 2)
        and upper(btrim(u.section)) = classroom.section
        and not exists (select 1 from jsonb_array_elements(fixture->'accounts') a where a->>'email' = u.email)
    ) then
      raise exception 'TSRA % % contains students outside this demo', classroom.grade, classroom.section;
    end if;
    grade_path := (select array['grades', (ordinality - 1)::text]
      from jsonb_array_elements(structure->'grades') with ordinality
      where regexp_replace(lower(btrim(value->>'name')), '^(grade|class)[[:space:]]*', '') = split_part(classroom.grade, ' ', 2));
    if grade_path is null then
      grade_path := array['grades', jsonb_array_length(structure->'grades')::text];
      structure := jsonb_set(structure, grade_path, jsonb_build_object('name', classroom.grade, 'archived', false, 'sections', '[]'::jsonb));
    elsif structure #>> (grade_path || array['name']) <> classroom.grade or structure #>> (grade_path || array['archived']) = 'true' then
      raise exception 'TSRA % is archived or stored under a different label', classroom.grade;
    end if;
    structure := jsonb_set(structure, grade_path || array['sections'], coalesce(structure #> (grade_path || array['sections']), '[]'::jsonb));
    section_path := (select grade_path || array['sections', (ordinality - 1)::text]
      from jsonb_array_elements(structure #> (grade_path || array['sections'])) with ordinality
      where upper(btrim(value->>'name')) = classroom.section);
    if section_path is null then
      section_path := grade_path || array['sections', jsonb_array_length(structure #> (grade_path || array['sections']))::text];
      section_data := jsonb_build_object('name', classroom.section, 'archived', false);
    else
      section_data := structure #> section_path;
      if section_data->>'name' <> classroom.section or section_data->>'archived' = 'true' then
        raise exception 'TSRA % % is archived or stored under a different label', classroom.grade, classroom.section;
      end if;
      if nullif(section_data->>'classTeacherEmail', '') is not null and section_data->>'classTeacherEmail' <> classroom.teacher then
        raise exception 'TSRA % % already has a class teacher', classroom.grade, classroom.section;
      end if;
    end if;
    if mode = 'verify' and section_data->>'classTeacherEmail' is distinct from classroom.teacher then
      raise exception 'Missing TSRA homeroom assignment for % %', classroom.grade, classroom.section;
    end if;
    structure := jsonb_set(structure, section_path, section_data || jsonb_build_object('classTeacherEmail', classroom.teacher));
  end loop;

  if mode = 'check' then
    return;
  elsif mode = 'apply' then
    if structure is distinct from demo_school.academic_structure then
      update public.schools set academic_structure = structure where id = demo_school.id;
    end if;

    insert into public.parent_children (parent_email, child_id)
    select p.parent, u.id
      from jsonb_to_recordset(fixture->'parentLinks') as p(parent text, student text)
      join public.users u on u.email = p.student
    on conflict (parent_email, child_id) do nothing;

    insert into public.teacher_student (teacher_id, student_id, subject)
    select t.id, s.id, l.subject
      from jsonb_to_recordset(fixture->'teacherLinks') as l(teacher text, student text, subject text)
      join public.users t on t.email = l.teacher join public.users s on s.email = l.student
    on conflict (teacher_id, student_id, subject) do nothing;
  elsif exists (
    select 1 from jsonb_to_recordset(fixture->'parentLinks') as p(parent text, student text)
    join public.users u on u.email = p.student
    left join public.parent_children l on l.parent_email = p.parent and l.child_id = u.id
    where l.child_id is null
  ) or exists (
    select 1 from jsonb_to_recordset(fixture->'teacherLinks') as e(teacher text, student text, subject text)
    join public.users t on t.email = e.teacher join public.users s on s.email = e.student
    left join public.teacher_student l on l.teacher_id = t.id and l.student_id = s.id and l.subject = e.subject
    where l.student_id is null
  ) then
    raise exception 'One or more TSRA demo relationships are missing';
  end if;
end
$tsra_demo$;
