const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { PGlite } = require('@electric-sql/pglite');
const { seedSql } = require('../scripts/seed-tsra-demo');

const baseline = readFileSync(join(__dirname, '../supabase/migrations/0001_baseline.sql'), 'utf8');
const tables = ['schools', 'users', 'user_preferences', 'student_stats', 'parent_children', 'teacher_student'];
const schema = tables.map((name) =>
  baseline.match(new RegExp(`create table if not exists "public"\\."${name}" \\([\\s\\S]*?\\n\\);`))[0]
).join('\n');
const ids = Object.fromEntries(
  ['s1', 's2', 's3', 's4', 's5', 's6', 's7', 't1', 't2', 't3', 'p1', 'p2', 'p3', 'p4', 'p5']
    .map((alias) => [alias, `firebase-${alias}`])
);

async function setup(t) {
  const db = new PGlite();
  t.after(() => db.close());
  await db.exec(schema + `
    alter table user_preferences add primary key (user_email);
    alter table student_stats add unique (student_id);
    alter table parent_children add unique (parent_email, child_id);
    alter table teacher_student add primary key (teacher_id, student_id, subject);
    alter table users add unique (email);
    alter table users add column dob date, add column gender text, add column state text, add column country text;
    insert into schools (name, curriculum, academic_structure) values
      ('TSRA', 'IB', '{"grades":[{"name":"Grade 6","sections":[{"name":"A","classTeacherEmail":"original@example.invalid"}]}]}'),
      ('Other school', 'CBSE', null);
    insert into users (name, email, role, school_id)
    select 'Existing Admin', 'admin@example.invalid', 'school_admin', id from schools where name = 'TSRA';
  `);
  return db;
}

test('provisions the CBSE demo cohort and can be rerun without duplicating links', async (t) => {
  const db = await setup(t);
  await db.exec(`
    insert into users (name, email, role, school_id, school, dob, onboarding_complete)
    select 'Aarav Sharma', 's1@aivorah.demo', 'student', id, name, '2013-06-14', true
    from schools where name = 'TSRA';
    insert into user_preferences (user_email, data)
    values ('s1@aivorah.demo', '{"avatarStyle":"explorer"}');
  `);
  await db.exec(seedSql('check'));
  await db.exec(seedSql('apply', ids));
  await db.exec(seedSql('apply', ids));
  await db.exec(seedSql('verify', ids));

  const rows = async (sql) => (await db.query(sql)).rows;
  assert.deepEqual(await rows(`select role, count(*)::int as count from users
    where email like '%@aivorah.demo' group by role order by role`), [
    { role: 'parent', count: 5 }, { role: 'student', count: 7 }, { role: 'teacher', count: 3 },
  ]);
  assert.deepEqual(await rows(`select count(*)::int as count from users
    where email like '%@aivorah.demo' and name ~ '^[A-Z][a-z]+ [A-Z][a-z]+$'
    and gender in ('Male', 'Female') and dob is not null
    and location = 'Hyderabad, India' and state = 'Telangana' and country = 'India'
    and onboarding_complete and status = 'active'`), [{ count: 15 }]);
  assert.deepEqual((await rows(`select grade, section, array_agg(upper(split_part(email, '@', 1)) order by email) as students
    from users where role = 'student' and curriculum = 'CBSE' group by grade, section order by grade, section`)), [
    { grade: 'Grade 8', section: 'A', students: ['S1', 'S4', 'S7'] },
    { grade: 'Grade 8', section: 'B', students: ['S3', 'S6'] },
    { grade: 'Grade 9', section: 'A', students: ['S2', 'S5'] },
  ]);
  assert.deepEqual(await rows(`select split_part(parent_email, '@', 1) as parent,
    array_agg(upper(split_part(u.email, '@', 1)) order by u.email) as children
    from parent_children p join users u on u.id = p.child_id group by parent order by parent`), [
    { parent: 'p1', children: ['S1', 'S2'] }, { parent: 'p2', children: ['S3'] },
    { parent: 'p3', children: ['S4'] }, { parent: 'p4', children: ['S5'] },
    { parent: 'p5', children: ['S6'] }, { parent: 't1', children: ['S7'] },
  ]);
  assert.deepEqual(await rows(`select upper(split_part(t.email, '@', 1)) as name, l.subject,
    array_agg(upper(split_part(s.email, '@', 1)) order by s.email) as students
    from teacher_student l join users t on l.teacher_id = t.id join users s on l.student_id = s.id
    group by t.email, l.subject order by t.email, l.subject`), [
    { name: 'T1', subject: 'Homeroom', students: ['S1', 'S4', 'S7'] },
    { name: 'T1', subject: 'Mathematics', students: ['S1', 'S3', 'S4', 'S6', 'S7'] },
    { name: 'T2', subject: 'English', students: ['S2', 'S3', 'S5', 'S6'] },
    { name: 'T2', subject: 'Homeroom', students: ['S2', 'S5'] },
    { name: 'T2', subject: 'Science', students: ['S1', 'S2', 'S3', 'S4', 'S5', 'S6', 'S7'] },
    { name: 'T3', subject: 'English', students: ['S1', 'S3', 'S4', 'S6', 'S7'] },
    { name: 'T3', subject: 'Homeroom', students: ['S3', 'S6'] },
  ]);
  assert.deepEqual(await rows(`select data->'roles' as roles from user_preferences where user_email like 't1@%'`),
    [{ roles: ['teacher', 'parent'] }]);
  assert.deepEqual(await rows(`select curriculum, academic_structure #>> '{grades,0,sections,0,classTeacherEmail}' as teacher
    from schools where name = 'TSRA'`), [{ curriculum: 'IB', teacher: 'original@example.invalid' }]);
});

test('blocks an occupied TSRA homeroom and rolls back roster writes', async (t) => {
  const db = await setup(t);
  await db.exec(`insert into users (name, email, role, grade, section, school_id)
    select 'Existing Student', 'student@example.invalid', 'student', '8', 'a', id from schools where name = 'TSRA'`);
  await assert.rejects(db.exec(seedSql('check')), /Grade 8 A contains students outside this demo/);
  await assert.rejects(db.exec(seedSql('apply', ids)), /Grade 8 A contains students outside this demo/);
  const { rows } = await db.query("select count(*)::int as count from users where email like '%@aivorah.demo'");
  assert.deepEqual(rows, [{ count: 0 }]);
});
