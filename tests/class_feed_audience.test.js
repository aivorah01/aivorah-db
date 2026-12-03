const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const { PGlite } = require('@electric-sql/pglite');

const migration = name => readFileSync(join(__dirname, '../supabase/migrations', name), 'utf8');

test('class feed migration keeps legacy posts and protects private writes', async () => {
  const db = new PGlite();
  const baseline = migration('0001_baseline.sql');
  const school = '00000000-0000-0000-0000-000000000001';
  const student = '00000000-0000-0000-0000-000000000002';
  const author = 'teacher@example.org';
  try {
    await db.exec('create role anon; create role authenticated; create role service_role bypassrls;');
    for (const table of ['posts', 'tags', 'attachments', 'comments', 'likes', 'folders']) {
      const prefix = `create table if not exists "public"."class_portfolio_${table}"`;
      const start = baseline.indexOf(prefix);
      assert.ok(start >= 0);
      const end = baseline.indexOf('\n);', start);
      await db.exec(baseline.slice(start, end + 3));
    }
    await db.exec(`
      alter table public.class_portfolio_posts add primary key (id);
      alter table public.class_portfolio_comments add primary key (id);
      alter table public.class_portfolio_attachments add constraint class_portfolio_attachments_file_type_check check (file_type in ('image', 'video'));
      alter table public.class_portfolio_posts enable row level security;
      grant select on public.class_portfolio_posts to authenticated;
      grant select, insert, update, delete on all tables in schema public to service_role;
    `);
    await db.exec(migration('0036_class_portfolio_details.sql'));
    await db.query("insert into public.class_portfolio_posts (school_id, grade, section, caption, created_by, status) values ($1, 'Grade 5', 'A', 'Legacy', $2, 'published')", [school, author]);
    await db.exec(migration('0038_class_feed_audience.sql'));
    const legacy = (await db.query('select id, caption, title, pinned from public.class_portfolio_posts')).rows[0];
    assert.equal(legacy.caption, 'Legacy');
    assert.equal(legacy.title, '');
    assert.equal(legacy.pinned, false);

    await db.exec('set role authenticated');
    await assert.rejects(db.query('select * from public.class_portfolio_posts'), { code: '42501' });
    await assert.rejects(db.query('select public.update_class_portfolio_post_options(null, null, null, null, true)'), { code: '42501' });
    await db.exec('set role service_role');

    const post = { school_id: school, grade: 'Grade 5', section: 'A', title: 'Update', caption: 'Message', created_by: author,
      status: 'published', visibility: 'targeted', kind: 'general', learning_outcomes: [], referenced_post_id: legacy.id };
    const media = [{ file_type: 'file', file_name: 'Notes.pdf', file_size: 10, position: 0, storage_key: 'private/notes.pdf', file_format: 'pdf' }];
    const save = (audience, draftId = null) => db.query(
      'select result.id, result.title from public.save_class_portfolio_post($1, $2, $3, $4) result',
      [JSON.stringify({ ...post, audience_student_ids: audience }), JSON.stringify(media), [], draftId],
    );
    await assert.rejects(save([]), { code: '23514' });
    const saved = (await save([student])).rows[0];
    assert.equal(saved.title, 'Update');
    assert.equal((await db.query('select storage_key from public.class_portfolio_attachments where post_id = $1', [saved.id])).rows[0].storage_key, 'private/notes.pdf');
    assert.equal((await save([student], saved.id)).rows[0].id, null);
    assert.equal((await db.query('select public.update_class_portfolio_post_options($1, $2, $3, $4, true) as updated', [saved.id, school, author, [student]])).rows[0].updated, true);
    assert.equal((await db.query('select student_id from public.class_portfolio_tags where post_id = $1', [saved.id])).rows[0].student_id, student);
  } finally {
    await db.close();
  }
});
