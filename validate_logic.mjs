// Локальные проверки без Docker: разбор команд и кнопок, ответы модели, подбор ученика по имени,
// фильтр черновика и ворота отправки. Функции из верхней части подставляются в узлы Code сценария n8n,
// нижняя часть повторяет правила PostgreSQL. SQL этим скриптом НЕ выполняется.
// Запуск: node validate_logic.mjs
import { pathToFileURL } from 'node:url';

export function parseMessage(text) {
  const t = String(text || '').trim();
  let m = /^\/start\s+([A-Za-z0-9]{8,32})$/.exec(t);
  if (m) return { kind: 'link', code: m[1] };
  m = /^\/g\s+([A-Za-z0-9-]{2,16})$/.exec(t);
  if (m) return { kind: 'setGroup', group: m[1].toUpperCase() };
  m = /^\/fix\s+(\d{1,12})\s+([\s\S]{1,1500})$/.exec(t);
  if (m) return { kind: 'fix', id: Number(m[1]), text: m[2].trim() };
  return { kind: 'help' };
}

export function parseCallback(data) {
  const d = String(data || '');
  let m = /^consent:([A-Za-z0-9]{8,32})$/.exec(d);
  if (m) return { kind: 'consent', code: m[1] };
  m = /^pick:(\d{1,12}):(\d{1,9})$/.exec(d);
  if (m) return { kind: 'pick', id: Number(m[1]), student: Number(m[2]) };
  m = /^(send|redo|drop):(\d{1,12})$/.exec(d);
  return m ? { kind: m[1], id: Number(m[2]) } : { kind: 'help' };
}

// Только личный чат: в группе родительские и преподавательские команды не принимаются.
export function route(update) {
  const cb = update.callback_query, msg = update.message || cb?.message || {};
  const fromId = (cb?.from || msg.from || {}).id || 0;
  const base = { chatId: msg.chat?.id || 0, fromId, messageId: msg.message_id || 0 };
  if (!base.chatId || base.chatId !== fromId) return { ...base, kind: 'ignore' };
  if (cb) return { ...base, ...parseCallback(cb.data) };
  if (msg.voice) return msg.forward_origin || msg.forward_date ? { ...base, kind: 'help' } : { ...base, kind: 'voice', fileId: msg.voice.file_id };
  return { ...base, ...parseMessage(msg.text) };
}

// Ответ модели о разбиении голосового: только список {name, remark}.
export function splitFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return []; }
  if (!Array.isArray(o?.items)) return [];
  return o.items.map((i) => ({ name: String(i?.name ?? '').trim().slice(0, 40), remark: String(i?.remark ?? '').trim().slice(0, 600) }))
    .filter((i) => /^[А-ЯЁа-яё]{2,}/.test(i.name) && i.remark).slice(0, 6);
}

export function draftFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return ''; }
  const text = String(o?.report ?? '').trim();
  const plan = Array.isArray(o?.plan) ? o.plan.map((p) => String(p).trim()).filter(Boolean).slice(0, 4) : [];
  if (!text || !plan.length) return '';
  return (text + '\n\nПлан до пробника:\n' + plan.map((p) => '• ' + p).join('\n')).slice(0, 1500);
}

// Числа, которых нет ни в заметке, ни в баллах: не запрет, а подсветка преподавателю.
export function newNumbers(draft, remark, scores) {
  const known = new Set([...String(remark).match(/\d+/g) || [], ...(scores || []).map(String)]);
  return [...new Set((String(draft).match(/\d{2,}/g) || []).filter((n) => !known.has(n)))];
}

export function previewMessage(r) {
  if (!r?.ok) return { text: r?.msg || 'Не получилось. Повторите.', buttons: [] };
  const problems = [...(r.problems || [])];
  if (!r.parent_ready) problems.push('родитель ещё не дал согласие');
  const odd = newNumbers(r.draft, r.remark, r.scores);
  const lines = [`Превью отчёта ${r.id}: ${r.student}`, '', r.draft || '(пусто)', ''];
  if (odd.length) lines.push(`Проверьте числа, их нет в заметке и баллах: ${odd.join(', ')}`);
  if (problems.length) lines.push('Мешает отправке: ' + problems.join('; '));
  lines.push(`Своя редакция: /fix ${r.id} новый текст`);
  const row = problems.length ? [] : [{ text: 'Отправить родителю', callback_data: `send:${r.id}` }];
  row.push({ text: 'Переписать', callback_data: `redo:${r.id}` });
  return { text: lines.join('\n'), buttons: [row, [{ text: 'Отменить', callback_data: `drop:${r.id}` }]] };
}

export function pickMessage(r) {
  if (!r?.ok) return { text: r?.msg || 'Не получилось. Повторите.', buttons: [] };
  const buttons = (r.candidates || []).map((c) => [{ text: c.label, callback_data: `pick:${r.id}:${c.id}` }]);
  buttons.push([{ text: 'Не отправлять', callback_data: `drop:${r.id}` }]);
  return { text: `О ком это? Услышал «${r.heard}»:\n${r.remark}`, buttons };
}

// ---------- зеркало SQL (только для проверки правил) ----------
const norm = (t) => String(t ?? '').toLowerCase().replace(/ё/g, 'е');
export function nameRx(name) {
  let n = norm(name);
  if (/[аяйь]$/.test(n)) n = n.slice(0, -1);
  return new RegExp(`(?<![а-яa-z0-9])${n}(а|я|и|ы|е|у|ю|ь|й|ей|ой|ем|ом)?(?![а-яa-z0-9])`);
}
export function matchStudents(students, heard) {
  const first = norm(heard).trim().split(' ')[0];
  return students.filter((s) => [s.first, ...(s.aliases || [])].some((a) => nameRx(a).exec(first)?.index === 0)).map((s) => s.id);
}
export function reportStatus(students, heard, transcript) {
  const ids = matchStudents(students, heard);
  return ids.length === 1 && nameRx(heard.split(' ')[0]).test(norm(transcript)) ? 'NEED_DRAFT' : 'NEED_STUDENT';
}
const HARSH = /(?<![а-яa-z])(лентя|ленит|ленив|лень|туп(ой|ая|ит|о)(?![а-я])|бестолк|безнадеж|бездар|совсем не(?![а-я])|не учит)/;
export function draftProblems(draft, student, students) {
  const v = norm(draft), out = [];
  if (v.trim().length < 40) out.push('empty');
  if (HARSH.test(v)) out.push('harsh');
  if (students.some((o) => o.id !== student.id && (norm(o.first) !== norm(student.first)
    ? nameRx(o.first).test(v)
    : o.last !== student.last && new RegExp(nameRx(o.first).source + ' ' + norm(o.last) + '\\.').test(v)))) out.push('otherName');
  return out;
}
export function canApprove({ status, isOwner, problems, parentChat, consent }) {
  return status === 'PREVIEW' && isOwner && problems.length === 0 && Boolean(parentChat) && Boolean(consent);
}

// ---------- проверки ----------
function run() {
  let n = 0, bad = 0;
  const eq = (name, got, want) => { n++; if (JSON.stringify(got) !== JSON.stringify(want)) { bad++; console.log('FAIL', name, JSON.stringify(got), '≠', JSON.stringify(want)); } };
  const g = [{ id: 1, first: 'Саша', last: 'П' }, { id: 2, first: 'Маша', last: 'С' }, { id: 3, first: 'Саша', last: 'К' }, { id: 4, first: 'Артём', last: 'Д', aliases: ['Тёма'] }];
  const upd = (o) => ({ message: { chat: { id: 5 }, from: { id: 5 }, message_id: 9, ...o } });

  eq('start с кодом', parseMessage('/start DEMOcodeSashaP01'), { kind: 'link', code: 'DEMOcodeSashaP01' });
  eq('start без кода', parseMessage('/start').kind, 'help');
  eq('группа', parseMessage('/g math-16'), { kind: 'setGroup', group: 'MATH-16' });
  eq('правка', parseMessage('/fix 7 Новый текст\nвторая строка'), { kind: 'fix', id: 7, text: 'Новый текст\nвторая строка' });
  eq('правка без текста', parseMessage('/fix 7').kind, 'help');
  eq('кнопка отправки', parseCallback('send:12'), { kind: 'send', id: 12 });
  eq('кнопка выбора', parseCallback('pick:12:3'), { kind: 'pick', id: 12, student: 3 });
  eq('согласие', parseCallback('consent:DEMOcodeMashaS02').kind, 'consent');
  eq('мусор в кнопке', parseCallback('send:1;drop').kind, 'help');
  eq('голос в личке', route(upd({ voice: { file_id: 'f' } })).kind, 'voice');
  eq('пересланный голос', route(upd({ voice: { file_id: 'f' }, forward_date: 1 })).kind, 'help');
  eq('группа Telegram', route({ message: { chat: { id: -100 }, from: { id: 5 }, text: '/g MATH-16' } }).kind, 'ignore');
  eq('кнопка чужого в чате', route({ callback_query: { data: 'send:1', from: { id: 6 }, message: { chat: { id: 5 } } } }).kind, 'ignore');

  eq('разбиение', splitFromModel('{"items":[{"name":"Саша","remark":"решает задачи"}]}').length, 1);
  eq('разбиение: не JSON', splitFromModel('нет'), []);
  eq('разбиение: без заметки', splitFromModel('{"items":[{"name":"Саша","remark":""}]}'), []);
  eq('разбиение: не имя', splitFromModel('{"items":[{"name":"?","remark":"x"}]}'), []);
  eq('черновик', draftFromModel('{"report":"Хорошо работал.","plan":["формулы"]}').includes('• формулы'), true);
  eq('черновик без плана', draftFromModel('{"report":"Хорошо."}'), '');

  eq('два Саши', matchStudents(g, 'Саша'), [1, 3]);
  eq('склонение', matchStudents(g, 'Маше'), [2]);
  eq('прозвище и ё', matchStudents(g, 'Тема'), [4]);
  eq('незнакомое имя', matchStudents(g, 'Петя'), []);
  eq('машина не Маша', matchStudents(g, 'Машина'), []);
  eq('тёзки: кнопка', reportStatus(g, 'Саша', 'Саша молодец'), 'NEED_STUDENT');
  eq('фамилии от модели не верим', reportStatus(g, 'Саша К', 'Саша молодец'), 'NEED_STUDENT');
  eq('один кандидат', reportStatus(g, 'Маша', 'у Маши теория хорошо'), 'NEED_DRAFT');
  eq('имени нет в расшифровке', reportStatus(g, 'Маша', 'она молодец'), 'NEED_STUDENT');

  const ok = 'Саша разобрал задачи по алгебре, впереди формулы. План: карточки.';
  eq('спокойный черновик', draftProblems(ok, g[0], g), []);
  eq('резкое', draftProblems(ok + ' Совсем ленится.', g[0], g), ['harsh']);
  eq('не учит', draftProblems(ok + ' Формулы не учит.', g[0], g), ['harsh']);
  eq('совсем немного: можно', draftProblems(ok + ' Осталось совсем немного.', g[0], g), []);
  eq('чужое имя', draftProblems(ok + ' У Маши лучше.', g[0], g), ['otherName']);
  eq('тёзка с фамилией', draftProblems(ok + ' Не как Саша К.', g[0], g), ['otherName']);
  eq('пустой', draftProblems('', g[0], g), ['empty']);

  const base = { status: 'PREVIEW', isOwner: true, problems: [], parentChat: 1, consent: true };
  eq('отправка', canApprove(base), true);
  eq('без согласия', canApprove({ ...base, consent: false }), false);
  eq('повторная отправка', canApprove({ ...base, status: 'SENT' }), false);
  eq('чужой преподаватель', canApprove({ ...base, isOwner: false }), false);

  eq('выдуманные числа', newNumbers('Балл 74, цель 90', 'пробник', [61, 74]), ['90']);
  const r = { ok: true, id: 5, student: 'Саша К.', draft: ok, remark: '', scores: [], problems: [], parent_ready: true };
  eq('превью с отправкой', previewMessage(r).buttons[0][0].callback_data, 'send:5');
  eq('превью с проблемой без отправки', previewMessage({ ...r, problems: ['x'] }).buttons[0][0].callback_data, 'redo:5');
  eq('превью без согласия без отправки', previewMessage({ ...r, parent_ready: false }).buttons[0][0].callback_data, 'redo:5');
  eq('кнопки тёзок', pickMessage({ ok: true, id: 5, heard: 'Саша', remark: 'x', candidates: [{ id: 1, label: 'Саша П.' }, { id: 3, label: 'Саша К.' }] }).buttons.length, 3);

  console.log(bad ? `ОШИБОК: ${bad} из ${n}` : `OK ${n}/${n}`);
  if (bad) process.exit(1);
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) run();
