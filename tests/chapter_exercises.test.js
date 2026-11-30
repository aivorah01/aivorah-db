// Runs 0035 on PGlite: end-of-chapter textbook exercises and students' answers.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const { PGlite } = require('@electric-sql/pglite');

const MIGRATION = fs.readFileSync(path.join(__dirname, '..', 'supabase', 'migrations', '0035_chapter_exercises.sql'), 'utf8');
const S = '11111111-1111-4111-8111-111111111111';
const SECTIONS = JSON.stringify([{ heading: 'Exercises', page: 14, questions: [{ number: '1', text: 'Why should a magnesium ribbon be cleaned before burning in air?', type: 'short', page: 14 }] }]);

async function freshDb() {
  const db = new PGlite();
  await db.exec(`create role anon; create role authenticated;
    create table users (id uuid primary key, email text);
    insert into users values ('${S}', 'demo@x.com');`);
  await db.exec(MIGRATION);
  await db.exec(MIGRATION); // safe to re-run
  return db;
}
const addChapter = (db, over = {}) => db.query(
  `insert into chapter_exercises (pdf_file, grade, subject, book_code, chapter_no, chapter_title, sections, question_count, page_from, page_to, status)
   values ($1, $2, 'Science', 'jesc1', 1, 'Chemical Reactions and Equations', $3, 1, $4, $5, $6) returning status, source`,
  [over.pdf || 'jesc101.pdf', over.grade ?? 10, over.sections || SECTIONS, over.from ?? 14, over.to ?? 15, over.status || 'draft']);
const addAnswer = (db, over = {}) => db.query(
  `insert into chapter_exercise_answers (student_id, pdf_file, question_key, answer, verdict)
   values ($1, $2, $3, $4, $5) returning id`,
  [S, over.pdf || 'jesc101.pdf', over.key || '0:1', over.answer ?? 'To remove the oxide layer.', over.verdict || 'correct']);

test('a chapter is saved as a draft from the NCERT PDF by default', async () => {
  const db = await freshDb();
  const { rows } = await addChapter(db);
  assert.deepEqual(rows[0], { status: 'draft', source: 'ncert_pdf' });
  const r = (await db.query(`select sections from chapter_exercises where pdf_file = 'jesc101.pdf'`)).rows[0];
  assert.equal(r.sections[0].questions[0].number, '1');
});

test('the key is a lower-case PDF name; grade, pages, status and sections are checked', async () => {
  const db = await freshDb();
  await assert.rejects(addChapter(db, { pdf: 'JESC101.pdf' }));
  await assert.rejects(addChapter(db, { pdf: 'jesc101' }));
  await assert.rejects(addChapter(db, { pdf: 'a.pdf', grade: 13 }));
  await assert.rejects(addChapter(db, { pdf: 'b.pdf', from: 15, to: 14 }));
  await assert.rejects(addChapter(db, { pdf: 'c.pdf', status: 'live' }));
  await assert.rejects(addChapter(db, { pdf: 'd.pdf', sections: '{"questions":[]}' }));
  await addChapter(db, { pdf: 'e.pdf', grade: 0, status: 'published' });
});

test('answers need a known verdict and a sensible length, and belong to a real chapter', async () => {
  const db = await freshDb();
  await addChapter(db);
  await addAnswer(db);
  await assert.rejects(addAnswer(db, { verdict: 'graded' }));
  await assert.rejects(addAnswer(db, { answer: '' }));
  await assert.rejects(addAnswer(db, { answer: 'x'.repeat(4001) }));
  await assert.rejects(addAnswer(db, { pdf: 'nope.pdf' }));
});

test('deleting the student or the chapter removes the answers; RLS is on for both tables', async () => {
  const db = await freshDb();
  await addChapter(db);
  await addAnswer(db);
  await db.query(`delete from users where id = '${S}'`);
  assert.equal((await db.query('select count(*)::int n from chapter_exercise_answers')).rows[0].n, 0);
  await db.query(`insert into users values ('${S}', 'demo@x.com')`);
  await addAnswer(db);
  await db.query(`delete from chapter_exercises`);
  assert.equal((await db.query('select count(*)::int n from chapter_exercise_answers')).rows[0].n, 0);
  const { rows } = await db.query(`select relname, relrowsecurity from pg_class where relname in ('chapter_exercises', 'chapter_exercise_answers') order by relname`);
  assert.deepEqual(rows.map((r) => r.relrowsecurity), [true, true]);
});
