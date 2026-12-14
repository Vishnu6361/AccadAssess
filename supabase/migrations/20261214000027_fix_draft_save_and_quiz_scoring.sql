-- ==============================================================================
-- Migration: 20261214000027_fix_draft_save_and_quiz_scoring.sql
-- Description:
--   1. Make save_draft_assessment_atomic preserve existing assessment_types,
--      questions, quiz_questions, instruction_files, and metadata on partial
--      draft updates instead of overwriting them with defaults or failing PGRST202.
--   2. Support clearing instruction document metadata when p_clear_document = true.
--   3. Fix calculate_quiz_score to accept quiz_question_id (and legacy question_id).
-- ==============================================================================

-- 1. Fix calculate_quiz_score to read quiz_question_id (with question_id fallback)
create or replace function public.calculate_quiz_score(
  p_assessment_id uuid,
  p_quiz_answers jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_q record;
  v_selected_id text;
  v_total_marks numeric := 0;
  v_earned_score numeric := 0;
  v_correct_count int := 0;
  v_total_questions int := 0;
  v_details jsonb := '[]'::jsonb;
  v_is_correct boolean;
begin
  for v_q in (
    select id, display_order, marks, correct_option_id
    from public.quiz_questions
    where assessment_id = p_assessment_id
    order by display_order asc
  ) loop
    v_total_questions := v_total_questions + 1;
    v_total_marks := v_total_marks + v_q.marks;

    v_selected_id := null;
    if p_quiz_answers is not null and jsonb_array_length(p_quiz_answers) > 0 then
      select elem->>'selected_option_id' into v_selected_id
      from jsonb_array_elements(p_quiz_answers) as elem
      where coalesce(
        nullif(elem->>'quiz_question_id', ''),
        nullif(elem->>'question_id', '')
      )::uuid = v_q.id
      limit 1;
    end if;

    v_is_correct := (v_selected_id is not null and v_selected_id = v_q.correct_option_id);
    if v_is_correct then
      v_earned_score := v_earned_score + v_q.marks;
      v_correct_count := v_correct_count + 1;
    end if;

    v_details := v_details || jsonb_build_object(
      'question_id', v_q.id,
      'display_order', v_q.display_order,
      'selected_option_id', v_selected_id,
      'correct_option_id', v_q.correct_option_id,
      'is_correct', v_is_correct,
      'marks', v_q.marks,
      'awarded_marks', case when v_is_correct then v_q.marks else 0 end
    );
  end loop;

  return jsonb_build_object(
    'quiz_score', v_earned_score,
    'quiz_total_marks', v_total_marks,
    'correct_count', v_correct_count,
    'total_questions', v_total_questions,
    'percentage', case when v_total_marks > 0 then round((v_earned_score / v_total_marks) * 100, 2) else 0 end,
    'details', v_details
  );
end;
$$;

grant execute on function public.calculate_quiz_score(uuid, jsonb) to authenticated, service_role;

-- 2. Fix save_draft_assessment_atomic to safely support partial draft updates
drop function if exists public.save_draft_assessment_atomic(uuid, uuid, text, text, timestamptz, boolean, timestamptz, text, numeric, text, text, bigint, text, uuid, jsonb, jsonb, text, text[], jsonb, jsonb);

create or replace function public.save_draft_assessment_atomic(
  p_assessment_id uuid default null,
  p_class_subject_id uuid default null,
  p_title text default null,
  p_instructions text default null,
  p_deadline_at timestamptz default null,
  p_allow_late boolean default null,
  p_extension_deadline_at timestamptz default null,
  p_late_penalty_mode text default null,
  p_late_penalty_marks numeric default null,
  p_document_storage_key text default null,
  p_document_filename text default null,
  p_document_size_bytes bigint default null,
  p_document_mime_type text default null,
  p_caller_id uuid default null,
  p_questions jsonb default null,
  p_rubric jsonb default null,
  p_idempotency_key text default null,
  p_assessment_types text[] default null,
  p_quiz_questions jsonb default null,
  p_instruction_files jsonb default null,
  p_max_files int default null,
  p_max_marks numeric default null,
  p_clear_document boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_auth_uid uuid := auth.uid();
  v_caller_id uuid;
  v_assessment_id uuid;
  v_existing_ass record;
  v_existing_idempotent_id uuid;
  v_class_subject_id uuid;
  v_is_hod boolean;
  v_is_assigned_teacher boolean;
  v_rv_id uuid;
  v_q_elem jsonb;
  v_q_id uuid;
  v_q_ids uuid[] := array[]::uuid[];
  v_qq_elem jsonb;
  v_qq_id uuid;
  v_qq_ids uuid[] := array[]::uuid[];
  v_c_elem jsonb;
  v_c_id uuid;
  v_c_ids uuid[] := array[]::uuid[];
  v_types text[];
  v_max_marks numeric := 50;
  v_now timestamptz := now();
begin
  -- Step 1: Caller Verification
  if v_auth_uid is not null then
    v_caller_id := v_auth_uid;
    if p_caller_id is not null and p_caller_id <> v_auth_uid then
      raise exception 'Caller identity mismatch: cannot execute on behalf of another user'
        using errcode = '42501';
    end if;
  else
    v_caller_id := p_caller_id;
  end if;

  if v_caller_id is null then
    raise exception 'Unauthenticated execution rejected' using errcode = '42501';
  end if;

  -- Step 1.1: Idempotency Fast-Path Check for New Creations
  if p_assessment_id is null and p_idempotency_key is not null then
    select id, assessment_types, max_marks
    into v_existing_ass
    from public.assessments
    where created_by = v_caller_id
      and idempotency_key = p_idempotency_key
    limit 1;

    if v_existing_ass.id is not null then
      return jsonb_build_object(
        'assessment_id', v_existing_ass.id,
        'status', 'draft',
        'max_marks', coalesce(v_existing_ass.max_marks, 50),
        'assessment_types', coalesce(v_existing_ass.assessment_types, array['file_based']::text[]),
        'idempotent_replay', true
      );
    end if;
  end if;

  -- Step 2: Assessment Lock & Authorization Check
  if p_assessment_id is not null then
    select id, class_subject_id, status, created_by, assessment_types, max_marks
    into v_existing_ass
    from public.assessments
    where id = p_assessment_id
    for update;

    if not found then
      raise exception 'Assessment % not found', p_assessment_id using errcode = 'P0002';
    end if;

    if v_existing_ass.status <> 'draft' then
      raise exception 'Cannot modify assessment %: status is % (only draft assessments may be edited)',
        p_assessment_id, v_existing_ass.status using errcode = '42501';
    end if;

    v_assessment_id := v_existing_ass.id;
    v_class_subject_id := v_existing_ass.class_subject_id;

    -- Preserve existing assessment_types when omitted on partial draft updates
    if p_assessment_types is not null and array_length(p_assessment_types, 1) >= 1 then
      v_types := p_assessment_types;
    else
      v_types := coalesce(v_existing_ass.assessment_types, array['file_based']::text[]);
    end if;
  else
    if p_class_subject_id is null or p_title is null or p_instructions is null or p_deadline_at is null then
      raise exception 'Creating a draft assessment requires class_subject_id, title, instructions, and deadline_at'
        using errcode = '22023';
    end if;

    v_assessment_id := gen_random_uuid();
    v_class_subject_id := p_class_subject_id;
    v_types := case
      when p_assessment_types is not null and array_length(p_assessment_types, 1) >= 1 then p_assessment_types
      else array['file_based']::text[]
    end;
  end if;

  -- Verify caller has HOD role or is assigned teacher for the class subject
  select exists (
    select 1 from public.user_roles ur
    where ur.user_id = v_caller_id
      and ur.role = 'hod'
      and ur.active = true
  ) into v_is_hod;

  if not v_is_hod then
    select exists (
      select 1 from public.class_subjects cs
      where cs.id = v_class_subject_id
        and cs.subject_teacher_id = v_caller_id
        and cs.active = true
    ) into v_is_assigned_teacher;

    if not v_is_assigned_teacher then
      raise exception 'User % is not authorized to author assessments for class subject %',
        v_caller_id, v_class_subject_id using errcode = '42501';
    end if;
  end if;

  -- Step 3: Insert or Update Assessment (Draft only)
  if p_assessment_id is not null then
    v_max_marks := coalesce(p_max_marks, v_existing_ass.max_marks, 50);
    update public.assessments
    set title = coalesce(p_title, title),
        instructions = coalesce(p_instructions, instructions),
        deadline_at = coalesce(p_deadline_at, deadline_at),
        allow_late = coalesce(p_allow_late, allow_late),
        extension_deadline_at = case
          when p_allow_late = false then null
          when p_extension_deadline_at is not null then p_extension_deadline_at
          else extension_deadline_at
        end,
        late_penalty_mode = coalesce(p_late_penalty_mode, late_penalty_mode),
        late_penalty_marks = coalesce(p_late_penalty_marks, late_penalty_marks),
        max_files = coalesce(p_max_files, max_files),
        document_storage_key = case
          when p_clear_document then null
          else coalesce(p_document_storage_key, document_storage_key)
        end,
        document_filename = case
          when p_clear_document then null
          else coalesce(p_document_filename, document_filename)
        end,
        document_size_bytes = case
          when p_clear_document then null
          else coalesce(p_document_size_bytes, document_size_bytes)
        end,
        document_mime_type = case
          when p_clear_document then null
          else coalesce(p_document_mime_type, document_mime_type)
        end,
        instruction_files = case
          when p_clear_document then '[]'::jsonb
          else coalesce(p_instruction_files, instruction_files)
        end,
        assessment_types = v_types,
        max_marks = coalesce(p_max_marks, max_marks, 50),
        idempotency_key = coalesce(p_idempotency_key, idempotency_key),
        updated_at = v_now
    where id = v_assessment_id;
  else
    insert into public.assessments (
      id, class_subject_id, title, instructions, deadline_at,
      status, created_by, version, max_marks, max_files,
      allow_late, extension_deadline_at, late_penalty_mode, late_penalty_marks,
      document_storage_key, document_filename, document_size_bytes, document_mime_type,
      instruction_files, assessment_types, idempotency_key,
      created_at, updated_at
    ) values (
      v_assessment_id, v_class_subject_id, p_title, p_instructions, p_deadline_at,
      'draft', v_caller_id, 1, coalesce(p_max_marks, 50), coalesce(p_max_files, 1),
      coalesce(p_allow_late, false), p_extension_deadline_at, coalesce(p_late_penalty_mode, 'none'), coalesce(p_late_penalty_marks, 0),
      p_document_storage_key, p_document_filename, p_document_size_bytes, p_document_mime_type,
      coalesce(p_instruction_files, '[]'::jsonb), v_types, p_idempotency_key,
      v_now, v_now
    );
  end if;

  -- Step 4: Reconcile Manual Questions (only when p_questions is explicitly provided)
  if p_questions is not null then
    for v_q_elem in select * from jsonb_array_elements(p_questions) loop
      v_q_id := nullif(v_q_elem->>'id', '')::uuid;

      if v_q_id is not null then
        if exists (select 1 from public.questions where id = v_q_id and assessment_id = v_assessment_id) then
          update public.questions
          set prompt = v_q_elem->>'prompt',
              display_order = (v_q_elem->>'display_order')::int,
              max_marks = coalesce((v_q_elem->>'max_marks')::numeric, 50)
          where id = v_q_id;
          v_q_ids := array_append(v_q_ids, v_q_id);
        else
          insert into public.questions (id, assessment_id, prompt, display_order, max_marks, created_at)
          values (
            v_q_id,
            v_assessment_id,
            v_q_elem->>'prompt',
            (v_q_elem->>'display_order')::int,
            coalesce((v_q_elem->>'max_marks')::numeric, 50),
            v_now
          );
          v_q_ids := array_append(v_q_ids, v_q_id);
        end if;
      else
        insert into public.questions (assessment_id, prompt, display_order, max_marks, created_at)
        values (
          v_assessment_id,
          v_q_elem->>'prompt',
          (v_q_elem->>'display_order')::int,
          coalesce((v_q_elem->>'max_marks')::numeric, 50),
          v_now
        )
        returning id into v_q_id;
        v_q_ids := array_append(v_q_ids, v_q_id);
      end if;
    end loop;

    if array_length(v_q_ids, 1) > 0 then
      delete from public.questions
      where assessment_id = v_assessment_id
        and not (id = any(v_q_ids));
    else
      delete from public.questions
      where assessment_id = v_assessment_id;
    end if;
  end if;

  -- Step 5: Reconcile Quiz Questions (only when p_quiz_questions is explicitly provided)
  if p_quiz_questions is not null then
    for v_qq_elem in select * from jsonb_array_elements(p_quiz_questions) loop
      v_qq_id := nullif(v_qq_elem->>'id', '')::uuid;

      if v_qq_id is not null then
        if exists (select 1 from public.quiz_questions where id = v_qq_id and assessment_id = v_assessment_id) then
          update public.quiz_questions
          set question_text = v_qq_elem->>'question_text',
              display_order = (v_qq_elem->>'display_order')::int,
              marks = coalesce((v_qq_elem->>'marks')::numeric, 1),
              options = (v_qq_elem->'options'),
              correct_option_id = v_qq_elem->>'correct_option_id',
              updated_at = v_now
          where id = v_qq_id;
          v_qq_ids := array_append(v_qq_ids, v_qq_id);
        else
          insert into public.quiz_questions (
            id, assessment_id, display_order, question_text, marks, options, correct_option_id, created_at, updated_at
          ) values (
            v_qq_id,
            v_assessment_id,
            (v_qq_elem->>'display_order')::int,
            v_qq_elem->>'question_text',
            coalesce((v_qq_elem->>'marks')::numeric, 1),
            v_qq_elem->'options',
            v_qq_elem->>'correct_option_id',
            v_now,
            v_now
          );
          v_qq_ids := array_append(v_qq_ids, v_qq_id);
        end if;
      else
        insert into public.quiz_questions (
          assessment_id, display_order, question_text, marks, options, correct_option_id, created_at, updated_at
        ) values (
          v_assessment_id,
          (v_qq_elem->>'display_order')::int,
          v_qq_elem->>'question_text',
          coalesce((v_qq_elem->>'marks')::numeric, 1),
          v_qq_elem->'options',
          v_qq_elem->>'correct_option_id',
          v_now,
          v_now
        ) returning id into v_qq_id;
        v_qq_ids := array_append(v_qq_ids, v_qq_id);
      end if;
    end loop;

    if array_length(v_qq_ids, 1) > 0 then
      delete from public.quiz_questions
      where assessment_id = v_assessment_id
        and not (id = any(v_qq_ids));
    else
      delete from public.quiz_questions
      where assessment_id = v_assessment_id;
    end if;
  end if;

  -- Step 6: Reconcile Assignment-Level Rubric (only when p_rubric is explicitly provided)
  if p_rubric is not null then
    select id into v_rv_id
    from public.rubric_versions
    where assessment_id = v_assessment_id;

    if v_rv_id is null then
      insert into public.rubric_versions (
        assessment_id, version, title, created_by, created_at
      ) values (
        v_assessment_id,
        1,
        coalesce(p_rubric->>'title', 'Assignment Evaluation Rubric'),
        v_caller_id,
        v_now
      ) returning id into v_rv_id;
    else
      update public.rubric_versions
      set title = coalesce(p_rubric->>'title', title)
      where id = v_rv_id;
    end if;

    if p_rubric->'criteria' is not null and jsonb_array_length(p_rubric->'criteria') > 0 then
      select coalesce(
        array_agg(nullif(elem->>'id', '')::uuid) filter (where nullif(elem->>'id', '') is not null),
        array[]::uuid[]
      )
      into v_c_ids
      from jsonb_array_elements(p_rubric->'criteria') as elem;

      delete from public.rubric_criteria
      where rubric_version_id = v_rv_id
        and not (id = any(v_c_ids));

      update public.rubric_criteria
      set display_order = display_order + 10000
      where rubric_version_id = v_rv_id;

      v_c_ids := array[]::uuid[];

      for v_c_elem in select * from jsonb_array_elements(p_rubric->'criteria') loop
        v_c_id := nullif(v_c_elem->>'id', '')::uuid;

        if v_c_id is not null then
          if exists (select 1 from public.rubric_criteria where id = v_c_id and rubric_version_id = v_rv_id) then
            update public.rubric_criteria
            set title = coalesce(v_c_elem->>'title', v_c_elem->>'criterion_title', title),
                description = coalesce(v_c_elem->>'description', ''),
                max_marks = (v_c_elem->>'max_marks')::numeric,
                display_order = (v_c_elem->>'display_order')::int
            where id = v_c_id;
            v_c_ids := array_append(v_c_ids, v_c_id);
          else
            insert into public.rubric_criteria (id, rubric_version_id, title, description, max_marks, display_order)
            values (
              v_c_id,
              v_rv_id,
              coalesce(v_c_elem->>'title', v_c_elem->>'criterion_title', 'Criterion'),
              coalesce(v_c_elem->>'description', ''),
              (v_c_elem->>'max_marks')::numeric,
              (v_c_elem->>'display_order')::int
            );
            v_c_ids := array_append(v_c_ids, v_c_id);
          end if;
        else
          insert into public.rubric_criteria (rubric_version_id, title, description, max_marks, display_order)
          values (
            v_rv_id,
            coalesce(v_c_elem->>'title', v_c_elem->>'criterion_title', 'Criterion'),
            coalesce(v_c_elem->>'description', ''),
            (v_c_elem->>'max_marks')::numeric,
            (v_c_elem->>'display_order')::int
          ) returning id into v_c_id;
          v_c_ids := array_append(v_c_ids, v_c_id);
        end if;
      end loop;

      if array_length(v_c_ids, 1) > 0 then
        delete from public.rubric_criteria
        where rubric_version_id = v_rv_id
          and not (id = any(v_c_ids));
      end if;
    end if;
  end if;

  return jsonb_build_object(
    'assessment_id', v_assessment_id,
    'status', 'draft',
    'max_marks', coalesce(p_max_marks, v_max_marks, 50),
    'assessment_types', v_types
  );
end;
$$;

grant execute on function public.save_draft_assessment_atomic(uuid, uuid, text, text, timestamptz, boolean, timestamptz, text, numeric, text, text, bigint, text, uuid, jsonb, jsonb, text, text[], jsonb, jsonb, int, numeric, boolean) to authenticated, service_role;

-- 3. Fix create_submission_atomic (submission_versions uses uploaded_at and late_status, not created_at)
create or replace function public.create_submission_atomic(
  p_assessment_id uuid,
  p_student_id uuid,
  p_submission_id uuid,
  p_version_id uuid,
  p_storage_path text,
  p_original_name text,
  p_mime_type text,
  p_size_bytes bigint,
  p_sha256 text,
  p_files jsonb,
  p_submitted_at timestamptz,
  p_late_status text,
  p_answers jsonb,
  p_quiz_answers jsonb default '[]'::jsonb,
  p_section_statuses jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_auth_uid uuid := auth.uid();
  v_server_now timestamptz := now();
  v_assessment_status text;
  v_deadline_at timestamptz;
  v_allow_late boolean;
  v_extension_deadline_at timestamptz;
  v_submission_id uuid;
  v_version_number int;
  v_is_resubmission boolean;
  v_active_version_id uuid;
  v_actual_late_status text;
  v_quiz_result jsonb := null;
  v_quiz_score numeric := null;
  v_quiz_total_marks numeric := null;
begin
  if v_auth_uid is not null and v_auth_uid <> p_student_id then
    raise exception 'Caller % cannot submit on behalf of student %', v_auth_uid, p_student_id
      using errcode = '42501';
  end if;

  select status, deadline_at, allow_late, extension_deadline_at
  into v_assessment_status, v_deadline_at, v_allow_late, v_extension_deadline_at
  from public.assessments
  where id = p_assessment_id
  for share;

  if not found then
    raise exception 'Assessment % not found', p_assessment_id using errcode = 'P0002';
  end if;

  if exists (select 1 from public.result_publications where assessment_id = p_assessment_id) then
    raise exception 'Submissions are closed: Results have already been published for this assessment'
      using errcode = 'P0008';
  end if;

  if v_assessment_status <> 'published' then
    raise exception 'Submissions are closed: Assessment is not open for submission'
      using errcode = 'P0009';
  end if;

  select id into v_submission_id
  from public.submissions
  where assessment_id = p_assessment_id
    and student_id = p_student_id
  for update;

  if not found then
    v_is_resubmission := false;
    v_submission_id := coalesce(p_submission_id, gen_random_uuid());

    if v_server_now > v_deadline_at then
      if not v_allow_late then
        raise exception 'Submission rejected: The deadline for this assessment has passed'
          using errcode = 'P0010';
      end if;
      if v_extension_deadline_at is not null and v_server_now > v_extension_deadline_at then
        raise exception 'Submission rejected: The extended deadline for late submissions has passed'
          using errcode = 'P0011';
      end if;
      v_actual_late_status := 'late';
    else
      v_actual_late_status := 'on_time';
    end if;

    insert into public.submissions (
      id, assessment_id, question_id, student_id,
      status, first_submitted_at, updated_at, late_status
    ) values (
      v_submission_id, p_assessment_id, null, p_student_id,
      'uploaded', v_server_now, v_server_now, v_actual_late_status
    );
  else
    v_is_resubmission := true;

    if v_server_now > v_deadline_at then
      raise exception 'Submitted assignments cannot be modified after the original deadline has passed'
        using errcode = 'P0012';
    end if;

    v_actual_late_status := 'on_time';

    update public.submissions
    set updated_at = v_server_now,
        late_status = v_actual_late_status,
        status = 'uploaded'
    where id = v_submission_id;
  end if;

  select coalesce(max(version), 0) + 1
  into v_version_number
  from public.submission_versions
  where submission_id = v_submission_id;

  v_active_version_id := coalesce(p_version_id, gen_random_uuid());

  if p_quiz_answers is not null and jsonb_array_length(p_quiz_answers) > 0 then
    v_quiz_result := public.calculate_quiz_score(p_assessment_id, p_quiz_answers);
    v_quiz_score := (v_quiz_result->>'quiz_score')::numeric;
    v_quiz_total_marks := (v_quiz_result->>'quiz_total_marks')::numeric;
  end if;

  insert into public.submission_versions (
    id, submission_id, version,
    storage_path, original_name, mime_type, size_bytes, sha256,
    files, answers, quiz_answers, quiz_score, quiz_total_marks, section_statuses,
    uploaded_at, late_status
  ) values (
    v_active_version_id,
    v_submission_id,
    v_version_number,
    p_storage_path,
    p_original_name,
    p_mime_type,
    p_size_bytes,
    p_sha256,
    coalesce(p_files, '[]'::jsonb),
    coalesce(p_answers, '[]'::jsonb),
    coalesce(p_quiz_answers, '[]'::jsonb),
    v_quiz_score,
    v_quiz_total_marks,
    coalesce(p_section_statuses, '{}'::jsonb),
    v_server_now,
    v_actual_late_status
  );

  update public.submissions
  set active_version_id = v_active_version_id
  where id = v_submission_id;

  delete from public.student_submission_drafts
  where assessment_id = p_assessment_id and student_id = p_student_id;

  return jsonb_build_object(
    'submission_id', v_submission_id,
    'version_id', v_active_version_id,
    'version_number', v_version_number,
    'late_status', v_actual_late_status,
    'submitted_at', v_server_now,
    'is_resubmission', v_is_resubmission,
    'quiz_score', v_quiz_score,
    'quiz_total_marks', v_quiz_total_marks
  );
end;
$$;

grant execute on function public.create_submission_atomic(uuid, uuid, uuid, uuid, text, text, text, bigint, text, jsonb, timestamptz, text, jsonb, jsonb, jsonb) to authenticated, service_role;
