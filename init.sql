-- Эп. 67: обратная связь родителям из голосового преподавателя после урока.
-- Все группы, ученики, баллы и коды приглашений ниже выдуманы (пример).
-- Правила, от которых зависит приватность, проверяет база: кто может решать, кому уходит отчёт,
-- нет ли в нём чужого имени и резких слов, дал ли родитель согласие.

CREATE TABLE groups (
  code         text PRIMARY KEY CHECK (code ~ '^[A-Z0-9-]{2,16}$'),
  title        text NOT NULL,
  teacher_chat bigint NOT NULL,            -- личный чат преподавателя этой группы
  dow          int NOT NULL CHECK (dow BETWEEN 1 AND 7),  -- 1 = понедельник
  starts       time NOT NULL
);

CREATE TABLE students (
  id           serial PRIMARY KEY,
  group_code   text NOT NULL REFERENCES groups(code),
  first_name   text NOT NULL,
  last_initial text NOT NULL,
  aliases      text[] NOT NULL DEFAULT '{}',   -- как ещё преподаватель называет: {'Саня'}
  invite_code  text NOT NULL UNIQUE CHECK (invite_code ~ '^[A-Za-z0-9]{8,32}$'),
  parent_chat  bigint,
  consent_at   timestamptz
);

CREATE TABLE mock_scores (
  student_id int NOT NULL REFERENCES students(id),
  taken_on   date NOT NULL,
  score      int NOT NULL CHECK (score BETWEEN 0 AND 100),
  PRIMARY KEY (student_id, taken_on)
);

-- Ручной выбор группы (/g КОД), если голосовое наговорено вне расписания. Действует 3 часа.
CREATE TABLE teacher_group (
  chat       bigint PRIMARY KEY,
  group_code text NOT NULL REFERENCES groups(code),
  set_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE notes (
  id           bigserial PRIMARY KEY,
  teacher_chat bigint NOT NULL,
  group_code   text NOT NULL REFERENCES groups(code),
  message_id   bigint NOT NULL,
  transcript   text NOT NULL DEFAULT '',
  created_at   timestamptz NOT NULL DEFAULT now(),
  UNIQUE (teacher_chat, message_id)
);

CREATE TABLE reports (
  id         bigserial PRIMARY KEY,
  note_id    bigint NOT NULL REFERENCES notes(id),
  name_heard text NOT NULL,
  remark     text NOT NULL,                -- заметка преподавателя как есть: родителю не отправляется
  student_id int REFERENCES students(id),
  status     text NOT NULL CHECK (status IN ('NEED_STUDENT', 'NEED_DRAFT', 'PREVIEW', 'SENDING', 'SENT', 'DROPPED')),
  draft      text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  sent_at    timestamptz
);

CREATE TABLE events (
  id         bigserial PRIMARY KEY,
  event      text NOT NULL,
  subject    text NOT NULL DEFAULT '',
  actor      bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION norm_text(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT replace(lower(coalesce(t, '')), 'ё', 'е')
$$;

-- Шаблон имени со склонениями: Саша -> \mсаш(а|и|е|у|ей|ой)?\M
CREATE FUNCTION name_rx(n text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT '\m' || CASE WHEN norm_text(n) ~ '[аяйь]$' THEN left(norm_text(n), -1) ELSE norm_text(n) END
         || '(а|я|и|ы|е|у|ю|ь|й|ей|ой|ем|ом)?\M'
$$;

CREATE FUNCTION student_label(s students) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT s.first_name || ' ' || s.last_initial || '.'
$$;

-- Ученики группы, подходящие под имя. Фамилию, расслышанную моделью, не используем: при тёзках решает кнопка.
CREATE FUNCTION match_students(p_group text, p_name text) RETURNS int[] LANGUAGE sql STABLE AS $$
  SELECT coalesce(array_agg(s.id ORDER BY s.id), '{}')
  FROM students s
  WHERE s.group_code = p_group
    AND EXISTS (SELECT 1 FROM unnest(s.first_name || s.aliases) a
                WHERE norm_text(split_part(btrim(p_name), ' ', 1)) ~ ('^' || name_rx(a)))
$$;

CREATE FUNCTION find_group(p_chat bigint) RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE v text; v_n int;
BEGIN
  SELECT t.group_code INTO v FROM teacher_group t JOIN groups g ON g.code = t.group_code
   WHERE t.chat = p_chat AND g.teacher_chat = p_chat AND t.set_at > now() - interval '3 hours';
  IF v IS NOT NULL THEN RETURN v; END IF;
  SELECT count(*), min(code) INTO v_n, v FROM groups
   WHERE teacher_chat = p_chat AND dow = extract(isodow FROM localtimestamp)
     AND localtimestamp BETWEEN current_date + starts AND current_date + starts + interval '3 hours';
  RETURN CASE WHEN v_n = 1 THEN v END;     -- два подходящих урока: пусть преподаватель выберет сам
END $$;

CREATE FUNCTION set_group(p_chat bigint, p_group text) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  PERFORM 1 FROM groups WHERE code = upper(p_group) AND teacher_chat = p_chat;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'msg', 'Это не ваша группа.'); END IF;
  INSERT INTO teacher_group (chat, group_code) VALUES (p_chat, upper(p_group))
  ON CONFLICT (chat) DO UPDATE SET group_code = excluded.group_code, set_at = now();
  RETURN jsonb_build_object('ok', true, 'msg', 'Группа ' || upper(p_group) || ' выбрана на 3 часа. Присылайте голосовое.');
END $$;

CREATE FUNCTION open_note(p_chat bigint, p_message bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_group text; v_id bigint;
BEGIN
  PERFORM 1 FROM groups WHERE teacher_chat = p_chat;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'msg', 'Голосовые принимаются только от преподавателей центра.'); END IF;
  v_group := find_group(p_chat);
  IF v_group IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'msg', 'Не понял, какой это урок. Отправьте /g КОД_ГРУППЫ и повторите голосовое.');
  END IF;
  INSERT INTO notes (teacher_chat, group_code, message_id) VALUES (p_chat, v_group, p_message)
  ON CONFLICT (teacher_chat, message_id) DO NOTHING RETURNING id INTO v_id;
  IF v_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'msg', 'Это голосовое уже принято.'); END IF;
  RETURN jsonb_build_object('ok', true, 'note_id', v_id, 'group', v_group,
    'names', (SELECT jsonb_agg(DISTINCT first_name) FROM students WHERE group_code = v_group));
END $$;

-- Всё, что нужно для черновика и превью одного отчёта.
CREATE FUNCTION report_json(p_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'id', r.id, 'status', r.status, 'chat', n.teacher_chat, 'group', n.group_code,
    'heard', r.name_heard, 'remark', r.remark, 'draft', r.draft,
    'student', CASE WHEN s.id IS NULL THEN '' ELSE student_label(s) END,
    'first_name', coalesce(s.first_name, ''),
    'parent_ready', s.parent_chat IS NOT NULL AND s.consent_at IS NOT NULL,
    'scores', coalesce((SELECT jsonb_agg(x.score ORDER BY x.taken_on) FROM
                 (SELECT score, taken_on FROM mock_scores WHERE student_id = s.id ORDER BY taken_on DESC LIMIT 4) x), '[]'::jsonb),
    'candidates', CASE WHEN r.status <> 'NEED_STUDENT' THEN '[]'::jsonb ELSE
       (SELECT coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'label', student_label(c)) ORDER BY c.id), '[]'::jsonb)
        FROM students c WHERE c.group_code = n.group_code AND (
          cardinality(match_students(n.group_code, r.name_heard)) = 0 OR c.id = ANY (match_students(n.group_code, r.name_heard)))) END)
  FROM reports r JOIN notes n ON n.id = r.note_id LEFT JOIN students s ON s.id = r.student_id
  WHERE r.id = p_id
$$;

-- Разбор голосового по ученикам. Модель только режет текст; кого это касается, решают база и преподаватель.
CREATE FUNCTION add_reports(p_note bigint, p_transcript text, p_items jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE n notes%ROWTYPE; it jsonb; v_ids int[]; v_sid int; v_status text; v_new bigint; v_out jsonb := '[]'; v_name text; v_remark text;
BEGIN
  SELECT * INTO n FROM notes WHERE id = p_note FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'msg', 'Заметка не найдена.'); END IF;
  UPDATE notes SET transcript = left(coalesce(p_transcript, ''), 2000) WHERE id = p_note;
  FOR it IN SELECT * FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) LIMIT 6 LOOP
    v_name := left(btrim(coalesce(it->>'name', '')), 40);
    v_remark := left(btrim(coalesce(it->>'remark', '')), 600);
    CONTINUE WHEN v_name = '' OR v_remark = '';
    v_ids := match_students(n.group_code, v_name);
    -- один кандидат и имя действительно звучит в расшифровке: можно писать черновик, иначе кнопки
    IF cardinality(v_ids) = 1 AND norm_text(p_transcript) ~ name_rx(split_part(v_name, ' ', 1)) THEN
      v_sid := v_ids[1]; v_status := 'NEED_DRAFT';
    ELSE
      v_sid := NULL; v_status := 'NEED_STUDENT';
    END IF;
    INSERT INTO reports (note_id, name_heard, remark, student_id, status) VALUES (p_note, v_name, v_remark, v_sid, v_status) RETURNING id INTO v_new;
    v_out := v_out || jsonb_build_array(report_json(v_new));
  END LOOP;
  IF jsonb_array_length(v_out) = 0 THEN
    DELETE FROM notes WHERE id = p_note;
    RETURN jsonb_build_object('ok', false, 'msg', 'Не разобрал, о ком речь. Наговорите ещё раз: имя, затем что получилось и что подтянуть.');
  END IF;
  RETURN jsonb_build_object('ok', true, 'reports', v_out);
END $$;

CREATE FUNCTION own_report(p_id bigint, p_chat bigint) RETURNS reports LANGUAGE sql AS $$
  SELECT r.* FROM reports r JOIN notes n ON n.id = r.note_id JOIN groups g ON g.code = n.group_code
  WHERE r.id = p_id AND n.teacher_chat = p_chat AND g.teacher_chat = p_chat FOR UPDATE OF r
$$;

CREATE FUNCTION pick_student(p_id bigint, p_student int, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r reports; v_group text;
BEGIN
  r := own_report(p_id, p_chat);
  IF r.id IS NULL OR r.status <> 'NEED_STUDENT' THEN RETURN jsonb_build_object('ok', false, 'msg', 'Этот выбор уже сделан или отчёт не ваш.'); END IF;
  SELECT group_code INTO v_group FROM notes WHERE id = r.note_id;
  PERFORM 1 FROM students WHERE id = p_student AND group_code = v_group;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'msg', 'Этого ученика нет в группе урока.'); END IF;
  UPDATE reports SET student_id = p_student, status = 'NEED_DRAFT' WHERE id = p_id;
  INSERT INTO events (event, subject, actor) VALUES ('PICK', 'отчёт ' || p_id || ', ученик ' || p_student, p_chat);
  RETURN report_json(p_id);
END $$;

-- Почему отчёт нельзя отправить: пусто, резкие слова, имя другого ученика.
CREATE FUNCTION draft_problems(p_id bigint) RETURNS text[] LANGUAGE plpgsql STABLE AS $$
DECLARE r reports%ROWTYPE; s students%ROWTYPE; o students%ROWTYPE; v text; v_out text[] := '{}';
BEGIN
  SELECT * INTO r FROM reports WHERE id = p_id;
  SELECT * INTO s FROM students WHERE id = r.student_id;
  v := norm_text(r.draft);
  IF length(btrim(v)) < 40 THEN v_out := v_out || 'черновик пустой или слишком короткий'::text; END IF;
  IF v ~ '\m(лентя|ленит|ленив|лень|туп(ой|ая|ит|о)\M|бестолк|безнадеж|бездар|совсем не\M|не учит)' THEN
    v_out := v_out || 'резкая оценка, родителю такое не отправляется'::text;
  END IF;
  FOR o IN SELECT * FROM students WHERE id <> s.id LOOP
    IF (norm_text(o.first_name) <> norm_text(s.first_name) AND o.group_code = s.group_code AND v ~ name_rx(o.first_name))
       OR (norm_text(o.first_name) = norm_text(s.first_name) AND o.last_initial <> s.last_initial
           AND v ~ (name_rx(o.first_name) || ' ' || norm_text(o.last_initial) || '\.')) THEN
      v_out := v_out || 'в тексте имя другого ученика'::text;
      EXIT;
    END IF;
  END LOOP;
  RETURN v_out;
END $$;

CREATE FUNCTION preview_json(p_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT report_json(p_id) || jsonb_build_object('problems', to_jsonb(draft_problems(p_id)))
$$;

CREATE FUNCTION save_draft(p_id bigint, p_text text) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  UPDATE reports SET draft = left(coalesce(p_text, ''), 1500), status = 'PREVIEW' WHERE id = p_id AND status = 'NEED_DRAFT';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'msg', 'Черновик уже не ожидается.'); END IF;
  RETURN preview_json(p_id);
END $$;

CREATE FUNCTION reopen_report(p_id bigint, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r reports;
BEGIN
  r := own_report(p_id, p_chat);
  IF r.id IS NULL OR r.status <> 'PREVIEW' THEN RETURN jsonb_build_object('ok', false, 'msg', 'Переписать можно только отчёт на превью.'); END IF;
  UPDATE reports SET status = 'NEED_DRAFT' WHERE id = p_id;
  RETURN report_json(p_id);
END $$;

CREATE FUNCTION fix_draft(p_id bigint, p_chat bigint, p_text text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r reports;
BEGIN
  r := own_report(p_id, p_chat);
  IF r.id IS NULL OR r.status <> 'PREVIEW' THEN RETURN jsonb_build_object('ok', false, 'msg', 'Править можно только отчёт на превью.'); END IF;
  UPDATE reports SET draft = left(p_text, 1500) WHERE id = p_id;
  INSERT INTO events (event, subject, actor) VALUES ('FIX', 'отчёт ' || p_id, p_chat);
  RETURN preview_json(p_id);
END $$;

-- Отправка только по кнопке преподавателя, только на превью, только родителю с согласием.
CREATE FUNCTION approve_report(p_id bigint, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r reports; s students%ROWTYPE; v_problems text[];
BEGIN
  r := own_report(p_id, p_chat);
  IF r.id IS NULL OR r.status <> 'PREVIEW' THEN RETURN jsonb_build_object('ok', false, 'msg', 'Этот отчёт уже отправлен, отменён или не ваш.'); END IF;
  v_problems := draft_problems(p_id);
  IF cardinality(v_problems) > 0 THEN
    RETURN jsonb_build_object('ok', false, 'msg', 'Не отправлено: ' || array_to_string(v_problems, '; ') || '. Исправьте: /fix ' || p_id || ' новый текст');
  END IF;
  SELECT * INTO s FROM students WHERE id = r.student_id;
  IF s.parent_chat IS NULL OR s.consent_at IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'msg', 'Родитель ещё не подключился и не дал согласие. Отчёт остаётся на превью.');
  END IF;
  UPDATE reports SET status = 'SENDING' WHERE id = p_id;
  INSERT INTO events (event, subject, actor) VALUES ('APPROVE', 'отчёт ' || p_id, p_chat);
  RETURN jsonb_build_object('ok', true, 'id', p_id, 'parent_chat', s.parent_chat, 'text', r.draft);
END $$;

CREATE FUNCTION finish_send(p_id bigint, p_ok boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_chat bigint;
BEGIN
  SELECT n.teacher_chat INTO v_chat FROM reports r JOIN notes n ON n.id = r.note_id WHERE r.id = p_id AND r.status = 'SENDING';
  IF v_chat IS NULL THEN RETURN jsonb_build_object('ok', false, 'msg', 'Отчёт не в отправке.'); END IF;
  UPDATE reports SET status = CASE WHEN p_ok THEN 'SENT' ELSE 'PREVIEW' END, sent_at = CASE WHEN p_ok THEN now() END WHERE id = p_id;
  INSERT INTO events (event, subject, actor) VALUES (CASE WHEN p_ok THEN 'SENT' ELSE 'SEND_FAILED' END, 'отчёт ' || p_id, v_chat);
  RETURN jsonb_build_object('ok', p_ok, 'chat', v_chat, 'msg',
    CASE WHEN p_ok THEN 'Отчёт ' || p_id || ' ушёл родителю.' ELSE 'Telegram не принял отчёт ' || p_id || '. Он остался на превью, повторите.' END);
END $$;

CREATE FUNCTION drop_report(p_id bigint, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r reports;
BEGIN
  r := own_report(p_id, p_chat);
  IF r.id IS NULL OR r.status IN ('SENT', 'SENDING', 'DROPPED') THEN RETURN jsonb_build_object('ok', false, 'msg', 'Отменять нечего.'); END IF;
  UPDATE reports SET status = 'DROPPED' WHERE id = p_id;
  INSERT INTO events (event, subject, actor) VALUES ('DROP', 'отчёт ' || p_id, p_chat);
  RETURN jsonb_build_object('ok', true, 'msg', 'Отчёт ' || p_id || ' отменён, родителю ничего не ушло.');
END $$;

-- Подключение родителя: /start КОД, затем кнопка согласия.
CREATE FUNCTION link_info(p_code text, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE s students%ROWTYPE;
BEGIN
  SELECT * INTO s FROM students WHERE invite_code = p_code;
  IF NOT FOUND OR (s.parent_chat IS NOT NULL AND s.parent_chat <> p_chat) THEN
    RETURN jsonb_build_object('ok', false, 'msg', 'Код не подходит. Попросите новый в учебном центре.');
  END IF;
  RETURN jsonb_build_object('ok', true,
    'msg', 'Отчёты о занятиях: ' || student_label(s) || '. Нажимая «Согласен», вы как законный представитель соглашаетесь получать отчёты в Telegram и на обработку данных ребёнка учебным центром.',
    'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', 'Согласен', 'callback_data', 'consent:' || p_code))));
END $$;

CREATE FUNCTION give_consent(p_code text, p_chat bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE s students%ROWTYPE;
BEGIN
  UPDATE students SET parent_chat = p_chat, consent_at = now()
   WHERE invite_code = p_code AND (parent_chat IS NULL OR parent_chat = p_chat) RETURNING * INTO s;
  IF s.id IS NULL THEN RETURN jsonb_build_object('ok', false, 'msg', 'Код не подходит.'); END IF;
  INSERT INTO events (event, subject, actor) VALUES ('CONSENT', 'ученик ' || s.id, p_chat);
  RETURN jsonb_build_object('ok', true, 'msg', 'Готово. Отчёты будут приходить сюда после проверки преподавателем. Отозвать согласие: напишите в учебный центр.');
END $$;

-- Выдуманные примеры. Замените своими группами, учениками и баллами; teacher_chat = личный номер чата преподавателя.
INSERT INTO groups VALUES ('MATH-16', 'Математика, ЕГЭ (пример)', 111111111, 2, '16:00');
INSERT INTO students (group_code, first_name, last_initial, aliases, invite_code) VALUES
  ('MATH-16', 'Саша', 'П', '{}', 'DEMOcodeSashaP01'),
  ('MATH-16', 'Маша', 'С', '{}', 'DEMOcodeMashaS02'),
  ('MATH-16', 'Саша', 'К', '{}', 'DEMOcodeSashaK03');
INSERT INTO mock_scores VALUES (1, '2026-10-01', 54), (1, '2026-11-01', 61), (2, '2026-11-01', 68), (3, '2026-11-01', 74);
