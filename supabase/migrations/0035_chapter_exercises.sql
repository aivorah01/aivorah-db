-- 0035_chapter_exercises.sql
-- Student Learning Paths: the questions printed at the end of each textbook
-- chapter (NCERT "Exercises", "Let us reflect", "Exercise 3.2", ...), copied
-- from the chapter PDF with their own headings, numbering and sub-parts, and
-- shown to a student once they finish the chapter. Students type an answer
-- and the server checks it against the chapter.
--
-- Additive only: two new tables, RLS on, no policies (service role only).
-- Written by aivorah-learning-paths-service scripts/build-chapter-exercises.cjs;
-- read by its routes/chapterExercises.js.

create table if not exists "public"."chapter_exercises" (
  -- The chapter's PDF file name, lower case (e.g. 'jesc101.pdf'). This is the
  -- `pdfFile` that /teacher/syllabus/current already returns for each chapter.
  "pdf_file"       text primary key check (pdf_file = lower(pdf_file) and pdf_file like '%.pdf'),
  "curriculum"     text not null default 'CBSE',
  "grade"          integer not null check (grade between 0 and 12),
  "subject"        text not null,
  "book_code"      text not null,          -- e.g. 'jesc1'
  "chapter_no"     integer not null check (chapter_no > 0),
  "chapter_title"  text,
  -- [{ "heading": "Exercises", "instructions": "...", "page": 14,
  --    "questions": [{ "number": "1", "text": "...", "type": "mcq|true_false|fill_blank|match|short|long|activity",
  --                    "options": [{ "label": "(a)", "text": "..." }],
  --                    "parts":   [{ "label": "(a)", "text": "..." }],
  --                    "page": 14, "hasFigure": false }] }]
  "sections"       jsonb not null default '[]'::jsonb check (jsonb_typeof(sections) = 'array'),
  "question_count" integer not null default 0 check (question_count >= 0),
  "page_from"      integer check (page_from is null or page_from > 0),
  "page_to"        integer check (page_to is null or page_to >= page_from),
  -- What the build could check, e.g. { "script": "latin", "matched": 18, "total": 19, "unmatched": ["7"] }.
  "verification"   jsonb not null default '{}'::jsonb,
  -- Only 'published' rows reach students. 'needs_review' = the copy could not
  -- be fully checked against the book text; 'draft' = held back (e.g. a pilot).
  "status"         text not null default 'draft' check (status in ('draft', 'needs_review', 'published')),
  "source"         text not null default 'ncert_pdf' check (source in ('ncert_pdf', 'manual')),
  "model"          text,
  "created_at"     timestamptz not null default now(),
  "updated_at"     timestamptz not null default now()
);

create index if not exists chapter_exercises_book_idx
  on public.chapter_exercises (grade, subject, book_code, chapter_no);

create table if not exists "public"."chapter_exercise_answers" (
  "id"           uuid primary key default gen_random_uuid(),
  "student_id"   uuid not null references public.users(id) on delete cascade,
  "pdf_file"     text not null references public.chapter_exercises(pdf_file) on delete cascade,
  -- Section index + question number (+ part label), e.g. '0:3' or '0:3(b)'.
  "question_key" text not null check (length(question_key) between 1 and 40),
  "answer"       text not null check (length(answer) between 1 and 4000),
  "verdict"      text not null check (verdict in ('correct', 'partly', 'not_yet', 'unchecked')),
  "feedback"     text,
  "created_at"   timestamptz not null default now()
);

create index if not exists chapter_exercise_answers_student_idx
  on public.chapter_exercise_answers (student_id, pdf_file, question_key, created_at desc);

alter table public.chapter_exercises enable row level security;         -- no policies: service role only
alter table public.chapter_exercise_answers enable row level security;  -- no policies: service role only

comment on table public.chapter_exercises is
  'End-of-chapter textbook exercises per chapter PDF, copied with the book''s own headings and numbering.';
comment on table public.chapter_exercise_answers is
  'Students'' typed answers to chapter exercises and the server''s feedback on each.';
