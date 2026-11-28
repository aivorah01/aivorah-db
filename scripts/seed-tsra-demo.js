// From aivorah-db: node --env-file=.env scripts/seed-tsra-demo.js <check|apply|verify>
// The shared live backend uses the Test DB project in the deployment runbook.
// Set SUPABASE_ACCESS_TOKEN, FIREBASE_API_KEY and TSRA_DEMO_PASSWORD in the environment.
// Use a private, generated password and share it through the team's credential store.
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { fail, query } = require('./lib');

const PROJECT_REF = 'xmwzifxlpmgsrxgxsgan';
// The deployed website currently serves its account routes from this origin.
const LIVE_URL = 'https://aivorah.ai';
const students = [
  ['s1', 'Grade 8', 'A'], ['s2', 'Grade 9', 'A'], ['s3', 'Grade 8', 'B'],
  ['s4', 'Grade 8', 'A'], ['s5', 'Grade 9', 'A'], ['s6', 'Grade 8', 'B'],
  ['s7', 'Grade 8', 'A'],
];
const classes = [
  { grade: 'Grade 8', section: 'A', teacher: 't1', subjects: { t1: ['Mathematics'], t2: ['Science'], t3: ['English'] } },
  { grade: 'Grade 8', section: 'B', teacher: 't3', subjects: { t1: ['Mathematics'], t2: ['Science', 'English'], t3: ['English'] } },
  { grade: 'Grade 9', section: 'A', teacher: 't2', subjects: { t2: ['Science', 'English'] } },
];
const children = { p1: ['s1', 's2'], p2: ['s3'], p3: ['s4'], p4: ['s5'], p5: ['s6'], t1: ['s7'] };
const email = (alias) => `${alias}@aivorah.demo`;
const teachers = ['t1', 't2', 't3'].map((alias) => {
  const byGrade = new Map();
  for (const { grade, subjects } of classes) {
    if (!subjects[alias]) continue;
    byGrade.set(grade, new Set([...(byGrade.get(grade) || []), ...subjects[alias]]));
  }
  const teaches = Array.from(byGrade, ([grade, subjects]) => ({ grade, curriculum: 'CBSE', subjects: [...subjects] }));
  return {
    alias, role: 'teacher', curriculum: 'CBSE', grade: teaches[0].grade,
    preferences: { teaches, teachGrade: teaches[0].grade, teachCurriculum: 'CBSE',
      ...(children[alias] ? { roles: ['teacher', 'parent'] } : {}) },
  };
});
const accounts = [
  ...students.map(([alias, grade, section]) => ({
    alias, grade, section, role: 'student', curriculum: 'CBSE', admission_number: `TSRA-DEMO-${alias.toUpperCase()}`,
    preferences: { grade, section },
  })),
  ...teachers,
  ...['p1', 'p2', 'p3', 'p4', 'p5'].map((alias) => ({ alias, role: 'parent' })),
].map((account) => ({
  ...account, email: email(account.alias), name: account.alias.toUpperCase(),
}));

const parentLinks = Object.entries(children).flatMap(([parent, kids]) =>
  kids.map((child) => ({ parent: email(parent), student: email(child) })));
const teacherLinks = classes.flatMap(({ grade, section, teacher, subjects }) =>
  students.filter(([, g, s]) => g === grade && s === section)
    .flatMap(([student]) => [
      { teacher: email(teacher), student: email(student), subject: 'Homeroom' },
      ...Object.entries(subjects).flatMap(([alias, names]) =>
        names.map((subject) => ({ teacher: email(alias), student: email(student), subject }))),
    ]));

function seedSql(mode, identities = {}) {
  const input = {
    mode,
    accounts: accounts.map((account) => ({ ...account, firebase_uid: identities[account.alias] })),
    classes: classes.map(({ grade, section, teacher }) => ({ grade, section, teacher: email(teacher) })),
    parentLinks, teacherLinks,
  };
  const template = readFileSync(join(__dirname, 'tsra-demo.sql'), 'utf8');
  return template.replace('__TSRA_DEMO_INPUT__', () => `'${JSON.stringify(input).replace(/'/g, "''")}'`);
}

async function firebase(action, account, password) {
  const res = await fetch(`https://identitytoolkit.googleapis.com/v1/accounts:${action}?key=${encodeURIComponent(process.env.FIREBASE_API_KEY)}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: account.email, password, returnSecureToken: true }),
    signal: AbortSignal.timeout(30_000),
  });
  return res.json();
}

async function verifyLogin(account, credential) {
  const headers = { Authorization: `Bearer ${credential.idToken}`, 'Content-Type': 'application/json' };
  const [profileRes, prefsRes] = await Promise.all([
    fetch(`${LIVE_URL}/user/sync`, {
      method: 'POST', headers, body: JSON.stringify({ email: account.email }), signal: AbortSignal.timeout(45_000),
    }),
    fetch(`${LIVE_URL}/user/preferences?email=${encodeURIComponent(account.email)}`, {
      headers, signal: AbortSignal.timeout(45_000),
    }),
  ]);
  if (!profileRes.ok || !prefsRes.ok) {
    throw new Error(`${account.alias}: profile HTTP ${profileRes.status}, preferences HTTP ${prefsRes.status}`);
  }
  const [profile, prefs] = await Promise.all([profileRes.json(), prefsRes.json()]);
  if (profile.role !== account.role || profile.school?.trim().toLowerCase() !== 'tsra' || !profile.schoolId
      || (account.grade && profile.grade !== account.grade)
      || (account.curriculum && profile.curriculum !== account.curriculum)
      || !profile.onboardingComplete || profile.mustChangePassword
      || prefs?.accountStatus !== 'active'
      || (account.alias === 't1' && !profile.roles?.includes('parent'))) {
    throw new Error(`${account.alias}: backend returned an unexpected login profile`);
  }
  const expectedChildren = children[account.alias];
  if (expectedChildren) {
    const response = await fetch(`${LIVE_URL}/parent/${encodeURIComponent(account.email)}/children`, {
      headers, signal: AbortSignal.timeout(45_000),
    });
    if (!response.ok) throw new Error(`${account.alias}: children HTTP ${response.status}`);
    const linked = await response.json();
    if (!Array.isArray(linked) || linked.length !== expectedChildren.length
        || expectedChildren.some((alias) => !linked.some((child) => child.email === email(alias)))) {
      throw new Error(`${account.alias}: backend returned unexpected child links`);
    }
  }
  console.log(`Verified ${account.email} (${account.role})`);
}

async function main(mode) {
  if (!['check', 'apply', 'verify'].includes(mode)) fail('Usage: node scripts/seed-tsra-demo.js <check|apply|verify>');
  await query(PROJECT_REF, seedSql('check'));
  console.log('TSRA school, admin, and homeroom preflight passed.');
  if (mode === 'check') return;

  const password = process.env.TSRA_DEMO_PASSWORD;
  if (!process.env.FIREBASE_API_KEY || !password) {
    fail('Set FIREBASE_API_KEY and TSRA_DEMO_PASSWORD.');
  }
  const credentials = {};
  for (const account of accounts) {
    let credential = await firebase('signInWithPassword', account, password);
    if (mode === 'apply' && ['EMAIL_NOT_FOUND', 'INVALID_LOGIN_CREDENTIALS'].includes(credential.error?.message)) {
      const created = await firebase('signUp', account, password);
      credential = created.localId ? await firebase('signInWithPassword', account, password) : created;
    }
    if (!credential.localId || !credential.idToken) {
      throw new Error(`${account.alias}: Firebase sign-in or provisioning failed (${credential.error?.message || 'no credential returned'})`);
    }
    credentials[account.alias] = credential;
  }
  const identities = Object.fromEntries(accounts.map(({ alias }) => [alias, credentials[alias].localId]));
  if (mode === 'apply') await query(PROJECT_REF, seedSql('apply', identities));
  await query(PROJECT_REF, seedSql('verify', identities));
  await Promise.all(accounts.map((account) => verifyLogin(account, credentials[account.alias])));
}

if (require.main === module) main(process.argv[2]).catch((error) => fail(error.message));
module.exports = { seedSql };
