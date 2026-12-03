// Runs 0039 on PGlite: enrolling an existing student, transfers between
// schools (request -> approve/reject/cancel), removal from a school, guardian
// access, audit events, all-or-nothing rollback and who may call the functions.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { PGlite } = require('@electric-sql/pglite');

const MIGRATION = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'migrations', '0039_student_school_enrollment.sql'), 'utf8');

const A = 'aaaaaaaa-0000-4000-8000-000000000001'; // school A
const B = 'bbbbbbbb-0000-4000-8000-000000000002'; // school B
const C = 'cccccccc-0000-4000-8000-000000000003'; // school C
const KID = '10000000-0000-4000-8000-000000000001';
const SIB = '10000000-0000-4000-8000-000000000002';
const SOLO = '10000000-0000-4000-8000-000000000003';
const T1 = '20000000-0000-4000-8000-000000000001';

async function freshDb() {
  const db = new PGlite();
  await db.exec(`
    create role anon; create role authenticated; create role service_role bypassrls; -- as in Supabase
    create table schools (id uuid primary key, name text not null, curriculum text);
    create table users (id uuid primary key default gen_random_uuid(), name text not null, email text not null unique,
      role text, grade text, school text, curriculum text, section text, school_id uuid, status text not null default 'active',
      admission_number text, created_at timestamptz default now(),
      check (status in ('active', 'inactive', 'archived', 'blocked')));
    create table parent_children (id uuid primary key default gen_random_uuid(), parent_email text not null, child_id uuid not null,
      unique (parent_email, child_id));
    create table teacher_student (teacher_id uuid not null, student_id uuid not null, subject text not null, primary key (teacher_id, student_id, subject));
    create table teacher_students (id uuid primary key default gen_random_uuid(), teacher_id uuid not null, student_id uuid not null, section text);
    create table user_preferences (user_email text primary key, data jsonb default '{}'::jsonb);
    create table school_access_requests (id uuid primary key default gen_random_uuid(), user_email text not null, school_id uuid not null,
      status text not null default 'pending', unique (user_email, school_id, status));
    create table chat_channels (id uuid primary key default gen_random_uuid(), school_id uuid not null, name text not null);
    create table chat_channel_members (id uuid primary key default gen_random_uuid(), channel_id uuid not null, user_email text not null);

    insert into schools values ('${A}', 'Alpha School', 'CBSE'), ('${B}', 'Beta School', 'CBSE'), ('${C}', 'Gamma School', 'IB');
    insert into users (id, name, email, role, grade, section, school, school_id, admission_number, curriculum) values
      ('${KID}',  'Riya Sen',  'riya@x.test',  'student', 'Grade 3', 'A', 'Alpha School', '${A}', 'A-1', 'CBSE'),
      ('${SIB}',  'Kabir Sen', 'kabir@x.test', 'student', 'Grade 5', 'B', 'Alpha School', '${A}', 'A-2', 'CBSE'),
      ('${SOLO}', 'Dev Rao',   'dev@x.test',   'student', 'Grade 4', null, null, null, null, 'CBSE'),
      ('${T1}',   'Teacher',   'teach@x.test', 'teacher', null, null, 'Alpha School', '${A}', null, null);
    insert into users (name, email, role, school, school_id) values
      ('Sen Parent', 'sen.parent@x.test', 'parent', 'Alpha School', '${A}'),
      ('Riya Mum',   'riya.mum@x.test',   'parent', 'Alpha School', '${A}'),
      ('Rao Parent', 'rao.parent@x.test', 'parent', null, null),
      ('Admin B',    'admin@b.test',      'school_admin', 'Beta School', '${B}');
    insert into parent_children (parent_email, child_id) values
      ('sen.parent@x.test', '${KID}'), ('sen.parent@x.test', '${SIB}'), ('riya.mum@x.test', '${KID}'), ('rao.parent@x.test', '${SOLO}');
    insert into teacher_student values ('${T1}', '${KID}', 'Homeroom');
    insert into teacher_students (teacher_id, student_id, section) values ('${T1}', '${KID}', 'A');
    insert into user_preferences values ('riya@x.test', '{"school":"Alpha School","schoolId":"${A}","section":"A","xp":120}'),
      ('riya.mum@x.test', '{"school":"Alpha School","schoolId":"${A}"}');
    insert into school_access_requests (user_email, school_id, status) values ('riya@x.test', '${A}', 'approved');
    insert into chat_channels (id, school_id, name) values ('30000000-0000-4000-8000-000000000001', '${A}', 'Grade 3 A');
    insert into chat_channel_members (channel_id, user_email) values
      ('30000000-0000-4000-8000-000000000001', 'riya@x.test'), ('30000000-0000-4000-8000-000000000001', 'riya.mum@x.test'),
      ('30000000-0000-4000-8000-000000000001', 'sen.parent@x.test');
  `);
  await db.exec(MIGRATION);
  await db.exec(MIGRATION); // safe to re-run
  return db;
}

const one = async (db, sql, params = []) => (await db.query(sql, params)).rows[0];
const all = async (db, sql, params = []) => (await db.query(sql, params)).rows;
const rpc = async (db, fn, args) => {
  const marks = args.map((_, i) => `$${i + 1}`).join(', ');
  return (await one(db, `select ${fn}(${marks}) as r`, args)).r;
};
const user = (db, email) => one(db, 'select * from users where email = $1', [email]);
const events = (db, school) => all(db, 'select event, details from school_student_events where school_id = $1 order by created_at, event', [school]);

const enroll = (db, school, email, over = {}) => rpc(db, 'school_enroll_existing_student',
  [school, email, over.grade ?? 'Grade 4', over.section ?? 'C', over.curriculum ?? null, over.admission ?? 'B-9', 'admin@b.test']);
const requestTransfer = (db, to, email, over = {}) => rpc(db, 'school_request_student_transfer',
  [to, email, over.grade ?? 'Grade 3', over.section ?? 'D', null, over.admission ?? 'B-7', over.consent ?? true, 'admin@b.test']);
const review = (db, id, from, decision) => rpc(db, 'school_review_student_transfer', [id, from, decision, 'admin@a.test', null]);
const remove = (db, school, id) => rpc(db, 'school_remove_student', [school, id, 'admin@a.test', 'Left the city']);

test('enrolls a student who has no school: placement, preferences, guardian linked, audited', async () => {
  const db = await freshDb();
  const r = await enroll(db, B, ' DEV@x.test ');
  assert.equal(r.ok, true);
  assert.equal(r.code, 'enrolled');
  const dev = await user(db, 'dev@x.test');
  assert.deepEqual([dev.school_id, dev.school, dev.grade, dev.section, dev.admission_number, dev.status],
    [B, 'Beta School', 'Grade 4', 'C', 'B-9', 'active']);
  assert.equal((await one(db, `select data from user_preferences where user_email = 'dev@x.test'`)).data.schoolId, B);
  const parent = await user(db, 'rao.parent@x.test');
  assert.equal(parent.school_id, B, 'parent of a newly enrolled child gets this school');
  assert.equal(await one(db, `select count(*)::int n from users where email = 'dev@x.test'`).then((x) => x.n), 1, 'no second account');
  const ev = await events(db, B);
  assert.deepEqual(ev.map((e) => e.event), ['enrolled_existing']);
  assert.equal(ev[0].details.previouslyWithdrawn, false);
});

test('refuses: already in this school, archived here, active elsewhere, not a student, unknown, admission clash', async () => {
  const db = await freshDb();
  assert.equal((await enroll(db, A, 'riya@x.test')).code, 'already_enrolled');
  await db.exec(`update users set status = 'archived' where email = 'kabir@x.test'`);
  assert.equal((await enroll(db, A, 'kabir@x.test')).code, 'archived_here');
  assert.equal((await enroll(db, B, 'riya@x.test')).code, 'enrolled_elsewhere');
  assert.equal((await enroll(db, B, 'teach@x.test')).code, 'not_found');
  assert.equal((await enroll(db, B, 'nobody@x.test')).code, 'not_found');
  await db.exec(`update users set admission_number = 'B-9', school_id = '${B}' where email = 'admin@b.test'`); // not a student: no clash
  assert.equal((await enroll(db, B, 'dev@x.test', { admission: 'B-9' })).ok, true);
  await db.exec(`update users set school_id = null, status = 'active' where email = 'dev@x.test'`);
  await db.exec(`insert into users (name, email, role, school_id, admission_number) values ('Other', 'o@x.test', 'student', '${B}', 'B-5')`);
  assert.equal((await enroll(db, B, 'dev@x.test', { admission: 'B-5' })).code, 'admission_taken');
  assert.equal((await user(db, 'dev@x.test')).school_id, null, 'refusal changes nothing');
});

test('a student archived (withdrawn) by another school enrolls and leaves that school cleanly', async () => {
  const db = await freshDb();
  await db.exec(`update users set status = 'archived' where email = 'riya@x.test'`);
  const r = await enroll(db, B, 'riya@x.test');
  assert.equal(r.ok, true);
  assert.equal((await user(db, 'riya@x.test')).school_id, B);
  assert.equal((await all(db, `select * from teacher_student where student_id = '${KID}'`)).length, 0);
  assert.equal((await all(db, `select * from teacher_students where student_id = '${KID}'`)).length, 0);
  assert.equal((await all(db, `select * from chat_channel_members where user_email = 'riya@x.test'`)).length, 0);
  assert.deepEqual((await all(db, `select status from school_access_requests where user_email = 'riya@x.test'`)).map((x) => x.status), ['archived']);
  // Riya's mum had only Riya at Alpha -> follows her to Beta and leaves Alpha's channels.
  assert.equal((await user(db, 'riya.mum@x.test')).school_id, B);
  assert.equal((await all(db, `select * from chat_channel_members where user_email = 'riya.mum@x.test'`)).length, 0);
  // Sen parent still has Kabir at Alpha -> stays at Alpha.
  assert.equal((await user(db, 'sen.parent@x.test')).school_id, A);
  assert.equal((await all(db, `select * from parent_children where child_id = '${KID}'`)).length, 2, 'parent links kept');
  assert.equal((await events(db, B))[0].details.previouslyWithdrawn, true);
  assert.deepEqual((await events(db, A)).map((e) => e.event), ['transfer_out']);
  // keeps the rest of the student's preferences
  assert.equal((await one(db, `select data from user_preferences where user_email = 'riya@x.test'`)).data.xp, 120);
});

test('transfer: request -> approve moves the student in one step and keeps the account and parents', async () => {
  const db = await freshDb();
  assert.equal((await requestTransfer(db, B, 'riya@x.test', { consent: false })).code, 'consent_required');
  const req = await requestTransfer(db, B, 'riya@x.test');
  assert.equal(req.code, 'requested');
  const row = await one(db, 'select * from student_transfer_requests where id = $1', [req.requestId]);
  assert.deepEqual([row.status, row.from_school_id, row.to_school_id, row.guardian_consent], ['pending', A, B, true]);
  assert.equal((await user(db, 'riya@x.test')).school_id, A, 'nothing moves before approval');

  // one open transfer per student
  const dup = await requestTransfer(db, C, 'riya@x.test');
  assert.deepEqual([dup.code, dup.mine, dup.requestId], ['transfer_open', false, null]);
  const again = await requestTransfer(db, B, 'riya@x.test');
  assert.deepEqual([again.code, again.mine, again.requestId], ['transfer_open', true, req.requestId]);
  // only the current school may decide
  assert.equal((await review(db, req.requestId, B, 'approve')).code, 'not_found');

  const done = await review(db, req.requestId, A, 'approve');
  assert.equal(done.code, 'completed');
  const riya = await user(db, 'riya@x.test');
  assert.deepEqual([riya.id, riya.school_id, riya.grade, riya.section, riya.admission_number], [KID, B, 'Grade 3', 'D', 'B-7']);
  assert.equal((await one(db, 'select status from student_transfer_requests where id = $1', [req.requestId])).status, 'completed');
  assert.equal((await all(db, `select * from teacher_student where student_id = '${KID}'`)).length, 0, 'old class links ended');
  assert.equal((await user(db, 'riya.mum@x.test')).school_id, B);
  assert.equal((await user(db, 'sen.parent@x.test')).school_id, A, 'sibling still at Alpha keeps that access');
  assert.deepEqual((await events(db, A)).map((e) => e.event), ['transfer_requested', 'transfer_out']);
  assert.deepEqual((await events(db, B)).map((e) => e.event), ['transfer_requested', 'transfer_completed']);
  // the new school's event never carries Alpha's admission number
  assert.equal((await events(db, B))[1].details.admissionNumber, 'B-7');

  const retry = await review(db, req.requestId, A, 'approve');
  assert.deepEqual([retry.ok, retry.alreadyDone], [true, true]);
});

test('transfer: reject and cancel leave the student where they are', async () => {
  const db = await freshDb();
  const r1 = await requestTransfer(db, B, 'riya@x.test');
  assert.equal((await review(db, r1.requestId, A, 'reject')).code, 'rejected');
  assert.equal((await review(db, r1.requestId, A, 'approve')).code, 'rejected', 'a rejected request cannot be approved later');
  const r2 = await requestTransfer(db, B, 'riya@x.test');
  assert.equal(r2.code, 'requested', 'a new request is allowed after a rejection');
  assert.equal((await rpc(db, 'school_cancel_student_transfer', [r2.requestId, A, 'x'])).code, 'not_found', 'only the asking school cancels');
  assert.equal((await rpc(db, 'school_cancel_student_transfer', [r2.requestId, B, 'admin@b.test'])).code, 'cancelled');
  assert.equal((await review(db, r2.requestId, A, 'approve')).code, 'cancelled');
  assert.equal((await user(db, 'riya@x.test')).school_id, A);
});

test('approve after the student already left the school cancels the request instead', async () => {
  const db = await freshDb();
  const r = await requestTransfer(db, B, 'riya@x.test');
  await db.exec(`update users set school_id = '${C}' where email = 'riya@x.test'`);
  assert.equal((await review(db, r.requestId, A, 'approve')).code, 'student_moved');
  assert.equal((await one(db, 'select status from student_transfer_requests where id = $1', [r.requestId])).status, 'cancelled');
});

test('remove from school: membership ends, account and parent link stay, school-only guardian access revoked', async () => {
  const db = await freshDb();
  const r = await remove(db, A, KID);
  assert.deepEqual([r.ok, r.guardiansRevoked], [true, 1]);
  const riya = await user(db, 'riya@x.test');
  assert.deepEqual([riya.id, riya.school_id, riya.section, riya.admission_number, riya.status, riya.grade],
    [KID, null, null, null, 'active', 'Grade 3']);
  const prefs = (await one(db, `select data from user_preferences where user_email = 'riya@x.test'`)).data;
  assert.equal(prefs.schoolId, undefined);
  assert.equal(prefs.xp, 120);
  assert.equal((await all(db, `select * from parent_children where child_id = '${KID}'`)).length, 2);
  assert.equal((await user(db, 'riya.mum@x.test')).school_id, null, 'only had Riya at Alpha');
  assert.equal((await one(db, `select data from user_preferences where user_email = 'riya.mum@x.test'`)).data.schoolId, undefined);
  assert.equal((await user(db, 'sen.parent@x.test')).school_id, A, 'still has Kabir at Alpha');
  assert.equal((await all(db, `select * from chat_channel_members where user_email in ('riya@x.test', 'riya.mum@x.test')`)).length, 0);
  assert.equal((await all(db, `select * from chat_channel_members where user_email = 'sen.parent@x.test'`)).length, 1);
  const ev = await events(db, A);
  assert.equal(ev[0].event, 'removed');
  assert.deepEqual([ev[0].details.admissionNumber, ev[0].details.section, ev[0].details.reason], ['A-1', 'A', 'Left the city']);

  // the removed student can enroll elsewhere (or come back) as a withdrawn student
  const back = await enroll(db, B, 'riya@x.test');
  assert.equal(back.ok, true);
  assert.equal((await events(db, B))[0].details.previouslyWithdrawn, true);
});

test('remove: another school, a non-student, or a second remove is refused', async () => {
  const db = await freshDb();
  assert.equal((await remove(db, B, KID)).code, 'not_found');
  assert.equal((await remove(db, A, T1)).code, 'not_found');
  assert.equal((await remove(db, A, KID)).ok, true);
  assert.equal((await remove(db, A, KID)).code, 'not_found');
});

test('remove cancels an open transfer for that student', async () => {
  const db = await freshDb();
  const r = await requestTransfer(db, B, 'riya@x.test');
  await remove(db, A, KID);
  assert.equal((await one(db, 'select status from student_transfer_requests where id = $1', [r.requestId])).status, 'cancelled');
});

test('a failure part-way rolls everything back', async () => {
  const db = await freshDb();
  await db.exec(`
    create function boom() returns trigger language plpgsql as $$ begin raise exception 'disk full'; end $$;
    create trigger boom before insert on school_student_events for each row execute function boom();`);
  await assert.rejects(remove(db, A, KID), /disk full/);
  const riya = await user(db, 'riya@x.test');
  assert.deepEqual([riya.school_id, riya.admission_number], [A, 'A-1']);
  assert.equal((await all(db, `select * from teacher_student where student_id = '${KID}'`)).length, 1);
  assert.equal((await user(db, 'riya.mum@x.test')).school_id, A);

  const req = await db.query(`insert into student_transfer_requests (student_id, from_school_id, to_school_id, status, grade, guardian_consent, requested_by)
    values ('${KID}', '${A}', '${B}', 'pending', 'Grade 3', true, 'x') returning id`);
  await assert.rejects(review(db, req.rows[0].id, A, 'approve'), /disk full/);
  assert.equal((await user(db, 'riya@x.test')).school_id, A);
  assert.equal((await one(db, 'select status from student_transfer_requests where id = $1', [req.rows[0].id])).status, 'pending', 'retry is possible');
});

test('browsers cannot call the functions or read the tables; the service role can', async () => {
  const db = await freshDb();
  await db.exec('grant usage on schema public to anon, service_role; grant all on all tables in schema public to service_role;');
  await db.exec('set role anon');
  await assert.rejects(db.query(`select school_remove_student('${A}', '${KID}', 'x', null)`), /permission denied/);
  await assert.rejects(db.query('select * from student_transfer_requests'), /permission denied/);
  await db.exec('reset role; set role service_role');
  const r = (await db.query(`select school_remove_student('${A}', '${KID}', 'x', null) as r`)).rows[0].r;
  assert.equal(r.ok, true);
  await db.exec('reset role');
});
