// Runs 0041 on PGlite on top of the whole migration chain: existing timetable
// teachers become assignments (only the class + subject they really teach),
// duplicates are refused, ending an assignment is revision-checked, removes
// only that subject's teacher_student links, and publishes the timetable
// drafts in the same transaction (or rolls everything back).
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { PGlite } = require('@electric-sql/pglite');

const DIR = path.join(__dirname, '..', 'supabase', 'migrations');
const files = fs.readdirSync(DIR).filter((f) => /^\d{4}_.*\.sql$/.test(f)).sort();
const load = (f) => fs.readFileSync(path.join(DIR, f), 'utf8').replace(/^create extension.*$/gim, '');

const S = 'aaaaaaaa-0000-4000-8000-000000000001';
const OTHER = 'bbbbbbbb-0000-4000-8000-000000000002';
const T1 = '20000000-0000-4000-8000-000000000001';
const T2 = '20000000-0000-4000-8000-000000000002';
const KID_5B = '10000000-0000-4000-8000-000000000001';
const KID_5A = '10000000-0000-4000-8000-000000000002';

let db;
const one = async (sql, p) => (await db.query(sql, p)).rows[0];
const all = async (sql, p) => (await db.query(sql, p)).rows;

before(async () => {
  db = new PGlite();
  await db.exec(`create role anon; create role authenticated; create role service_role bypassrls;
    create schema if not exists extensions; create schema if not exists auth;
    create table auth.users (id uuid primary key, email text);
    create function auth.uid() returns uuid language sql as $$ select null::uuid $$;
    create function auth.jwt() returns jsonb language sql as $$ select '{}'::jsonb $$;
    create function auth.role() returns text language sql as $$ select 'service_role'::text $$;`);
  for (const f of files.filter((x) => Number(x.slice(0, 4)) <= 39)) await db.exec(load(f));
  // Live timetables as of today: T1 teaches Maths in 5 B (twice) and Art in 5 B;
  // a slot whose teacher belongs to another school must not become an assignment.
  await db.exec(`
    insert into schools (id, name, curriculum, academic_year) values ('${S}', 'Alpha', 'IB', '2026-27'), ('${OTHER}', 'Beta', 'CBSE', null);
    insert into users (id, name, email, role, school_id, grade, section) values
      ('${T1}', 'Priya', 'priya@a.test', 'teacher', '${S}', null, null),
      ('${T2}', 'Ravi', 'ravi@b.test', 'teacher', '${OTHER}', null, null),
      ('${KID_5B}', 'Kid B', 'kb@a.test', 'student', '${S}', 'Grade 5', 'B'),
      ('${KID_5A}', 'Kid A', 'ka@a.test', 'student', '${S}', 'Grade 5', 'A');
    insert into class_timetables (id, school_id, grade, section, period_defs) values
      ('40000000-0000-4000-8000-000000000001', '${S}', 'Grade 5', 'B', '[{"code":"P1","start":"08:00","end":"08:45","isBreak":false},{"code":"P2","start":"08:45","end":"09:30","isBreak":false}]');
    insert into timetable_slots (timetable_id, day_of_week, period_code, subject_name, teacher_id) values
      ('40000000-0000-4000-8000-000000000001', 'MON', 'P1', 'Mathematics', '${T1}'),
      ('40000000-0000-4000-8000-000000000001', 'TUE', 'P1', 'mathematics ', '${T1}'),
      ('40000000-0000-4000-8000-000000000001', 'WED', 'P1', 'Art', '${T1}'),
      ('40000000-0000-4000-8000-000000000001', 'THU', 'P1', 'Science', '${T2}'),
      ('40000000-0000-4000-8000-000000000001', 'FRI', 'P1', 'Library', null);
    insert into teacher_student (teacher_id, student_id, subject) values
      ('${T1}', '${KID_5B}', 'Mathematics'), ('${T1}', '${KID_5B}', 'Homeroom'), ('${T1}', '${KID_5A}', 'Mathematics');
  `);
  // 0040 turns these slots into published version 1; 0041 adds the assignments.
  await db.exec(load('0040_timetable_management.sql'));
  await db.exec(load('0041_teacher_class_assignments.sql'));
});
after(async () => { await db.close(); });

test('backfill: one assignment per real teacher + class + subject, same school only', async () => {
  const rows = await all("select teacher_id, grade, section, subject, source, academic_year from teacher_class_assignments order by subject");
  assert.deepEqual(rows.map((r) => [r.teacher_id, r.grade, r.section, r.subject]), [[T1, 'Grade 5', 'B', 'Art'], [T1, 'Grade 5', 'B', 'Mathematics']]);
  assert.ok(rows.every((r) => r.source === 'timetable_backfill' && r.academic_year === '2026-27'));
  // Re-running the migration adds nothing.
  await db.exec(load('0041_teacher_class_assignments.sql'));
  assert.equal((await one('select count(*)::int n from teacher_class_assignments')).n, 2);
});

test('duplicates (any case) are refused; another section or subject is fine', async () => {
  await assert.rejects(db.query(`insert into teacher_class_assignments (school_id, teacher_id, grade, section, subject) values ($1, $2, 'grade 5', 'b', 'MATHEMATICS')`, [S, T1]), /teacher_class_assignments_active_uniq/);
  await db.query(`insert into teacher_class_assignments (school_id, teacher_id, grade, section, subject) values ($1, $2, 'Grade 5', 'A', 'Mathematics')`, [S, T1]);
  await assert.rejects(db.query(`insert into teacher_class_assignments (school_id, teacher_id, grade, section, subject) values ($1, $2, 'Grade 5', 'A', '  ')`, [S, T1]), /check/);
});

test('ending is revision-checked and removes only that subject\'s links in that class', async () => {
  const a = await one("select id, revision from teacher_class_assignments where section = 'A' and subject = 'Mathematics'");
  await assert.rejects(db.query('select teacher_assignment_end($1,$2,$3,$4,$5,$6,$7,$8,$9)', [S, a.id, a.revision + 1, 'admin@a.test', null, null, null, null, '2026-12-04']), /TA_STALE/);
  const r = (await one('select teacher_assignment_end($1,$2,$3,$4,$5,$6,$7,$8,$9) as r', [S, a.id, a.revision, 'admin@a.test', 'moved', null, null, null, '2026-12-04'])).r;
  assert.equal(r.links_removed, 1);
  const links = await all('select student_id, subject from teacher_student order by subject, student_id');
  assert.deepEqual(links.map((l) => `${l.student_id === KID_5B ? '5B' : '5A'} ${l.subject}`), ['5B Homeroom', '5B Mathematics']);
  const ended = await one('select status, ended_by, end_reason from teacher_class_assignments where id = $1', [a.id]);
  assert.deepEqual(ended, { status: 'ended', ended_by: 'admin@a.test', end_reason: 'moved' });
  await assert.rejects(db.query('select teacher_assignment_end($1,$2,$3,$4,$5,$6,$7,$8,$9)', [S, a.id, null, 'x', null, null, null, null, '2026-12-04']), /TA_NOT_ACTIVE/);
  // Ended rows don't block a new assignment for the same class + subject.
  await db.query(`insert into teacher_class_assignments (school_id, teacher_id, grade, section, subject) values ($1, $2, 'Grade 5', 'A', 'Mathematics')`, [S, T1]);
});

test('ending with timetable drafts publishes them in the same transaction, or rolls everything back', async () => {
  const a = await one("select id, revision from teacher_class_assignments where section = 'B' and subject = 'Art'");
  const live = await one("select id, period_defs, entries from timetable_versions where target_key = 'class:Grade 5|B' and status = 'published'");
  const entries = live.entries.map((e) => (e.subject === 'Art' ? { ...e, teacherId: null } : e));
  const draft = await one(`insert into timetable_versions (school_id, kind, grade, section, target_key, version_no, status, period_defs, entries, based_on_version_id, source)
    values ($1, 'class', 'Grade 5', 'B', 'class:Grade 5|B', 2, 'draft', $2, $3, $4, 'edit') returning id, revision`, [S, JSON.stringify(live.period_defs), JSON.stringify(entries), live.id]);

  // Stale school publish counter -> nothing happens (assignment stays active, draft stays a draft).
  await assert.rejects(db.query('select teacher_assignment_end($1,$2,$3,$4,$5,$6,$7,$8,$9)', [S, a.id, a.revision, 'admin@a.test', null, [draft.id], [draft.revision], 99, '2026-12-04']), /TT_STALE_SCHOOL/);
  assert.equal((await one('select status from teacher_class_assignments where id = $1', [a.id])).status, 'active');
  assert.equal((await one('select status from timetable_versions where id = $1', [draft.id])).status, 'draft');

  const rev = Number((await one('select coalesce(max(publish_revision), 0) r from timetable_school_state where school_id = $1', [S])).r);
  const r = (await one('select teacher_assignment_end($1,$2,$3,$4,$5,$6,$7,$8,$9) as r', [S, a.id, a.revision, 'admin@a.test', null, [draft.id], [draft.revision], rev, '2026-12-04'])).r;
  assert.equal(r.published.versions[0].status, 'published');
  assert.equal((await one("select teacher_id from timetable_slots where subject_name = 'Art'")).teacher_id, null);
  assert.equal((await one('select status from teacher_class_assignments where id = $1', [a.id])).status, 'ended');
});

test('browsers cannot read assignments or call the function', async () => {
  await db.exec('set role authenticated');
  try {
    await assert.rejects(db.query('select * from teacher_class_assignments'), { code: '42501' });
    await assert.rejects(db.query(`select teacher_assignment_end('${S}', '${S}', 1, 'x', null, null, null, null, '2026-12-04')`), { code: '42501' });
  } finally { await db.exec('reset role'); }
});
