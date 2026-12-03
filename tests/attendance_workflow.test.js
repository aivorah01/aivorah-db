const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const { PGlite } = require('@electric-sql/pglite');

test('attendance drafts, submissions and corrections persist with revision checks', async () => {
  const db = new PGlite();
  const school = '00000000-0000-0000-0000-000000000001';
  const teacher = '00000000-0000-0000-0000-000000000002';
  const student = '00000000-0000-0000-0000-000000000003';
  try {
    await db.exec(`
      create role anon;
      create role authenticated;
      create role service_role bypassrls;
      create table public.users (
        id uuid primary key, school_id uuid, grade text, section text, role text, status text
      );
      grant select on public.users to service_role;
    `);
    const migrate = (name) => db.exec(readFileSync(join(__dirname, '../supabase/migrations', name), 'utf8'));
    await migrate('0009_attendance_records.sql');
    await db.query("insert into public.users values ($1, $2, 'Grade 5', 'A', 'student', 'active')", [student, school]);
    await db.query(
      "insert into public.attendance_records (student_id, school_id, grade, section, date, status) values ($1, $2, 'Grade 5', 'A', '2026-09-01', 'present')",
      [student, school],
    );
    await assert.rejects(db.query('select version, draft, finalized from public.attendance_sessions'), { code: '42P01' });
    await migrate('0037_teacher_attendance_workflow.sql');
    assert.deepEqual((await db.query('select version, draft, finalized from public.attendance_sessions')).rows, []);

    await db.exec('set role authenticated');
    await assert.rejects(
      db.query("select public.write_class_attendance(null, null, null, null, null, null, 'draft', '[]', 0, false)"),
      { code: '42501' },
    );
    await db.exec('set role service_role');
    const write = async (mode, version, status, note, canCorrect = false) => {
      const { rows } = await db.query(
        "select public.write_class_attendance($1, 'Grade 5', 'A', '2026-09-01', $2, 'teacher@example.org', $3, $4, $5, $6) as result",
        [school, teacher, mode, JSON.stringify([{ student_id: student, status, note }]), version, canCorrect],
      );
      return rows[0].result;
    };
    const records = async () => (await db.query('select status, note from public.attendance_records')).rows;

    assert.equal((await write('draft', 0, null, 'Pending')).version, 1);
    assert.deepEqual(await records(), [{ status: 'present', note: null }]);
    assert.match((await write('submit', 0, 'late', 'Bus delay')).conflict, /changed/);
    assert.equal((await write('submit', 1, 'late', 'Bus delay')).finalized, true);
    assert.deepEqual(await records(), [{ status: 'late', note: 'Bus delay' }]);
    assert.match((await write('correct', 2, 'excused', 'Approved')).conflict, /already been submitted/);
    assert.equal((await write('correct', 2, 'excused', 'Approved', true)).version, 3);
    assert.deepEqual(await records(), [{ status: 'excused', note: 'Approved' }]);
  } finally {
    await db.close();
  }
});
