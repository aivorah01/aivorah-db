// Runs 0040 on PGlite on top of the whole migration chain (0001-0039):
// existing class timetables become published version 1 with the same slot ids,
// publish is all-or-nothing and mirrors into the live tables, stale drafts and
// concurrent publishes are refused, scheduled versions go live on their date,
// and browsers (anon/authenticated) cannot touch any of it.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { PGlite } = require('@electric-sql/pglite');

const DIR = path.join(__dirname, '..', 'supabase', 'migrations');
const files = fs.readdirSync(DIR).filter((f) => /^\d{4}_.*\.sql$/.test(f)).sort();
const upTo = (n) => files.filter((f) => Number(f.slice(0, 4)) <= n);

const SCHOOL = 'aaaaaaaa-0000-4000-8000-000000000001';
const OTHER = 'bbbbbbbb-0000-4000-8000-000000000002';
const T1 = '20000000-0000-4000-8000-000000000001';
const T2 = '20000000-0000-4000-8000-000000000002';
const SLOT = '30000000-0000-4000-8000-000000000001';

let db;
before(async () => {
  db = new PGlite();
  // What Supabase provides and PGlite lacks: roles, the auth schema, and the
  // extensions (pg_stat_statements, vault) the baseline asks for.
  await db.exec(`create role anon; create role authenticated; create role service_role bypassrls;
    create schema if not exists extensions; create schema if not exists auth;
    create table auth.users (id uuid primary key, email text);
    create function auth.uid() returns uuid language sql as $$ select null::uuid $$;
    create function auth.jwt() returns jsonb language sql as $$ select '{}'::jsonb $$;
    create function auth.role() returns text language sql as $$ select 'service_role'::text $$;`);
  const load = (f) => fs.readFileSync(path.join(DIR, f), 'utf8').replace(/^create extension.*$/gim, '');
  for (const f of upTo(39)) await db.exec(load(f));
  // A live timetable as the old screens saved it.
  await db.exec(`
    insert into schools (id, name, curriculum) values ('${SCHOOL}', 'Alpha School', 'IB'), ('${OTHER}', 'Beta School', 'CBSE');
    insert into users (id, name, email, role, school_id) values
      ('${T1}', 'Teacher One', 't1@x.test', 'teacher', '${SCHOOL}'),
      ('${T2}', 'Teacher Two', 't2@x.test', 'teacher', '${SCHOOL}');
    insert into class_timetables (id, school_id, grade, section, title, period_defs, updated_by) values
      ('40000000-0000-4000-8000-000000000001', '${SCHOOL}', 'Grade 3', 'A', 'Grade 3 A Timetable',
       '[{"code":"P1","start":"08:00","end":"08:45","isBreak":false},{"code":"LUNCH","start":"08:45","end":"09:15","isBreak":true},{"code":"P2","start":"09:15","end":"10:00","isBreak":false}]',
       'admin@x.test');
    insert into timetable_slots (id, timetable_id, day_of_week, period_code, subject_name, room_name, teacher_id) values
      ('${SLOT}', '40000000-0000-4000-8000-000000000001', 'MON', 'P1', 'Mathematics', 'R-101', '${T1}'),
      ('30000000-0000-4000-8000-000000000002', '40000000-0000-4000-8000-000000000001', 'SAT', 'P2', 'Art', null, null);
  `);
  await db.exec(fs.readFileSync(path.join(DIR, '0040_timetable_management.sql'), 'utf8'));
});
after(async () => { await db.close(); });

const one = async (sql, params) => (await db.query(sql, params)).rows[0];

test('existing class timetables become published version 1 with the same slots', async () => {
  const v = await one("select * from timetable_versions where target_key = 'class:Grade 3|A'");
  assert.equal(v.status, 'published');
  assert.equal(v.version_no, 1);
  assert.equal(v.source, 'legacy');
  assert.deepEqual(v.working_days, ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT']);
  assert.deepEqual(v.period_defs.map((p) => [p.id, p.type]), [['P1', 'class'], ['LUNCH', 'lunch'], ['P2', 'class']]);
  const math = v.entries.find((e) => e.day === 'MON');
  assert.equal(math.id, SLOT);
  assert.equal(math.teacherId, T1);
  assert.equal(math.subject, 'Mathematics');
  const ct = await one("select live_version_id from class_timetables where grade = 'Grade 3'");
  assert.equal(ct.live_version_id, v.id);
  // Running the backfill again (migration re-applied) adds nothing.
  await db.exec(fs.readFileSync(path.join(DIR, '0040_timetable_management.sql'), 'utf8'));
  assert.equal((await one("select count(*)::int n from timetable_versions")).n, 1);
});

async function draft({ target = 'class:Grade 3|A', grade = 'Grade 3', section = 'A', teacher = null, no, basedOn, entries, effective = null }) {
  const kind = teacher ? 'teacher' : 'class';
  return one(`insert into timetable_versions (school_id, kind, grade, section, teacher_id, target_key, version_no, status, title,
      period_defs, entries, based_on_version_id, effective_from, source)
    values ($1, $2, $3, $4, $5, $6, $7, 'draft', 'T', $8, $9, $10, $11, 'edit') returning *`, [
    SCHOOL, kind, teacher ? null : grade, teacher ? null : section, teacher, teacher ? `teacher:${teacher}` : target, no,
    JSON.stringify([{ id: 'P1', code: 'P1', start: '08:00', end: '08:45', type: 'class' }, { id: 'P2', code: 'P2', start: '09:15', end: '10:00', type: 'class' }]),
    JSON.stringify(entries), basedOn, effective,
  ]);
}
const state = async () => Number((await one('select publish_revision from timetable_school_state where school_id = $1', [SCHOOL]))?.publish_revision ?? 0);
const publish = (ids, revs, schoolRev, today = '2026-12-03') => db.query(
  'select timetable_publish($1, $2, $3, $4, $5, $6) as r', [SCHOOL, ids, revs, schoolRev, 'admin@x.test', today]);

test('publishing a class draft replaces the live slots and supersedes the old version', async () => {
  const v1 = await one("select id from timetable_versions where target_key = 'class:Grade 3|A' and version_no = 1");
  const d = await draft({ no: 2, basedOn: v1.id, entries: [
    { id: '30000000-0000-4000-8000-0000000000aa', day: 'TUE', periodId: 'P2', periodCode: 'P2', type: 'class', subject: 'English', room: 'R-102', teacherId: T2 },
    { id: 'not-a-uuid', day: 'WED', periodId: 'P1', periodCode: 'P1', type: 'sports', subject: '', room: 'Field' },
    { id: 'x', day: 'THU', periodId: 'P1', periodCode: 'P1', type: 'free' },
  ] });
  const r = (await publish([d.id], [d.revision], await state())).rows[0].r;
  assert.equal(r.versions[0].status, 'published');
  assert.equal((await one('select status from timetable_versions where id = $1', [v1.id])).status, 'superseded');
  const v2 = await one('select * from timetable_versions where id = $1', [d.id]);
  assert.equal(v2.previous_version_id, v1.id);
  const slots = (await db.query("select day_of_week, subject_name, session_type, teacher_id from timetable_slots order by day_of_week")).rows;
  assert.deepEqual(slots.map((s) => [s.day_of_week, s.subject_name, s.session_type]), [['TUE', 'English', 'class'], ['WED', 'Sports', 'sports']]);
  const ct = await one("select period_defs, live_version_id from class_timetables where grade = 'Grade 3'");
  assert.equal(ct.live_version_id, d.id);
  assert.equal(ct.period_defs[0].isBreak, false);
});

test('a stale draft, a stale school check or a moved head is refused and changes nothing', async () => {
  const head = await one("select id from timetable_versions where target_key = 'class:Grade 3|A' and status = 'published'");
  const d = await draft({ no: 3, basedOn: head.id, entries: [{ id: 'a', day: 'MON', periodId: 'P1', periodCode: 'P1', type: 'class', subject: 'Science' }] });
  const before = (await db.query('select * from timetable_slots order by id')).rows;
  await assert.rejects(publish([d.id], [d.revision + 1], await state()), /TT_STALE_DRAFT/);
  await assert.rejects(publish([d.id], [d.revision], (await state()) - 1), /TT_STALE_SCHOOL/);
  await db.query("update timetable_versions set based_on_version_id = null where id = $1", [d.id]);
  await assert.rejects(publish([d.id], [d.revision], await state()), /TT_STALE_HEAD/);
  assert.deepEqual((await db.query('select * from timetable_slots order by id')).rows, before);
  assert.equal((await one('select status from timetable_versions where id = $1', [d.id])).status, 'draft');
  await db.query("update timetable_versions set status = 'discarded' where id = $1", [d.id]);
});

test('several drafts publish together or not at all', async () => {
  const head = await one("select id from timetable_versions where target_key = 'class:Grade 3|A' and status = 'published'");
  const cls = await draft({ no: 4, basedOn: head.id, entries: [{ id: 'c', day: 'MON', periodId: 'P1', periodCode: 'P1', type: 'class', subject: 'Music', teacherId: T1 }] });
  // Unknown teacher id: the live insert fails on the users FK -> whole publish rolls back.
  const bad = await draft({ target: 'class:Grade 4|B', grade: 'Grade 4', section: 'B', no: 1, basedOn: null,
    entries: [{ id: 'd', day: 'MON', periodId: 'P1', periodCode: 'P1', type: 'class', subject: 'Art', teacherId: '99999999-0000-4000-8000-000000000009' }] });
  const teacher = await draft({ teacher: T1, no: 1, basedOn: null, entries: [{ id: 't', day: 'MON', periodId: 'P1', periodCode: 'P1', grade: 'Grade 3', section: 'A', subject: 'Music' }] });
  const rev = await state();
  await assert.rejects(publish([cls.id, teacher.id, bad.id], [cls.revision, teacher.revision, bad.revision], rev));
  assert.equal((await one('select status from timetable_versions where id = $1', [cls.id])).status, 'draft');
  assert.equal((await one('select status from timetable_versions where id = $1', [teacher.id])).status, 'draft');
  assert.equal((await one("select count(*)::int n from class_timetables where grade = 'Grade 4'")).n, 0);
  assert.equal(await state(), rev);

  await db.query("update timetable_versions set status = 'discarded' where id = $1", [bad.id]);
  const r = (await publish([cls.id, teacher.id], [cls.revision, teacher.revision], rev)).rows[0].r;
  assert.equal(r.school_revision, rev + 1);
  assert.deepEqual(r.versions.map((v) => v.status), ['published', 'published']);
  assert.equal((await one("select subject_name from timetable_slots where day_of_week = 'MON'")).subject_name, 'Music');
});

test('a version dated in the future stays scheduled until its day', async () => {
  const head = await one("select id from timetable_versions where target_key = 'class:Grade 3|A' and status = 'published'");
  const d = await draft({ no: 5, basedOn: head.id, effective: '2027-01-04',
    entries: [{ id: 'e', day: 'FRI', periodId: 'P2', periodCode: 'P2', type: 'library', subject: 'Library' }] });
  await publish([d.id], [d.revision], await state());
  assert.equal((await one('select status from timetable_versions where id = $1', [d.id])).status, 'scheduled');
  assert.equal((await one("select subject_name from timetable_slots where day_of_week = 'MON'")).subject_name, 'Music');
  assert.equal((await one("select timetable_activate_due($1, '2027-01-03') as n", [SCHOOL])).n, 0);
  assert.equal((await one("select timetable_activate_due($1, '2027-01-04') as n", [SCHOOL])).n, 1);
  assert.equal((await one('select status from timetable_versions where id = $1', [d.id])).status, 'published');
  assert.equal((await one('select status from timetable_versions where id = $1', [head.id])).status, 'superseded');
  assert.deepEqual((await db.query('select day_of_week, session_type from timetable_slots')).rows, [{ day_of_week: 'FRI', session_type: 'library' }]);
});

test('one open draft per target, and the target key must match the class or teacher', async () => {
  await draft({ teacher: T2, no: 1, basedOn: null, entries: [] });
  await assert.rejects(draft({ teacher: T2, no: 2, basedOn: null, entries: [] }), /timetable_versions_one_draft/);
  await assert.rejects(db.query(`insert into timetable_versions (school_id, kind, grade, section, target_key, version_no)
    values ($1, 'class', 'Grade 3', 'A', 'class:Grade 9|A', 9)`, [SCHOOL]), /timetable_versions_target_check/);
});

test('timetable_updated notifications are allowed and older types still are', async () => {
  const types = (await one(`select pg_get_constraintdef(oid) d from pg_constraint where conname = 'notifications_type_check'`)).d;
  for (const t of ['timetable_updated', 'assignment_feedback', 'class_post', 'announcement']) assert.match(types, new RegExp(t));
  assert.match((await one(`select pg_get_constraintdef(oid) d from pg_constraint where conname = 'notifications_entity_type_check'`)).d, /'timetable'/);
});

test('browsers cannot read the tables or call the functions', async () => {
  await db.exec('set role authenticated');
  try {
    await assert.rejects(db.query('select * from timetable_versions'), { code: '42501' });
    await assert.rejects(db.query('select * from timetable_period_settings'), { code: '42501' });
    await assert.rejects(db.query(`select timetable_activate_due('${SCHOOL}', '2027-01-01')`), { code: '42501' });
  } finally {
    await db.exec('reset role');
  }
});
