--
-- PostgreSQL database dump
--

\restrict L65ydawoQvzC2dHlepH0kuCkevCfIiagHY3GfuHmpbEHkQJ7uLqdjTZxXBcpOvu

-- Dumped from database version 17.12
-- Dumped by pg_dump version 17.12 (Ubuntu 17.12-1.pgdg22.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: find_similar_qna_candidates(text, uuid, integer); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.find_similar_qna_candidates(p_query text, p_exclude_id uuid, p_limit integer DEFAULT 20) RETURNS TABLE(id uuid, title text, content text, sim real, textbook_id uuid, problem_number text, unit_type text, unit_number integer, subject_id uuid)
    LANGUAGE sql STABLE
    AS $$
  select q.id,
         q.title,
         q.content,
         similarity(q.title || ' ' || coalesce(q.content, ''), p_query) as sim,
         q.textbook_id,
         q.problem_number,
         q.unit_type,
         q.unit_number,
         q.subject_id
  from public.qna_questions q
  where q.status = 'answered'
    and q.id <> p_exclude_id
  order by (q.title || ' ' || coalesce(q.content, '')) <-> p_query
  limit p_limit;
$$;


--
-- Name: get_my_role(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.get_my_role() RETURNS text
    LANGUAGE sql SECURITY DEFINER
    AS $$
  SELECT role FROM users WHERE id = auth.uid()
$$;


--
-- Name: handle_delete_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_delete_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  DELETE FROM public.users WHERE id = OLD.id;
  RETURN OLD;
END;
$$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    AS $$
BEGIN
  INSERT INTO public.users (id, name, role, phone, is_active, created_at)
  VALUES (
    NEW.id,
    COALESCE(NEW.raw_user_meta_data->>'name', NEW.email),
    COALESCE(NEW.raw_user_meta_data->>'role', 'student'),
    NEW.raw_user_meta_data->>'phone',
    true,
    NOW()
  )
  ON CONFLICT (id) DO UPDATE SET
    name  = COALESCE(EXCLUDED.name,  public.users.name),
    role  = COALESCE(EXCLUDED.role,  public.users.role),
    phone = COALESCE(EXCLUDED.phone, public.users.phone);
  RETURN NEW;
END;
$$;


--
-- Name: i_am_in_class(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.i_am_in_class(p_class_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from public.class_members
    where class_id = p_class_id
      and student_id = auth.uid()
      and is_active = true
  )
$$;


--
-- Name: is_my_child(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_my_child(p_student_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1 from public.parent_links
    where parent_id = auth.uid()
      and student_id = p_student_id
  )
$$;


--
-- Name: monitoring_behavior_stats(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.monitoring_behavior_stats() RETURNS json
    LANGUAGE sql SECURITY DEFINER
    AS $$
  SELECT json_build_object(

    'attendance_daily', (
      SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.day), '[]'::json)
      FROM (
        SELECT session_date::text AS day, count(*)::int AS count
        FROM public.attendance_logs
        WHERE session_date >= current_date - interval '14 days'
        GROUP BY session_date
      ) t
    ),

    'qna_daily', (
      SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.day), '[]'::json)
      FROM (
        SELECT
          d.day::text,
          COALESCE(q.cnt, 0)::int AS questions,
          COALESCE(a.cnt, 0)::int AS answers
        FROM generate_series(current_date - interval '13 days', current_date, '1 day') AS d(day)
        LEFT JOIN (
          SELECT created_at::date AS day, count(*) AS cnt
          FROM public.qna_questions
          WHERE created_at >= current_date - interval '14 days'
          GROUP BY 1
        ) q ON q.day = d.day::date
        LEFT JOIN (
          -- qna_answers는 created_at 대신 answered_at 사용
          SELECT answered_at::date AS day, count(*) AS cnt
          FROM public.qna_answers
          WHERE answered_at >= current_date - interval '14 days'
          GROUP BY 1
        ) a ON a.day = d.day::date
      ) t
    ),

    'assignment_weekly', (
      SELECT COALESCE(json_agg(row_to_json(t) ORDER BY t.week), '[]'::json)
      FROM (
        SELECT
          to_char(date_trunc('week', updated_at), 'MM/DD') AS week,
          round(avg(completion_pct))::int                  AS avg_pct,
          count(*)::int                                    AS entries
        FROM public.assignment_progress
        WHERE updated_at >= current_date - interval '8 weeks'
        GROUP BY date_trunc('week', updated_at)
      ) t
    ),

    'report_kakao', (
      SELECT json_build_object(
        'total', count(*)::int,
        'sent',  count(*) FILTER (WHERE kakao_sent_at IS NOT NULL)::int
      )
      FROM public.reports
      WHERE created_at >= current_date - interval '30 days'
    ),

    -- 공지 열람율: 최근 30일 발행 공지의 대상자 대비 실제 열람 비율 (notice_reads 기반)
    'notices_30d', (
      SELECT json_build_object(
        'total',     count(*)::int,
        'read_rate', CASE WHEN sum(t.audience) > 0
                       THEN round(100.0 * sum(t.reads) / sum(t.audience))::int
                       ELSE NULL END
      )
      FROM (
        SELECT
          n.id,
          COALESCE(nr.reads, 0) AS reads,
          CASE
            WHEN n.class_id IS NULL THEN (SELECT count(*) FROM public.users WHERE role = 'student')
            ELSE (SELECT count(*) FROM public.class_members cm WHERE cm.class_id = n.class_id AND cm.is_active)
          END AS audience
        FROM public.notices n
        LEFT JOIN (
          SELECT notice_id, count(*) AS reads
          FROM public.notice_reads
          GROUP BY notice_id
        ) nr ON nr.notice_id = n.id
        WHERE n.created_at >= current_date - interval '30 days'
      ) t
    ),

    'login_7d', (
      SELECT json_build_object(
        'success', count(*) FILTER (WHERE payload->>'action' = 'login')::int,
        'failed',  count(*) FILTER (WHERE payload->>'action' IN ('login_failed', 'user_repeated_signup'))::int
      )
      FROM auth.audit_log_entries
      WHERE created_at >= now() - interval '7 days'
    )

  );
$$;


--
-- Name: monitoring_connection_count(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.monitoring_connection_count() RETURNS json
    LANGUAGE sql SECURITY DEFINER
    AS $$
  SELECT json_build_object(
    'total',  count(*)::int,
    'active', count(*) FILTER (WHERE state = 'active')::int,
    'idle',   count(*) FILTER (WHERE state = 'idle')::int,
    'waiting',count(*) FILTER (WHERE wait_event_type IS NOT NULL AND state = 'active')::int
  )
  FROM pg_stat_activity
  WHERE datname = current_database()
    AND pid <> pg_backend_pid();
$$;


--
-- Name: monitoring_ping(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.monitoring_ping() RETURNS void
    LANGUAGE sql SECURITY DEFINER
    AS $$ SELECT 1 $$;


--
-- Name: monitoring_slow_queries(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.monitoring_slow_queries() RETURNS TABLE(query text, calls bigint, mean_ms double precision, total_ms double precision, rows_per_call double precision)
    LANGUAGE plpgsql SECURITY DEFINER
    AS $_$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_stat_statements') THEN
    RETURN QUERY
    SELECT
      LEFT(s.query, 200)::text                              AS query,
      s.calls,
      ROUND(s.mean_exec_time::numeric, 1)::float8           AS mean_ms,
      ROUND(s.total_exec_time::numeric, 1)::float8          AS total_ms,
      CASE WHEN s.calls > 0
        THEN ROUND((s.rows::numeric / s.calls), 1)::float8
        ELSE 0
      END                                                   AS rows_per_call
    FROM pg_stat_statements s
    WHERE
      s.calls >= 3

      -- 앱 테이블 화이트리스트: \m = 단어 시작, \M = 단어 끝 (PostgreSQL POSIX 정규식)
      AND s.query ~* '\m(users|attendance_logs|lectures|lecture_class_access|course_materials|assignments|assignment_progress|assignment_categories|tests|test_scores|exam_results|qna_questions|qna_answers|reports|notices|notifications|student_todos|push_messages|class_groups|class_members|textbooks|consultations|parent_links|schedules|extra_schedules|staff_status)\M'

      -- 시스템 / 내부 쿼리 제외
      AND s.query NOT ILIKE 'do $%'
      AND s.query NOT ILIKE 'create %'
      AND s.query NOT ILIKE 'alter %'
      AND s.query NOT ILIKE 'drop %'
      AND s.query NOT ILIKE 'grant %'
      AND s.query NOT ILIKE 'comment on%'
      AND s.query NOT ILIKE '%pg_stat%'
      AND s.query NOT ILIKE '%pg_constraint%'
      AND s.query NOT ILIKE '%pg_namespace%'
      AND s.query NOT ILIKE '%pg_type%'
      AND s.query NOT ILIKE '%pg_class%'
      AND s.query NOT ILIKE '%pg_attribute%'
      AND s.query NOT ILIKE '%pg_proc%'
      AND s.query NOT ILIKE '%pg_index%'
      AND s.query NOT ILIKE '%::regclass%'
      AND s.query NOT ILIKE '%::oid%'
      AND s.query NOT ILIKE '%realtime.%'
      AND s.query NOT ILIKE '%storage.%'
      AND s.query NOT ILIKE '%supabase_%'
      AND s.query NOT ILIKE '%_pgsodium%'
      AND s.query NOT ILIKE '%vault.%'
      AND s.query NOT ILIKE '%WITH RECURSIVE%'
      AND s.query NOT ILIKE '%information_schema%'
      AND s.query NOT ILIKE 'BEGIN%'
      AND s.query NOT ILIKE 'COMMIT%'
      AND s.query NOT ILIKE 'ROLLBACK%'
      AND s.query NOT ILIKE 'SET %'
      AND s.query NOT ILIKE 'SHOW %'
      AND s.query NOT ILIKE '%monitoring%'

    ORDER BY s.mean_exec_time DESC
    LIMIT 10;
  END IF;
END;
$_$;


--
-- Name: my_child_is_in_class(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_child_is_in_class(p_class_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (
    select 1
    from public.parent_links pl
    join public.class_members cm
      on cm.student_id = pl.student_id
    where pl.parent_id = auth.uid()
      and cm.class_id = p_class_id
      and cm.is_active = true
  )
$$;


--
-- Name: rls_auto_enable(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rls_auto_enable() RETURNS event_trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
          RAISE;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;


--
-- Name: ta_has_class_access(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ta_has_class_access(p_class_id uuid) RETURNS boolean
    LANGUAGE sql SECURITY DEFINER
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.ta_class_access
    WHERE ta_id = auth.uid()
    AND (is_all_classes = true OR class_id = p_class_id)
  ) OR get_my_role() IN ('teacher', 'ta_desk')
$$;


--
-- Name: ta_has_student_access(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ta_has_student_access(p_student_id uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  -- is_all_classes = true 이면 모든 학생 접근 허용
  select exists (
    select 1 from public.ta_class_access
    where ta_id = auth.uid() and is_all_classes = true
  )
  -- 또는 학생이 TA 배정 반에 속해 있으면 허용
  or exists (
    select 1
    from public.ta_class_access tca
    join public.class_members cm
      on cm.class_id = tca.class_id
    where tca.ta_id = auth.uid()
      and cm.student_id = p_student_id
      and cm.is_active = true
  )
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: ai_usage_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ai_usage_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    feature text NOT NULL,
    mode text,
    model text NOT NULL,
    prompt_tokens integer DEFAULT 0 NOT NULL,
    thoughts_tokens integer DEFAULT 0 NOT NULL,
    output_tokens integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE ai_usage_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ai_usage_logs IS 'AI 호출별 토큰 사용량 (모니터링 예상 요금 산출용)';


--
-- Name: assignment_categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.assignment_categories (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: assignment_progress; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.assignment_progress (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    assignment_id uuid NOT NULL,
    student_id uuid NOT NULL,
    completion_pct integer DEFAULT 0,
    is_overdue boolean DEFAULT false NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    submit_date date,
    before_enrollment boolean DEFAULT false NOT NULL,
    CONSTRAINT assignment_progress_before_enrollment_pct_check CHECK (((NOT before_enrollment) OR (completion_pct IS NULL))),
    CONSTRAINT assignment_progress_completion_pct_check CHECK (((completion_pct IS NULL) OR ((completion_pct >= 0) AND (completion_pct <= 100))))
);


--
-- Name: TABLE assignment_progress; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.assignment_progress IS '학생별 과제 완료율';


--
-- Name: COLUMN assignment_progress.completion_pct; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.assignment_progress.completion_pct IS '완료 퍼센트 (0~100)';


--
-- Name: COLUMN assignment_progress.updated_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.assignment_progress.updated_by IS '마지막으로 수정한 선생님/TA';


--
-- Name: COLUMN assignment_progress.before_enrollment; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.assignment_progress.before_enrollment IS '이 과제 부여 시점에 학생이 아직 등원(가입)하지 않은 경우 true. 미지참과 구분해 리포트에 "첫 등원 이전"으로 표기하며 평균 계산에서 제외.';


--
-- Name: assignments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.assignments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    title text NOT NULL,
    category text,
    due_date date,
    week_num integer,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    issue_date date
);


--
-- Name: TABLE assignments; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.assignments IS '반별 과제 목록';


--
-- Name: COLUMN assignments.category; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.assignments.category IS '과제 유형 (예: 숙제/복습/예습)';


--
-- Name: COLUMN assignments.week_num; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.assignments.week_num IS '몇 주차 과제인지';


--
-- Name: attendance_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attendance_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    student_id uuid,
    session_date date NOT NULL,
    status text NOT NULL,
    absence_reason text,
    student_name_snapshot text,
    CONSTRAINT attendance_logs_status_check CHECK ((status = ANY (ARRAY['present'::text, 'absent'::text, 'late'::text, 'absent_video'::text])))
);


--
-- Name: TABLE attendance_logs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.attendance_logs IS '수업별 출결 기록';


--
-- Name: COLUMN attendance_logs.status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.attendance_logs.status IS 'present=출석, absent=결석, late=지각';


--
-- Name: COLUMN attendance_logs.absence_reason; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.attendance_logs.absence_reason IS '결석·지각 사유 (선택)';


--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    actor_id uuid,
    actor_name text DEFAULT ''::text NOT NULL,
    actor_role text DEFAULT ''::text NOT NULL,
    action text NOT NULL,
    target_type text DEFAULT ''::text NOT NULL,
    target_id text DEFAULT ''::text NOT NULL,
    target_label text DEFAULT ''::text NOT NULL,
    detail jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: class_groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.class_groups (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    subject text NOT NULL,
    grade text NOT NULL,
    schedule text,
    teacher_id uuid NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    start_time time without time zone,
    end_time time without time zone,
    day_of_week integer[],
    time_slots jsonb
);


--
-- Name: TABLE class_groups; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.class_groups IS '수업 반 정보';


--
-- Name: COLUMN class_groups.schedule; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.class_groups.schedule IS '수업 요일/시간 텍스트 (예: 월수 18:00~20:00)';


--
-- Name: COLUMN class_groups.teacher_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.class_groups.teacher_id IS '담당 선생님';


--
-- Name: COLUMN class_groups.time_slots; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.class_groups.time_slots IS '요일별 수업 시간 [{days:[요일...], start:"HH:MM", end:"HH:MM"}] — NULL이면 기존 단일 시간 사용';


--
-- Name: class_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.class_members (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    student_id uuid NOT NULL,
    enrolled_at timestamp with time zone DEFAULT now() NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    removed_at timestamp with time zone
);


--
-- Name: TABLE class_members; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.class_members IS '반별 수강 학생 목록';


--
-- Name: consultations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.consultations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    phone text NOT NULL,
    content text NOT NULL,
    is_read boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: course_materials; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course_materials (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_name text NOT NULL,
    title text NOT NULL,
    url text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: courses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.courses (
    course_name text NOT NULL,
    subject_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE courses; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.courses IS '강좌(course_name) 메타데이터 — 과목 연결용';


--
-- Name: COLUMN courses.subject_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.courses.subject_id IS 'QnA "강" 선택지를 분반+과목으로 매칭할 때 사용';


--
-- Name: error_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.error_logs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    source text DEFAULT 'server'::text NOT NULL,
    severity text DEFAULT 'error'::text NOT NULL,
    category text DEFAULT 'unknown'::text NOT NULL,
    message text NOT NULL,
    digest text DEFAULT ''::text NOT NULL,
    url text DEFAULT ''::text NOT NULL,
    user_id uuid,
    user_role text DEFAULT ''::text NOT NULL,
    user_agent text DEFAULT ''::text NOT NULL,
    context jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: exam_prep_drafts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_prep_drafts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    report_date date NOT NULL,
    exam_type text DEFAULT 'midterm'::text NOT NULL,
    arrival_time text DEFAULT ''::text NOT NULL,
    departure_time text DEFAULT ''::text NOT NULL,
    study_content text DEFAULT ''::text NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    mock_exams jsonb DEFAULT '[]'::jsonb NOT NULL,
    CONSTRAINT exam_prep_drafts_exam_type_check CHECK ((exam_type = ANY (ARRAY['midterm'::text, 'final'::text])))
);


--
-- Name: TABLE exam_prep_drafts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_prep_drafts IS '내신대비 리포트 실시간 입력 임시저장 (학생+날짜 단위, 정식 저장 전 단계)';


--
-- Name: exam_prep_plan_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_prep_plan_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    content text NOT NULL,
    progress_pct integer DEFAULT 0 NOT NULL,
    "position" integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by uuid
);


--
-- Name: TABLE exam_prep_plan_items; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_prep_plan_items IS '내신대비 학생별 계획 항목 목록 (날짜 무관, 항목마다 개별 이행도)';


--
-- Name: exam_reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_reports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    exam_result_id uuid NOT NULL,
    content_json jsonb NOT NULL,
    image_url text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE exam_reports; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_reports IS '특별시험 분석 레포트 (개발 중) — exam_results 스냅샷 기반, 시험 결과당 1건';


--
-- Name: exam_results; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.exam_results (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    exam_name text NOT NULL,
    exam_date date NOT NULL,
    score numeric(5,2),
    grade_cuts jsonb,
    study_suggestion text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    class_id uuid,
    exam_type text DEFAULT 'mock'::text NOT NULL,
    max_score numeric(5,2) DEFAULT 100 NOT NULL,
    created_by uuid,
    rank_in_exam integer,
    total_in_exam integer,
    auto_rank boolean DEFAULT false,
    estimated_grade text,
    estimated_percentile numeric(5,2),
    exam_difficulty text,
    CONSTRAINT exam_results_exam_type_check CHECK ((exam_type = ANY (ARRAY['mock'::text, 'midterm'::text, 'final'::text, 'other'::text])))
);


--
-- Name: TABLE exam_results; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.exam_results IS '수능/모의고사 성적 관리';


--
-- Name: COLUMN exam_results.grade_cuts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.grade_cuts IS '등급별 컷 점수 JSON (예: {"1":96,"2":88})';


--
-- Name: COLUMN exam_results.study_suggestion; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.study_suggestion IS 'AI가 생성한 학습 방향 제안';


--
-- Name: COLUMN exam_results.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.class_id IS '시험을 치른 분반 (통계 그룹핑용)';


--
-- Name: COLUMN exam_results.exam_type; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.exam_type IS 'mock=모의고사, midterm=중간고사, final=기말고사, other=기타';


--
-- Name: COLUMN exam_results.max_score; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.max_score IS '시험 만점 기준 (기본 100)';


--
-- Name: COLUMN exam_results.created_by; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.created_by IS '결과를 등록한 선생님/TA';


--
-- Name: COLUMN exam_results.estimated_grade; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.estimated_grade IS '정규분포 근사 기반 추정 등급 (예: "3등급") — 학원 등급컷(grade_cuts)과 별개, 고지 필수';


--
-- Name: COLUMN exam_results.estimated_percentile; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.estimated_percentile IS '추정 백분위(상위 %) — z-score를 표준정규분포 CDF에 대입해 산출';


--
-- Name: COLUMN exam_results.exam_difficulty; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.exam_results.exam_difficulty IS '시험 난이도/특이사항 메모 (관리자 입력, 선택) — AI 분석 생성 시 참고용';


--
-- Name: extra_schedules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.extra_schedules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    title text NOT NULL,
    scheduled_date date NOT NULL,
    start_time time without time zone NOT NULL,
    end_time time without time zone NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: kakao_broadcasts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.kakao_broadcasts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    sender_id uuid,
    audience text NOT NULL,
    scope text NOT NULL,
    class_id uuid,
    student_id uuid,
    title text NOT NULL,
    content text NOT NULL,
    sent_count integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT kakao_broadcasts_audience_check CHECK ((audience = ANY (ARRAY['student'::text, 'parent'::text]))),
    CONSTRAINT kakao_broadcasts_scope_check CHECK ((scope = ANY (ARRAY['all'::text, 'class'::text, 'individual'::text])))
);


--
-- Name: TABLE kakao_broadcasts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.kakao_broadcasts IS '조교가 학생/학부모에게 보낸 카카오 발송 이력 (전체/분반/개별)';


--
-- Name: lecture_class_access; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lecture_class_access (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    course_name text NOT NULL,
    class_id uuid
);


--
-- Name: TABLE lecture_class_access; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lecture_class_access IS '강좌별 접근 가능한 분반 목록';


--
-- Name: COLUMN lecture_class_access.course_name; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lecture_class_access.course_name IS '강좌명 (lectures.course_name 과 동일)';


--
-- Name: COLUMN lecture_class_access.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lecture_class_access.class_id IS 'NULL 이면 전체 분반 허용';


--
-- Name: lecture_student_access; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lecture_student_access (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    lecture_id uuid NOT NULL,
    student_id uuid NOT NULL,
    mode text NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    CONSTRAINT lecture_student_access_mode_check CHECK ((mode = ANY (ARRAY['grant'::text, 'block'::text])))
);


--
-- Name: TABLE lecture_student_access; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lecture_student_access IS '강의(영상) 단위 학생 예외 — grant(개별 지급) / block(차감·차단)';


--
-- Name: COLUMN lecture_student_access.mode; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lecture_student_access.mode IS 'grant=분반 무관 허용, block=분반 지급이어도 차단';


--
-- Name: lectures; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.lectures (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid,
    title text NOT NULL,
    youtube_video_id text,
    youtube_playlist_id text,
    order_num integer DEFAULT 0 NOT NULL,
    synced_at timestamp with time zone,
    course_name text,
    material_url text,
    lecture_date date
);


--
-- Name: TABLE lectures; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.lectures IS '반별 수업 영상 목록 (YouTube 연동)';


--
-- Name: COLUMN lectures.youtube_video_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lectures.youtube_video_id IS 'YouTube 단일 동영상 ID';


--
-- Name: COLUMN lectures.youtube_playlist_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lectures.youtube_playlist_id IS 'YouTube 재생목록 ID';


--
-- Name: COLUMN lectures.order_num; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lectures.order_num IS '재생목록 내 영상 순서';


--
-- Name: COLUMN lectures.material_url; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lectures.material_url IS '강의 자료 링크 (PDF, 드라이브 등)';


--
-- Name: COLUMN lectures.lecture_date; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.lectures.lecture_date IS '이 강의 영상이 해당하는 실제 수업 날짜. 강의 등록 시 그날 결석(차감)으로 표시된 학생을 자동으로 차단하는 데 쓰인다.';


--
-- Name: notice_reads; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notice_reads (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    notice_id uuid NOT NULL,
    student_id uuid NOT NULL,
    read_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE notice_reads; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.notice_reads IS '학생별 공지사항 최초 열람 기록';


--
-- Name: notices; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notices (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid,
    author_id uuid NOT NULL,
    title text NOT NULL,
    content text NOT NULL,
    is_pinned boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    is_public boolean DEFAULT false NOT NULL,
    image_urls text[] DEFAULT '{}'::text[] NOT NULL
);


--
-- Name: TABLE notices; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.notices IS '공지사항';


--
-- Name: COLUMN notices.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.notices.class_id IS 'null이면 전체 공지, 값이 있으면 해당 반 공지';


--
-- Name: COLUMN notices.is_pinned; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.notices.is_pinned IS '상단 고정 여부';


--
-- Name: COLUMN notices.is_public; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.notices.is_public IS '홈페이지 공개 공지 여부 (로그인 없이 열람 가능)';


--
-- Name: COLUMN notices.image_urls; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.notices.image_urls IS '첨부 이미지 URL 배열';


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notifications (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    type text NOT NULL,
    title text NOT NULL,
    body text NOT NULL,
    link text,
    is_read boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: parent_links; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.parent_links (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    parent_id uuid NOT NULL,
    student_id uuid NOT NULL
);


--
-- Name: TABLE parent_links; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.parent_links IS '학부모와 학생 간 연결 관계';


--
-- Name: push_messages; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.push_messages (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    sender_id uuid NOT NULL,
    class_id uuid,
    student_id uuid,
    content text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    is_read boolean DEFAULT false NOT NULL,
    is_system boolean DEFAULT false NOT NULL,
    image_urls text[] DEFAULT '{}'::text[] NOT NULL
);


--
-- Name: TABLE push_messages; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.push_messages IS '푸시 메시지 발송 내역';


--
-- Name: COLUMN push_messages.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.push_messages.class_id IS '반 전체 발송 시 사용 (null이면 개인 발송)';


--
-- Name: COLUMN push_messages.student_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.push_messages.student_id IS '개인 발송 시 사용 (null이면 반 전체 발송)';


--
-- Name: COLUMN push_messages.is_read; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.push_messages.is_read IS '메시지 읽음 여부';


--
-- Name: COLUMN push_messages.is_system; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.push_messages.is_system IS '시스템이 자동 생성한 알림이면 true (예: 답변 등록, 공지 등록). sender_id는 그대로 실제 처리자를 가리키지만, "내 발송함" 조회 시 제외 대상.';


--
-- Name: COLUMN push_messages.image_urls; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.push_messages.image_urls IS '첨부 이미지 URL 배열';


--
-- Name: push_subscriptions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth_key text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: qna_ai_feedback; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.qna_ai_feedback (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    question_id uuid NOT NULL,
    student_id uuid NOT NULL,
    category text NOT NULL,
    detail text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT qna_ai_feedback_category_check CHECK ((category = ANY (ARRAY['wrong_answer'::text, 'unclear_explanation'::text, 'mismatched_problem'::text, 'other'::text])))
);


--
-- Name: TABLE qna_ai_feedback; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.qna_ai_feedback IS '학생이 AI 초안/자동 연결 답변에 남긴 부족한 점 피드백 (추가 답변 요청 시)';


--
-- Name: COLUMN qna_ai_feedback.category; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_ai_feedback.category IS 'wrong_answer=정답을 출력하지 못함, unclear_explanation=풀이과정 설명 부족, mismatched_problem=유사 문항이 실제 문항과 다름, other=직접 답변';


--
-- Name: qna_answers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.qna_answers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    question_id uuid NOT NULL,
    ta_id uuid,
    content text NOT NULL,
    media_urls text[] DEFAULT '{}'::text[] NOT NULL,
    is_ai_draft boolean DEFAULT false NOT NULL,
    answered_at timestamp with time zone DEFAULT now() NOT NULL,
    difficulty smallint,
    student_rating smallint,
    rated_at timestamp with time zone,
    adopted_from_question_id uuid,
    CONSTRAINT qna_answers_difficulty_check CHECK (((difficulty >= 1) AND (difficulty <= 8))),
    CONSTRAINT qna_answers_student_rating_check CHECK (((student_rating >= 1) AND (student_rating <= 5)))
);


--
-- Name: TABLE qna_answers; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.qna_answers IS 'Q&A 답변';


--
-- Name: COLUMN qna_answers.ta_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_answers.ta_id IS 'null이면 AI가 작성한 미확정 초안(is_ai_draft=true) — 조교가 확정/수정하면 그 조교 id로 채워짐';


--
-- Name: COLUMN qna_answers.media_urls; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_answers.media_urls IS '답변 첨부 이미지/영상 URL 배열';


--
-- Name: COLUMN qna_answers.is_ai_draft; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_answers.is_ai_draft IS 'true이면 AI가 초안 작성 (TA가 검토 필요)';


--
-- Name: qna_chalk_videos; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.qna_chalk_videos (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    question_id uuid NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    script jsonb,
    audio_urls text[] DEFAULT '{}'::text[] NOT NULL,
    error text,
    attempts integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT qna_chalk_videos_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'generating'::text, 'ready'::text, 'failed'::text])))
);


--
-- Name: TABLE qna_chalk_videos; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.qna_chalk_videos IS 'QnA 칠판 해설 영상(판서 대본 + 단계별 음성)';


--
-- Name: COLUMN qna_chalk_videos.script; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_chalk_videos.script IS '판서 대본 JSON (lib/chalk/script.ts의 ChalkScript)';


--
-- Name: COLUMN qna_chalk_videos.audio_urls; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_chalk_videos.audio_urls IS '대본 steps와 같은 순서의 단계별 mp3 URL';


--
-- Name: qna_questions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.qna_questions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    class_id uuid,
    content text NOT NULL,
    image_urls text[] DEFAULT '{}'::text[] NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    assigned_ta_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    title text DEFAULT '제목 없음'::text NOT NULL,
    textbook_id uuid,
    problem_number text,
    subject_id uuid,
    additional_requested_at timestamp with time zone,
    reminder_sent_at timestamp with time zone,
    unit_type text,
    unit_number integer,
    course_year integer,
    course_term text,
    CONSTRAINT qna_questions_course_term_check CHECK ((course_term = ANY (ARRAY['1학기'::text, '2학기'::text, '여름방학'::text, '겨울방학'::text]))),
    CONSTRAINT qna_questions_status_check CHECK ((status = ANY (ARRAY['open'::text, 'in_progress'::text, 'answered'::text]))),
    CONSTRAINT qna_questions_unit_number_check CHECK (((unit_number IS NULL) OR (unit_number > 0))),
    CONSTRAINT qna_questions_unit_type_check CHECK ((unit_type = ANY (ARRAY['volume'::text, 'lesson'::text])))
);


--
-- Name: TABLE qna_questions; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.qna_questions IS '학생 Q&A 질문';


--
-- Name: COLUMN qna_questions.image_urls; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.image_urls IS '질문 첨부 이미지 URL 배열';


--
-- Name: COLUMN qna_questions.status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.status IS 'open=미답변, in_progress=답변중, answered=답변완료';


--
-- Name: COLUMN qna_questions.assigned_ta_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.assigned_ta_id IS '담당 TA';


--
-- Name: COLUMN qna_questions.title; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.title IS '질문 제목';


--
-- Name: COLUMN qna_questions.additional_requested_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.additional_requested_at IS '학생이 AI 초안에 만족하지 못해 조교 답변을 요청한 시각 (null이면 요청 안 함)';


--
-- Name: COLUMN qna_questions.reminder_sent_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.reminder_sent_at IS '추가 답변 요청 후 20시간 경과 리마인드를 이미 보냈으면 그 시각 (null이면 미발송) — additional_requested_at이 갱신되면 함께 null로 리셋';


--
-- Name: COLUMN qna_questions.unit_type; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.unit_type IS '교재가 몇 권/몇 강 단위로 나뉘는지 — volume(권) 또는 lesson(강)';


--
-- Name: COLUMN qna_questions.unit_number; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.unit_number IS 'unit_type에 해당하는 번호 (예: 2권이면 2, 5강이면 5)';


--
-- Name: COLUMN qna_questions.course_year; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.course_year IS '질문한 교재가 쓰인 수업 연도 (예: 2027)';


--
-- Name: COLUMN qna_questions.course_term; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.qna_questions.course_term IS '1학기 / 2학기 / 여름방학 / 겨울방학';


--
-- Name: report_drafts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.report_drafts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    session_date date NOT NULL,
    study_content text DEFAULT ''::text NOT NULL,
    homework text DEFAULT ''::text NOT NULL,
    announcement text DEFAULT ''::text NOT NULL,
    per_student_notes jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE report_drafts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.report_drafts IS '학습 리포트 작성 중 임시저장 (리포트 일괄 생성 전 단계)';


--
-- Name: reports; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid,
    student_id uuid,
    report_date date NOT NULL,
    content_json jsonb DEFAULT '{}'::jsonb NOT NULL,
    image_url text,
    kakao_sent_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    class_session_date date,
    report_type text DEFAULT 'learning'::text NOT NULL,
    CONSTRAINT reports_report_type_check CHECK ((report_type = ANY (ARRAY['learning'::text, 'clinic'::text, 'exam_prep'::text])))
);


--
-- Name: TABLE reports; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.reports IS '학생 학습 리포트';


--
-- Name: COLUMN reports.content_json; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.reports.content_json IS '리포트 구조화 데이터 (출결, 점수, 과제 등)';


--
-- Name: COLUMN reports.image_url; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.reports.image_url IS '카카오톡 전송용 리포트 이미지 URL';


--
-- Name: COLUMN reports.kakao_sent_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.reports.kakao_sent_at IS '카카오톡 알림톡 발송 완료 시각';


--
-- Name: schedule_absences; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schedule_absences (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    class_id uuid NOT NULL,
    absence_date date NOT NULL,
    note text,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: TABLE schedule_absences; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.schedule_absences IS '휴강/미출근 기록 (개인 근무 시간 차감용)';


--
-- Name: COLUMN schedule_absences.absence_date; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.schedule_absences.absence_date IS '휴강 날짜';


--
-- Name: schedules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schedules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid,
    title text NOT NULL,
    target_date date NOT NULL,
    type text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT schedules_type_check CHECK ((type = ANY (ARRAY['수능'::text, '모의고사'::text, '중간'::text, '기말'::text, '기타'::text])))
);


--
-- Name: TABLE schedules; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.schedules IS '학사 일정 (시험 일정 등)';


--
-- Name: COLUMN schedules.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.schedules.class_id IS 'null이면 전체 해당, 값이 있으면 특정 반 일정';


--
-- Name: COLUMN schedules.type; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.schedules.type IS '일정 유형: 수능/모의고사/중간/기말/기타';


--
-- Name: staff_status; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.staff_status (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    status text DEFAULT 'offline'::text NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT staff_status_status_check CHECK ((status = ANY (ARRAY['online'::text, 'busy'::text, 'offline'::text])))
);


--
-- Name: TABLE staff_status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.staff_status IS '스태프(선생님/TA) 온라인 상태';


--
-- Name: COLUMN staff_status.status; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.staff_status.status IS 'online=온라인, busy=상담중, offline=오프라인';


--
-- Name: student_contact_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.student_contact_requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    requested_by uuid NOT NULL,
    reason text,
    status text DEFAULT 'pending'::text NOT NULL,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    decided_by uuid,
    decided_at timestamp with time zone,
    expires_at timestamp with time zone,
    CONSTRAINT student_contact_requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'rejected'::text])))
);


--
-- Name: TABLE student_contact_requests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.student_contact_requests IS '학생/학부모 연락처 열람 요청 — 승인 시 7일간만 열람 가능(기간제)';


--
-- Name: COLUMN student_contact_requests.expires_at; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.student_contact_requests.expires_at IS '승인 시각 + 7일. 만료 후에는 재요청 필요';


--
-- Name: student_inquiries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.student_inquiries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    student_name text NOT NULL,
    content text NOT NULL,
    is_read boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: student_todos; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.student_todos (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    student_id uuid NOT NULL,
    content text NOT NULL,
    is_completed boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: subjects; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.subjects (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now()
);


--
-- Name: ta_class_access; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ta_class_access (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    ta_id uuid NOT NULL,
    class_id uuid,
    is_all_classes boolean DEFAULT false NOT NULL,
    days smallint[]
);


--
-- Name: TABLE ta_class_access; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.ta_class_access IS 'TA의 반 접근 권한';


--
-- Name: COLUMN ta_class_access.class_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ta_class_access.class_id IS 'null + is_all_classes=true 이면 전체 반 접근';


--
-- Name: COLUMN ta_class_access.is_all_classes; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ta_class_access.is_all_classes IS 'true이면 class_id 무관 전체 반 접근 허용';


--
-- Name: COLUMN ta_class_access.days; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.ta_class_access.days IS '담당 요일 (0=일~6=토). NULL이면 해당 분반의 모든 수업 요일 담당';


--
-- Name: test_scores; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.test_scores (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    student_id uuid NOT NULL,
    test_date date NOT NULL,
    score numeric(5,2),
    total_q integer,
    obj_q integer,
    subj_q integer,
    difficulty text,
    input_method text DEFAULT 'manual'::text NOT NULL,
    test_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    is_absent boolean DEFAULT false NOT NULL,
    absence_reason text,
    CONSTRAINT test_scores_input_method_check CHECK ((input_method = ANY (ARRAY['omr'::text, 'manual'::text]))),
    CONSTRAINT test_scores_score_or_absent CHECK (((is_absent AND (score IS NULL)) OR ((NOT is_absent) AND (score IS NOT NULL))))
);


--
-- Name: TABLE test_scores; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.test_scores IS '반별 시험 점수 기록';


--
-- Name: COLUMN test_scores.score; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.score IS '취득 점수';


--
-- Name: COLUMN test_scores.total_q; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.total_q IS '전체 문항 수';


--
-- Name: COLUMN test_scores.obj_q; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.obj_q IS '객관식 문항 수';


--
-- Name: COLUMN test_scores.subj_q; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.subj_q IS '주관식 문항 수';


--
-- Name: COLUMN test_scores.input_method; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.input_method IS 'omr=OMR 스캔 입력, manual=수동 입력';


--
-- Name: COLUMN test_scores.is_absent; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.is_absent IS '미응시 여부 (true면 score는 null)';


--
-- Name: COLUMN test_scores.absence_reason; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.test_scores.absence_reason IS '미응시 사유 (선택)';


--
-- Name: tests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    class_id uuid NOT NULL,
    title text NOT NULL,
    exam_type text DEFAULT '일반'::text NOT NULL,
    test_date date NOT NULL,
    total_q integer,
    obj_q integer,
    subj_q integer,
    difficulty text,
    max_score numeric(5,2) DEFAULT 100 NOT NULL,
    grade_cuts jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid,
    CONSTRAINT tests_exam_type_check CHECK ((exam_type = ANY (ARRAY['일반'::text, '모의고사'::text, '중간고사'::text, '기말고사'::text, '기타'::text])))
);


--
-- Name: TABLE tests; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.tests IS '테스트/시험 이벤트';


--
-- Name: COLUMN tests.exam_type; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.tests.exam_type IS '일반/모의고사/중간고사/기말고사/기타';


--
-- Name: COLUMN tests.grade_cuts; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.tests.grade_cuts IS '{"1":96,"2":88,...} 등급별 최저 컷 점수';


--
-- Name: textbooks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.textbooks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now(),
    is_active boolean DEFAULT true NOT NULL
);


--
-- Name: COLUMN textbooks.is_active; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.textbooks.is_active IS '사용 중지(보관) 여부 — false면 학생 QnA 등록 교재 선택지에서 숨김';


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    phone text,
    name text NOT NULL,
    role text NOT NULL,
    password_hash text,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    school text,
    grade text,
    must_change_password boolean DEFAULT false,
    suspended_from date,
    suspended_until date,
    agreed_terms_at timestamp with time zone,
    is_super_admin boolean DEFAULT false NOT NULL,
    CONSTRAINT users_role_check CHECK ((role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text, 'student'::text, 'parent'::text])))
);


--
-- Name: TABLE users; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.users IS '시스템 사용자 테이블';


--
-- Name: COLUMN users.phone; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.phone IS '휴대폰 번호 (로그인 ID)';


--
-- Name: COLUMN users.role; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.role IS '역할: teacher=선생님, ta=조교, student=학생, parent=학부모';


--
-- Name: COLUMN users.password_hash; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.password_hash IS 'bcrypt 해시';


--
-- Name: COLUMN users.school; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.school IS '소속 학교 (학생용)';


--
-- Name: COLUMN users.grade; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.grade IS '학년 (학생용)';


--
-- Name: COLUMN users.is_super_admin; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.users.is_super_admin IS '선생님(teacher) 중 관리자 권한 보유자. 다른 선생님 계정 조회/삭제 가능, 화면에 "관리자"로 표시. role 자체는 변하지 않음(teacher 유지) — 최초 지정은 DB에서 수동으로.';


--
-- Name: ai_usage_logs ai_usage_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ai_usage_logs
    ADD CONSTRAINT ai_usage_logs_pkey PRIMARY KEY (id);


--
-- Name: assignment_categories assignment_categories_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_categories
    ADD CONSTRAINT assignment_categories_name_key UNIQUE (name);


--
-- Name: assignment_categories assignment_categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_categories
    ADD CONSTRAINT assignment_categories_pkey PRIMARY KEY (id);


--
-- Name: assignment_progress assignment_progress_assignment_id_student_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_progress
    ADD CONSTRAINT assignment_progress_assignment_id_student_id_key UNIQUE (assignment_id, student_id);


--
-- Name: assignment_progress assignment_progress_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_progress
    ADD CONSTRAINT assignment_progress_pkey PRIMARY KEY (id);


--
-- Name: assignments assignments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignments
    ADD CONSTRAINT assignments_pkey PRIMARY KEY (id);


--
-- Name: attendance_logs attendance_logs_class_id_student_id_session_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance_logs
    ADD CONSTRAINT attendance_logs_class_id_student_id_session_date_key UNIQUE (class_id, student_id, session_date);


--
-- Name: attendance_logs attendance_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance_logs
    ADD CONSTRAINT attendance_logs_pkey PRIMARY KEY (id);


--
-- Name: audit_logs audit_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (id);


--
-- Name: class_groups class_groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_groups
    ADD CONSTRAINT class_groups_pkey PRIMARY KEY (id);


--
-- Name: class_members class_members_class_id_student_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_members
    ADD CONSTRAINT class_members_class_id_student_id_key UNIQUE (class_id, student_id);


--
-- Name: class_members class_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_members
    ADD CONSTRAINT class_members_pkey PRIMARY KEY (id);


--
-- Name: consultations consultations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consultations
    ADD CONSTRAINT consultations_pkey PRIMARY KEY (id);


--
-- Name: course_materials course_materials_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_materials
    ADD CONSTRAINT course_materials_pkey PRIMARY KEY (id);


--
-- Name: courses courses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.courses
    ADD CONSTRAINT courses_pkey PRIMARY KEY (course_name);


--
-- Name: error_logs error_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.error_logs
    ADD CONSTRAINT error_logs_pkey PRIMARY KEY (id);


--
-- Name: exam_prep_drafts exam_prep_drafts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_drafts
    ADD CONSTRAINT exam_prep_drafts_pkey PRIMARY KEY (id);


--
-- Name: exam_prep_drafts exam_prep_drafts_student_id_report_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_drafts
    ADD CONSTRAINT exam_prep_drafts_student_id_report_date_key UNIQUE (student_id, report_date);


--
-- Name: exam_prep_plan_items exam_prep_plan_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_plan_items
    ADD CONSTRAINT exam_prep_plan_items_pkey PRIMARY KEY (id);


--
-- Name: exam_reports exam_reports_exam_result_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_reports
    ADD CONSTRAINT exam_reports_exam_result_id_key UNIQUE (exam_result_id);


--
-- Name: exam_reports exam_reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_reports
    ADD CONSTRAINT exam_reports_pkey PRIMARY KEY (id);


--
-- Name: exam_results exam_results_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_results
    ADD CONSTRAINT exam_results_pkey PRIMARY KEY (id);


--
-- Name: extra_schedules extra_schedules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.extra_schedules
    ADD CONSTRAINT extra_schedules_pkey PRIMARY KEY (id);


--
-- Name: kakao_broadcasts kakao_broadcasts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kakao_broadcasts
    ADD CONSTRAINT kakao_broadcasts_pkey PRIMARY KEY (id);


--
-- Name: lecture_class_access lecture_class_access_course_name_class_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_class_access
    ADD CONSTRAINT lecture_class_access_course_name_class_id_key UNIQUE (course_name, class_id);


--
-- Name: lecture_class_access lecture_class_access_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_class_access
    ADD CONSTRAINT lecture_class_access_pkey PRIMARY KEY (id);


--
-- Name: lecture_student_access lecture_student_access_lecture_id_student_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_student_access
    ADD CONSTRAINT lecture_student_access_lecture_id_student_id_key UNIQUE (lecture_id, student_id);


--
-- Name: lecture_student_access lecture_student_access_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_student_access
    ADD CONSTRAINT lecture_student_access_pkey PRIMARY KEY (id);


--
-- Name: lectures lectures_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lectures
    ADD CONSTRAINT lectures_pkey PRIMARY KEY (id);


--
-- Name: notice_reads notice_reads_notice_id_student_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice_reads
    ADD CONSTRAINT notice_reads_notice_id_student_id_key UNIQUE (notice_id, student_id);


--
-- Name: notice_reads notice_reads_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice_reads
    ADD CONSTRAINT notice_reads_pkey PRIMARY KEY (id);


--
-- Name: notices notices_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notices
    ADD CONSTRAINT notices_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: parent_links parent_links_parent_id_student_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parent_links
    ADD CONSTRAINT parent_links_parent_id_student_id_key UNIQUE (parent_id, student_id);


--
-- Name: parent_links parent_links_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parent_links
    ADD CONSTRAINT parent_links_pkey PRIMARY KEY (id);


--
-- Name: push_messages push_messages_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_messages
    ADD CONSTRAINT push_messages_pkey PRIMARY KEY (id);


--
-- Name: push_subscriptions push_subscriptions_endpoint_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_endpoint_key UNIQUE (endpoint);


--
-- Name: push_subscriptions push_subscriptions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: qna_ai_feedback qna_ai_feedback_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_ai_feedback
    ADD CONSTRAINT qna_ai_feedback_pkey PRIMARY KEY (id);


--
-- Name: qna_answers qna_answers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_answers
    ADD CONSTRAINT qna_answers_pkey PRIMARY KEY (id);


--
-- Name: qna_chalk_videos qna_chalk_videos_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_chalk_videos
    ADD CONSTRAINT qna_chalk_videos_pkey PRIMARY KEY (id);


--
-- Name: qna_chalk_videos qna_chalk_videos_question_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_chalk_videos
    ADD CONSTRAINT qna_chalk_videos_question_id_key UNIQUE (question_id);


--
-- Name: qna_questions qna_questions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_pkey PRIMARY KEY (id);


--
-- Name: report_drafts report_drafts_class_id_session_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_drafts
    ADD CONSTRAINT report_drafts_class_id_session_date_key UNIQUE (class_id, session_date);


--
-- Name: report_drafts report_drafts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_drafts
    ADD CONSTRAINT report_drafts_pkey PRIMARY KEY (id);


--
-- Name: reports reports_class_student_date_unique; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_class_student_date_unique UNIQUE (class_id, student_id, report_date);


--
-- Name: reports reports_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_pkey PRIMARY KEY (id);


--
-- Name: schedule_absences schedule_absences_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_absences
    ADD CONSTRAINT schedule_absences_pkey PRIMARY KEY (id);


--
-- Name: schedule_absences schedule_absences_user_id_class_id_absence_date_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_absences
    ADD CONSTRAINT schedule_absences_user_id_class_id_absence_date_key UNIQUE (user_id, class_id, absence_date);


--
-- Name: schedules schedules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules
    ADD CONSTRAINT schedules_pkey PRIMARY KEY (id);


--
-- Name: staff_status staff_status_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_status
    ADD CONSTRAINT staff_status_pkey PRIMARY KEY (id);


--
-- Name: staff_status staff_status_user_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_status
    ADD CONSTRAINT staff_status_user_id_key UNIQUE (user_id);


--
-- Name: student_contact_requests student_contact_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_contact_requests
    ADD CONSTRAINT student_contact_requests_pkey PRIMARY KEY (id);


--
-- Name: student_inquiries student_inquiries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_inquiries
    ADD CONSTRAINT student_inquiries_pkey PRIMARY KEY (id);


--
-- Name: student_todos student_todos_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_todos
    ADD CONSTRAINT student_todos_pkey PRIMARY KEY (id);


--
-- Name: subjects subjects_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_name_key UNIQUE (name);


--
-- Name: subjects subjects_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.subjects
    ADD CONSTRAINT subjects_pkey PRIMARY KEY (id);


--
-- Name: ta_class_access ta_class_access_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ta_class_access
    ADD CONSTRAINT ta_class_access_pkey PRIMARY KEY (id);


--
-- Name: ta_class_access ta_class_access_ta_id_class_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ta_class_access
    ADD CONSTRAINT ta_class_access_ta_id_class_id_key UNIQUE (ta_id, class_id);


--
-- Name: test_scores test_scores_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.test_scores
    ADD CONSTRAINT test_scores_pkey PRIMARY KEY (id);


--
-- Name: tests tests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tests
    ADD CONSTRAINT tests_pkey PRIMARY KEY (id);


--
-- Name: textbooks textbooks_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.textbooks
    ADD CONSTRAINT textbooks_name_key UNIQUE (name);


--
-- Name: textbooks textbooks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.textbooks
    ADD CONSTRAINT textbooks_pkey PRIMARY KEY (id);


--
-- Name: users users_phone_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_phone_key UNIQUE (phone);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);


--
-- Name: assignment_progress_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assignment_progress_student_id_idx ON public.assignment_progress USING btree (student_id);


--
-- Name: assignments_class_id_due_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX assignments_class_id_due_date_idx ON public.assignments USING btree (class_id, due_date);


--
-- Name: attendance_logs_class_id_session_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attendance_logs_class_id_session_date_idx ON public.attendance_logs USING btree (class_id, session_date);


--
-- Name: attendance_logs_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attendance_logs_student_id_idx ON public.attendance_logs USING btree (student_id);


--
-- Name: class_members_class_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX class_members_class_id_idx ON public.class_members USING btree (class_id);


--
-- Name: class_members_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX class_members_student_id_idx ON public.class_members USING btree (student_id);


--
-- Name: exam_prep_plan_items_student_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_prep_plan_items_student_idx ON public.exam_prep_plan_items USING btree (student_id, "position");


--
-- Name: exam_results_class_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_results_class_id_idx ON public.exam_results USING btree (class_id);


--
-- Name: exam_results_student_id_exam_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX exam_results_student_id_exam_date_idx ON public.exam_results USING btree (student_id, exam_date);


--
-- Name: idx_ai_usage_logs_created; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_ai_usage_logs_created ON public.ai_usage_logs USING btree (created_at DESC);


--
-- Name: idx_assignment_progress_assignment_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_assignment_progress_assignment_id ON public.assignment_progress USING btree (assignment_id);


--
-- Name: idx_assignment_progress_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_assignment_progress_student_id ON public.assignment_progress USING btree (student_id);


--
-- Name: idx_assignments_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_assignments_created_at ON public.assignments USING btree (created_at DESC);


--
-- Name: idx_attendance_logs_class_session; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_attendance_logs_class_session ON public.attendance_logs USING btree (class_id, session_date);


--
-- Name: idx_attendance_logs_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_attendance_logs_student_id ON public.attendance_logs USING btree (student_id);


--
-- Name: idx_audit_logs_action; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_action ON public.audit_logs USING btree (action, created_at DESC);


--
-- Name: idx_audit_logs_actor; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_actor ON public.audit_logs USING btree (actor_id, created_at DESC);


--
-- Name: idx_audit_logs_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_audit_logs_created_at ON public.audit_logs USING btree (created_at DESC);


--
-- Name: idx_class_members_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_class_members_student_id ON public.class_members USING btree (student_id) WHERE (is_active = true);


--
-- Name: idx_contact_requests_requester; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contact_requests_requester ON public.student_contact_requests USING btree (requested_by, requested_at DESC);


--
-- Name: idx_contact_requests_student; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_contact_requests_student ON public.student_contact_requests USING btree (student_id);


--
-- Name: idx_error_logs_category; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_error_logs_category ON public.error_logs USING btree (category, created_at DESC);


--
-- Name: idx_error_logs_created_at; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_error_logs_created_at ON public.error_logs USING btree (created_at DESC);


--
-- Name: idx_lecture_student_access_lecture; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lecture_student_access_lecture ON public.lecture_student_access USING btree (lecture_id);


--
-- Name: idx_lecture_student_access_student; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lecture_student_access_student ON public.lecture_student_access USING btree (student_id);


--
-- Name: idx_lectures_course_name; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_lectures_course_name ON public.lectures USING btree (course_name);


--
-- Name: idx_notice_reads_notice; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notice_reads_notice ON public.notice_reads USING btree (notice_id);


--
-- Name: idx_notices_class_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notices_class_id ON public.notices USING btree (class_id);


--
-- Name: idx_notifications_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_user_id ON public.notifications USING btree (user_id);


--
-- Name: idx_notifications_user_unread; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_notifications_user_unread ON public.notifications USING btree (user_id, is_read) WHERE (is_read = false);


--
-- Name: idx_push_subscriptions_user_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_push_subscriptions_user_id ON public.push_subscriptions USING btree (user_id);


--
-- Name: idx_qna_chalk_videos_status; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_qna_chalk_videos_status ON public.qna_chalk_videos USING btree (status, updated_at);


--
-- Name: idx_qna_questions_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_qna_questions_student_id ON public.qna_questions USING btree (student_id);


--
-- Name: idx_qna_questions_title_content_trgm; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_qna_questions_title_content_trgm ON public.qna_questions USING gist ((((title || ' '::text) || COALESCE(content, ''::text))) public.gist_trgm_ops (siglen='256'));


--
-- Name: idx_reports_class_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_class_date ON public.reports USING btree (class_id, report_date);


--
-- Name: idx_reports_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_student_id ON public.reports USING btree (student_id);


--
-- Name: idx_reports_type_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_reports_type_date ON public.reports USING btree (report_type, report_date DESC);


--
-- Name: idx_test_scores_student_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_test_scores_student_id ON public.test_scores USING btree (student_id);


--
-- Name: idx_test_scores_test_id; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_test_scores_test_id ON public.test_scores USING btree (test_id);


--
-- Name: idx_tests_class_date; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX idx_tests_class_date ON public.tests USING btree (class_id, test_date DESC);


--
-- Name: lectures_class_id_order_num_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX lectures_class_id_order_num_idx ON public.lectures USING btree (class_id, order_num);


--
-- Name: notices_class_id_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notices_class_id_created_at_idx ON public.notices USING btree (class_id, created_at DESC);


--
-- Name: notifications_user_id_is_read_created_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_user_id_is_read_created_at_idx ON public.notifications USING btree (user_id, is_read, created_at DESC);


--
-- Name: parent_links_parent_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX parent_links_parent_id_idx ON public.parent_links USING btree (parent_id);


--
-- Name: parent_links_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX parent_links_student_id_idx ON public.parent_links USING btree (student_id);


--
-- Name: push_messages_sender_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX push_messages_sender_id_idx ON public.push_messages USING btree (sender_id);


--
-- Name: qna_answers_question_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX qna_answers_question_id_idx ON public.qna_answers USING btree (question_id);


--
-- Name: qna_questions_assigned_ta_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX qna_questions_assigned_ta_id_idx ON public.qna_questions USING btree (assigned_ta_id);


--
-- Name: qna_questions_student_id_status_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX qna_questions_student_id_status_idx ON public.qna_questions USING btree (student_id, status);


--
-- Name: reports_class_id_report_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reports_class_id_report_date_idx ON public.reports USING btree (class_id, report_date);


--
-- Name: reports_clinic_student_date_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX reports_clinic_student_date_unique ON public.reports USING btree (student_id, report_date) WHERE (report_type = 'clinic'::text);


--
-- Name: reports_exam_prep_student_date_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX reports_exam_prep_student_date_unique ON public.reports USING btree (student_id, report_date) WHERE (report_type = 'exam_prep'::text);


--
-- Name: reports_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reports_student_id_idx ON public.reports USING btree (student_id);


--
-- Name: schedules_target_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX schedules_target_date_idx ON public.schedules USING btree (target_date);


--
-- Name: student_contact_requests_pending_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX student_contact_requests_pending_unique ON public.student_contact_requests USING btree (student_id, requested_by) WHERE (status = 'pending'::text);


--
-- Name: ta_class_access_ta_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ta_class_access_ta_id_idx ON public.ta_class_access USING btree (ta_id);


--
-- Name: test_scores_class_id_test_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX test_scores_class_id_test_date_idx ON public.test_scores USING btree (class_id, test_date);


--
-- Name: test_scores_student_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX test_scores_student_id_idx ON public.test_scores USING btree (student_id);


--
-- Name: ai_usage_logs ai_usage_logs_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ai_usage_logs
    ADD CONSTRAINT ai_usage_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: assignment_progress assignment_progress_assignment_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_progress
    ADD CONSTRAINT assignment_progress_assignment_id_fkey FOREIGN KEY (assignment_id) REFERENCES public.assignments(id) ON DELETE CASCADE;


--
-- Name: assignment_progress assignment_progress_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_progress
    ADD CONSTRAINT assignment_progress_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: assignment_progress assignment_progress_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignment_progress
    ADD CONSTRAINT assignment_progress_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: assignments assignments_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.assignments
    ADD CONSTRAINT assignments_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: attendance_logs attendance_logs_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance_logs
    ADD CONSTRAINT attendance_logs_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: attendance_logs attendance_logs_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance_logs
    ADD CONSTRAINT attendance_logs_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: audit_logs audit_logs_actor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: class_groups class_groups_teacher_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_groups
    ADD CONSTRAINT class_groups_teacher_id_fkey FOREIGN KEY (teacher_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: class_members class_members_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_members
    ADD CONSTRAINT class_members_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: class_members class_members_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.class_members
    ADD CONSTRAINT class_members_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: courses courses_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.courses
    ADD CONSTRAINT courses_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE SET NULL;


--
-- Name: exam_prep_drafts exam_prep_drafts_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_drafts
    ADD CONSTRAINT exam_prep_drafts_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: exam_prep_drafts exam_prep_drafts_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_drafts
    ADD CONSTRAINT exam_prep_drafts_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: exam_prep_plan_items exam_prep_plan_items_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_plan_items
    ADD CONSTRAINT exam_prep_plan_items_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: exam_prep_plan_items exam_prep_plan_items_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_prep_plan_items
    ADD CONSTRAINT exam_prep_plan_items_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: exam_reports exam_reports_exam_result_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_reports
    ADD CONSTRAINT exam_reports_exam_result_id_fkey FOREIGN KEY (exam_result_id) REFERENCES public.exam_results(id) ON DELETE CASCADE;


--
-- Name: exam_reports exam_reports_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_reports
    ADD CONSTRAINT exam_reports_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: exam_results exam_results_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_results
    ADD CONSTRAINT exam_results_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE SET NULL;


--
-- Name: exam_results exam_results_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_results
    ADD CONSTRAINT exam_results_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: exam_results exam_results_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.exam_results
    ADD CONSTRAINT exam_results_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: extra_schedules extra_schedules_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.extra_schedules
    ADD CONSTRAINT extra_schedules_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: kakao_broadcasts kakao_broadcasts_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kakao_broadcasts
    ADD CONSTRAINT kakao_broadcasts_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE SET NULL;


--
-- Name: kakao_broadcasts kakao_broadcasts_sender_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kakao_broadcasts
    ADD CONSTRAINT kakao_broadcasts_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: kakao_broadcasts kakao_broadcasts_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kakao_broadcasts
    ADD CONSTRAINT kakao_broadcasts_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: lecture_class_access lecture_class_access_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_class_access
    ADD CONSTRAINT lecture_class_access_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: lecture_student_access lecture_student_access_lecture_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_student_access
    ADD CONSTRAINT lecture_student_access_lecture_id_fkey FOREIGN KEY (lecture_id) REFERENCES public.lectures(id) ON DELETE CASCADE;


--
-- Name: lecture_student_access lecture_student_access_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lecture_student_access
    ADD CONSTRAINT lecture_student_access_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: lectures lectures_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.lectures
    ADD CONSTRAINT lectures_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: notice_reads notice_reads_notice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice_reads
    ADD CONSTRAINT notice_reads_notice_id_fkey FOREIGN KEY (notice_id) REFERENCES public.notices(id) ON DELETE CASCADE;


--
-- Name: notice_reads notice_reads_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notice_reads
    ADD CONSTRAINT notice_reads_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: notices notices_author_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notices
    ADD CONSTRAINT notices_author_id_fkey FOREIGN KEY (author_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: notices notices_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notices
    ADD CONSTRAINT notices_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: notifications notifications_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: parent_links parent_links_parent_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parent_links
    ADD CONSTRAINT parent_links_parent_id_fkey FOREIGN KEY (parent_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: parent_links parent_links_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parent_links
    ADD CONSTRAINT parent_links_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: push_messages push_messages_sender_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_messages
    ADD CONSTRAINT push_messages_sender_id_fkey FOREIGN KEY (sender_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: push_messages push_messages_target_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_messages
    ADD CONSTRAINT push_messages_target_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE SET NULL;


--
-- Name: push_messages push_messages_target_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_messages
    ADD CONSTRAINT push_messages_target_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: push_subscriptions push_subscriptions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.push_subscriptions
    ADD CONSTRAINT push_subscriptions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: qna_ai_feedback qna_ai_feedback_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_ai_feedback
    ADD CONSTRAINT qna_ai_feedback_question_id_fkey FOREIGN KEY (question_id) REFERENCES public.qna_questions(id) ON DELETE CASCADE;


--
-- Name: qna_ai_feedback qna_ai_feedback_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_ai_feedback
    ADD CONSTRAINT qna_ai_feedback_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: qna_answers qna_answers_adopted_from_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_answers
    ADD CONSTRAINT qna_answers_adopted_from_question_id_fkey FOREIGN KEY (adopted_from_question_id) REFERENCES public.qna_questions(id) ON DELETE SET NULL;


--
-- Name: qna_answers qna_answers_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_answers
    ADD CONSTRAINT qna_answers_question_id_fkey FOREIGN KEY (question_id) REFERENCES public.qna_questions(id) ON DELETE CASCADE;


--
-- Name: qna_answers qna_answers_ta_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_answers
    ADD CONSTRAINT qna_answers_ta_id_fkey FOREIGN KEY (ta_id) REFERENCES public.users(id) ON DELETE RESTRICT;


--
-- Name: qna_chalk_videos qna_chalk_videos_question_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_chalk_videos
    ADD CONSTRAINT qna_chalk_videos_question_id_fkey FOREIGN KEY (question_id) REFERENCES public.qna_questions(id) ON DELETE CASCADE;


--
-- Name: qna_questions qna_questions_assigned_ta_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_assigned_ta_id_fkey FOREIGN KEY (assigned_ta_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: qna_questions qna_questions_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE SET NULL;


--
-- Name: qna_questions qna_questions_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: qna_questions qna_questions_subject_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_subject_id_fkey FOREIGN KEY (subject_id) REFERENCES public.subjects(id) ON DELETE SET NULL;


--
-- Name: qna_questions qna_questions_textbook_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.qna_questions
    ADD CONSTRAINT qna_questions_textbook_id_fkey FOREIGN KEY (textbook_id) REFERENCES public.textbooks(id) ON DELETE SET NULL;


--
-- Name: report_drafts report_drafts_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_drafts
    ADD CONSTRAINT report_drafts_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: report_drafts report_drafts_updated_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.report_drafts
    ADD CONSTRAINT report_drafts_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: reports reports_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: reports reports_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reports
    ADD CONSTRAINT reports_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: schedule_absences schedule_absences_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_absences
    ADD CONSTRAINT schedule_absences_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: schedule_absences schedule_absences_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedule_absences
    ADD CONSTRAINT schedule_absences_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: schedules schedules_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schedules
    ADD CONSTRAINT schedules_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: staff_status staff_status_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_status
    ADD CONSTRAINT staff_status_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: student_contact_requests student_contact_requests_decided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_contact_requests
    ADD CONSTRAINT student_contact_requests_decided_by_fkey FOREIGN KEY (decided_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: student_contact_requests student_contact_requests_requested_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_contact_requests
    ADD CONSTRAINT student_contact_requests_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: student_contact_requests student_contact_requests_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_contact_requests
    ADD CONSTRAINT student_contact_requests_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: student_inquiries student_inquiries_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_inquiries
    ADD CONSTRAINT student_inquiries_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: student_todos student_todos_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.student_todos
    ADD CONSTRAINT student_todos_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: ta_class_access ta_class_access_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ta_class_access
    ADD CONSTRAINT ta_class_access_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: ta_class_access ta_class_access_ta_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ta_class_access
    ADD CONSTRAINT ta_class_access_ta_id_fkey FOREIGN KEY (ta_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: test_scores test_scores_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.test_scores
    ADD CONSTRAINT test_scores_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: test_scores test_scores_student_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.test_scores
    ADD CONSTRAINT test_scores_student_id_fkey FOREIGN KEY (student_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: test_scores test_scores_test_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.test_scores
    ADD CONSTRAINT test_scores_test_id_fkey FOREIGN KEY (test_id) REFERENCES public.tests(id) ON DELETE SET NULL;


--
-- Name: tests tests_class_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tests
    ADD CONSTRAINT tests_class_id_fkey FOREIGN KEY (class_id) REFERENCES public.class_groups(id) ON DELETE CASCADE;


--
-- Name: tests tests_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.tests
    ADD CONSTRAINT tests_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: assignment_categories Authenticated users can insert categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Authenticated users can insert categories" ON public.assignment_categories FOR INSERT WITH CHECK ((auth.role() = 'authenticated'::text));


--
-- Name: assignment_categories Everyone can view categories; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Everyone can view categories" ON public.assignment_categories FOR SELECT USING (true);


--
-- Name: student_inquiries Staff read all inquiries; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Staff read all inquiries" ON public.student_inquiries FOR SELECT TO authenticated USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: notice_reads Staff read all notice reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Staff read all notice reads" ON public.notice_reads FOR SELECT TO authenticated USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text])));


--
-- Name: student_inquiries Students insert own inquiries; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students insert own inquiries" ON public.student_inquiries FOR INSERT TO authenticated WITH CHECK ((auth.uid() = user_id));


--
-- Name: notice_reads Students insert own notice reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students insert own notice reads" ON public.notice_reads FOR INSERT TO authenticated WITH CHECK ((auth.uid() = student_id));


--
-- Name: student_inquiries Students read own inquiries; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students read own inquiries" ON public.student_inquiries FOR SELECT TO authenticated USING ((auth.uid() = user_id));


--
-- Name: notice_reads Students read own notice reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Students read own notice reads" ON public.notice_reads FOR SELECT TO authenticated USING ((auth.uid() = student_id));


--
-- Name: student_todos Users can delete their own todos; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can delete their own todos" ON public.student_todos FOR DELETE USING ((auth.uid() = student_id));


--
-- Name: student_todos Users can insert their own todos; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can insert their own todos" ON public.student_todos FOR INSERT WITH CHECK ((auth.uid() = student_id));


--
-- Name: student_todos Users can update their own todos; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can update their own todos" ON public.student_todos FOR UPDATE USING ((auth.uid() = student_id));


--
-- Name: student_todos Users can view their own todos; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Users can view their own todos" ON public.student_todos FOR SELECT USING ((auth.uid() = student_id));


--
-- Name: ai_usage_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ai_usage_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: ai_usage_logs ai_usage_logs: teacher만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ai_usage_logs: teacher만 조회" ON public.ai_usage_logs FOR SELECT USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: assignment_categories; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.assignment_categories ENABLE ROW LEVEL SECURITY;

--
-- Name: assignment_progress; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.assignment_progress ENABLE ROW LEVEL SECURITY;

--
-- Name: assignment_progress assignment_progress: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignment_progress: teacher·ta만 삭제" ON public.assignment_progress FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (EXISTS ( SELECT 1
   FROM public.assignments a
  WHERE ((a.id = assignment_progress.assignment_id) AND public.ta_has_class_access(a.class_id)))))));


--
-- Name: assignment_progress assignment_progress: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignment_progress: teacher·ta만 생성" ON public.assignment_progress FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (EXISTS ( SELECT 1
   FROM public.assignments a
  WHERE ((a.id = assignment_progress.assignment_id) AND public.ta_has_class_access(a.class_id)))))));


--
-- Name: assignment_progress assignment_progress: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignment_progress: teacher·ta만 수정" ON public.assignment_progress FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (EXISTS ( SELECT 1
   FROM public.assignments a
  WHERE ((a.id = assignment_progress.assignment_id) AND public.ta_has_class_access(a.class_id)))))));


--
-- Name: assignment_progress assignment_progress: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignment_progress: 역할별 조회" ON public.assignment_progress FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (EXISTS ( SELECT 1
   FROM public.assignments a
  WHERE ((a.id = assignment_progress.assignment_id) AND public.ta_has_class_access(a.class_id))))) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: assignments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.assignments ENABLE ROW LEVEL SECURITY;

--
-- Name: assignments assignments: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignments: teacher·ta만 삭제" ON public.assignments FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: assignments assignments: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignments: teacher·ta만 생성" ON public.assignments FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: assignments assignments: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignments: teacher·ta만 수정" ON public.assignments FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: assignments assignments: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "assignments: 역할별 조회" ON public.assignments FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id)) OR ((public.get_my_role() = 'student'::text) AND (EXISTS ( SELECT 1
   FROM public.class_members
  WHERE ((class_members.student_id = auth.uid()) AND (class_members.class_id = assignments.class_id) AND (class_members.is_active = true))))) OR ((public.get_my_role() = 'parent'::text) AND public.my_child_is_in_class(class_id))));


--
-- Name: attendance_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.attendance_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: attendance_logs attendance_logs: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "attendance_logs: teacher·ta만 삭제" ON public.attendance_logs FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: attendance_logs attendance_logs: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "attendance_logs: teacher·ta만 생성" ON public.attendance_logs FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: attendance_logs attendance_logs: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "attendance_logs: teacher·ta만 수정" ON public.attendance_logs FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: attendance_logs attendance_logs: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "attendance_logs: 역할별 조회" ON public.attendance_logs FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: audit_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs audit_logs: teacher만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "audit_logs: teacher만 조회" ON public.audit_logs FOR SELECT USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_groups; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.class_groups ENABLE ROW LEVEL SECURITY;

--
-- Name: class_groups class_groups: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_groups: teacher만 삭제" ON public.class_groups FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_groups class_groups: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_groups: teacher만 생성" ON public.class_groups FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_groups class_groups: teacher만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_groups: teacher만 수정" ON public.class_groups FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_groups class_groups: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_groups: 역할별 조회" ON public.class_groups FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(id)) OR ((public.get_my_role() = 'student'::text) AND public.i_am_in_class(id)) OR ((public.get_my_role() = 'parent'::text) AND public.my_child_is_in_class(id))));


--
-- Name: class_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.class_members ENABLE ROW LEVEL SECURITY;

--
-- Name: class_members class_members: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_members: teacher만 삭제" ON public.class_members FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_members class_members: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_members: teacher만 생성" ON public.class_members FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_members class_members: teacher만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_members: teacher만 수정" ON public.class_members FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: class_members class_members: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "class_members: 역할별 조회" ON public.class_members FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: consultations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.consultations ENABLE ROW LEVEL SECURITY;

--
-- Name: student_contact_requests contact_requests: 본인 요청 또는 선생님 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "contact_requests: 본인 요청 또는 선생님 조회" ON public.student_contact_requests FOR SELECT USING (((requested_by = auth.uid()) OR (public.get_my_role() = 'teacher'::text)));


--
-- Name: student_contact_requests contact_requests: 선생님만 승인/거절; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "contact_requests: 선생님만 승인/거절" ON public.student_contact_requests FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: student_contact_requests contact_requests: 스태프 본인 요청 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "contact_requests: 스태프 본인 요청 생성" ON public.student_contact_requests FOR INSERT WITH CHECK (((requested_by = auth.uid()) AND (public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text]))));


--
-- Name: course_materials; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.course_materials ENABLE ROW LEVEL SECURITY;

--
-- Name: courses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.courses ENABLE ROW LEVEL SECURITY;

--
-- Name: courses courses: teacher/ta_desk만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "courses: teacher/ta_desk만 등록" ON public.courses FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text])))));


--
-- Name: courses courses: teacher/ta_desk만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "courses: teacher/ta_desk만 삭제" ON public.courses FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text])))));


--
-- Name: courses courses: teacher/ta_desk만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "courses: teacher/ta_desk만 수정" ON public.courses FOR UPDATE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text])))));


--
-- Name: courses courses: 로그인 유저 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "courses: 로그인 유저 조회" ON public.courses FOR SELECT USING ((auth.role() = 'authenticated'::text));


--
-- Name: error_logs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.error_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: error_logs error_logs: teacher만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "error_logs: teacher만 조회" ON public.error_logs FOR SELECT USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: exam_prep_drafts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_prep_drafts ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_prep_drafts exam_prep_drafts: teacher/ta만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_drafts: teacher/ta만 등록" ON public.exam_prep_drafts FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_drafts exam_prep_drafts: teacher/ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_drafts: teacher/ta만 삭제" ON public.exam_prep_drafts FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_drafts exam_prep_drafts: teacher/ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_drafts: teacher/ta만 수정" ON public.exam_prep_drafts FOR UPDATE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_drafts exam_prep_drafts: teacher/ta만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_drafts: teacher/ta만 조회" ON public.exam_prep_drafts FOR SELECT USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_plan_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_prep_plan_items ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_prep_plan_items exam_prep_plan_items: teacher/ta만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_plan_items: teacher/ta만 등록" ON public.exam_prep_plan_items FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_plan_items exam_prep_plan_items: teacher/ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_plan_items: teacher/ta만 삭제" ON public.exam_prep_plan_items FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_plan_items exam_prep_plan_items: teacher/ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_plan_items: teacher/ta만 수정" ON public.exam_prep_plan_items FOR UPDATE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_prep_plan_items exam_prep_plan_items: teacher/ta만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_prep_plan_items: teacher/ta만 조회" ON public.exam_prep_plan_items FOR SELECT USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: exam_reports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_reports ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_results; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.exam_results ENABLE ROW LEVEL SECURITY;

--
-- Name: exam_results exam_results: teacher·ta·본인 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_results: teacher·ta·본인 수정" ON public.exam_results FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_student_access(student_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid()))));


--
-- Name: exam_results exam_results: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_results: teacher·ta만 삭제" ON public.exam_results FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_student_access(student_id))));


--
-- Name: exam_results exam_results: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_results: teacher·ta만 생성" ON public.exam_results FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_student_access(student_id))));


--
-- Name: exam_results exam_results: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "exam_results: 역할별 조회" ON public.exam_results FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_student_access(student_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: extra_schedules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.extra_schedules ENABLE ROW LEVEL SECURITY;

--
-- Name: extra_schedules extra_schedules: 본인만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "extra_schedules: 본인만 삭제" ON public.extra_schedules FOR DELETE USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: extra_schedules extra_schedules: 본인만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "extra_schedules: 본인만 생성" ON public.extra_schedules FOR INSERT WITH CHECK (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: extra_schedules extra_schedules: 본인만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "extra_schedules: 본인만 수정" ON public.extra_schedules FOR UPDATE USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: extra_schedules extra_schedules: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "extra_schedules: 역할별 조회" ON public.extra_schedules FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR (user_id = auth.uid())));


--
-- Name: kakao_broadcasts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.kakao_broadcasts ENABLE ROW LEVEL SECURITY;

--
-- Name: kakao_broadcasts kakao_broadcasts: staff 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "kakao_broadcasts: staff 조회" ON public.kakao_broadcasts FOR SELECT USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: kakao_broadcasts kakao_broadcasts: teacher/ta_desk 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "kakao_broadcasts: teacher/ta_desk 등록" ON public.kakao_broadcasts FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text])))));


--
-- Name: lecture_class_access; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lecture_class_access ENABLE ROW LEVEL SECURITY;

--
-- Name: lecture_class_access lecture_class_access: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lecture_class_access: teacher만 삭제" ON public.lecture_class_access FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: lecture_class_access lecture_class_access: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lecture_class_access: teacher만 생성" ON public.lecture_class_access FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: lecture_class_access lecture_class_access: teacher만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lecture_class_access: teacher만 수정" ON public.lecture_class_access FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: lecture_class_access lecture_class_access: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lecture_class_access: 역할별 조회" ON public.lecture_class_access FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id))) OR ((public.get_my_role() = 'student'::text) AND ((class_id IS NULL) OR public.i_am_in_class(class_id))) OR ((public.get_my_role() = 'parent'::text) AND ((class_id IS NULL) OR public.my_child_is_in_class(class_id)))));


--
-- Name: lecture_student_access; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lecture_student_access ENABLE ROW LEVEL SECURITY;

--
-- Name: lectures; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.lectures ENABLE ROW LEVEL SECURITY;

--
-- Name: lectures lectures: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lectures: teacher·ta만 삭제" ON public.lectures FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: lectures lectures: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lectures: teacher·ta만 생성" ON public.lectures FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: lectures lectures: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lectures: teacher·ta만 수정" ON public.lectures FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: lectures lectures: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "lectures: 역할별 조회" ON public.lectures FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (EXISTS ( SELECT 1
   FROM public.lecture_class_access lca
  WHERE ((lca.course_name = lectures.course_name) AND ((lca.class_id IS NULL) OR public.ta_has_class_access(lca.class_id)))))) OR ((public.get_my_role() = 'student'::text) AND (EXISTS ( SELECT 1
   FROM public.lecture_class_access lca
  WHERE ((lca.course_name = lectures.course_name) AND ((lca.class_id IS NULL) OR public.i_am_in_class(lca.class_id)))))) OR ((public.get_my_role() = 'parent'::text) AND (EXISTS ( SELECT 1
   FROM public.lecture_class_access lca
  WHERE ((lca.course_name = lectures.course_name) AND ((lca.class_id IS NULL) OR public.my_child_is_in_class(lca.class_id))))))));


--
-- Name: notice_reads; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notice_reads ENABLE ROW LEVEL SECURITY;

--
-- Name: notices; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notices ENABLE ROW LEVEL SECURITY;

--
-- Name: notices notices: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "notices: teacher·ta만 삭제" ON public.notices FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: notices notices: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "notices: teacher·ta만 생성" ON public.notices FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: notices notices: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "notices: teacher·ta만 수정" ON public.notices FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: notices notices: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "notices: 역할별 조회" ON public.notices FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR ((public.get_my_role() = 'student'::text) AND ((class_id IS NULL) OR public.i_am_in_class(class_id))) OR ((public.get_my_role() = 'parent'::text) AND ((class_id IS NULL) OR public.my_child_is_in_class(class_id)))));


--
-- Name: notifications; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;

--
-- Name: parent_links; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.parent_links ENABLE ROW LEVEL SECURITY;

--
-- Name: parent_links parent_links: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "parent_links: teacher만 삭제" ON public.parent_links FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: parent_links parent_links: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "parent_links: teacher만 생성" ON public.parent_links FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: parent_links parent_links: teacher만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "parent_links: teacher만 수정" ON public.parent_links FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: parent_links parent_links: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "parent_links: 역할별 조회" ON public.parent_links FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR ((public.get_my_role() = 'parent'::text) AND (parent_id = auth.uid())) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid()))));


--
-- Name: push_messages; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.push_messages ENABLE ROW LEVEL SECURITY;

--
-- Name: push_messages push_messages: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_messages: teacher·ta만 삭제" ON public.push_messages FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR (public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text]))));


--
-- Name: push_messages push_messages: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_messages: teacher·ta만 생성" ON public.push_messages FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: push_messages push_messages: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_messages: teacher·ta만 수정" ON public.push_messages FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR (public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) OR (student_id = auth.uid())));


--
-- Name: push_messages push_messages: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_messages: 역할별 조회" ON public.push_messages FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: push_messages push_messages: 학생 본인 메시지 읽음 처리; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_messages: 학생 본인 메시지 읽음 처리" ON public.push_messages FOR UPDATE USING ((student_id = auth.uid())) WITH CHECK ((student_id = auth.uid()));


--
-- Name: push_subscriptions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions push_subscriptions: 본인 것만 조회/등록/삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "push_subscriptions: 본인 것만 조회/등록/삭제" ON public.push_subscriptions USING ((auth.uid() = user_id)) WITH CHECK ((auth.uid() = user_id));


--
-- Name: qna_ai_feedback; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.qna_ai_feedback ENABLE ROW LEVEL SECURITY;

--
-- Name: qna_ai_feedback qna_ai_feedback: staff 전체 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_ai_feedback: staff 전체 조회" ON public.qna_ai_feedback FOR SELECT USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: qna_ai_feedback qna_ai_feedback: 본인 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_ai_feedback: 본인 등록" ON public.qna_ai_feedback FOR INSERT WITH CHECK ((student_id = auth.uid()));


--
-- Name: qna_ai_feedback qna_ai_feedback: 본인 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_ai_feedback: 본인 조회" ON public.qna_ai_feedback FOR SELECT USING ((student_id = auth.uid()));


--
-- Name: qna_answers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.qna_answers ENABLE ROW LEVEL SECURITY;

--
-- Name: qna_answers qna_answers: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_answers: teacher·ta만 삭제" ON public.qna_answers FOR DELETE USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: qna_answers qna_answers: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_answers: teacher·ta만 생성" ON public.qna_answers FOR INSERT WITH CHECK ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: qna_answers qna_answers: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_answers: teacher·ta만 수정" ON public.qna_answers FOR UPDATE USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: qna_chalk_videos; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.qna_chalk_videos ENABLE ROW LEVEL SECURITY;

--
-- Name: qna_questions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.qna_questions ENABLE ROW LEVEL SECURITY;

--
-- Name: qna_questions qna_questions: 본인·teacher 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_questions: 본인·teacher 삭제" ON public.qna_questions FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid()))));


--
-- Name: qna_questions qna_questions: 본인·teacher·ta 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_questions: 본인·teacher·ta 수정" ON public.qna_questions FOR UPDATE USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid()))));


--
-- Name: qna_questions qna_questions: 학생만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "qna_questions: 학생만 생성" ON public.qna_questions FOR INSERT WITH CHECK (((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())));


--
-- Name: report_drafts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.report_drafts ENABLE ROW LEVEL SECURITY;

--
-- Name: report_drafts report_drafts: teacher/ta만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "report_drafts: teacher/ta만 등록" ON public.report_drafts FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: report_drafts report_drafts: teacher/ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "report_drafts: teacher/ta만 삭제" ON public.report_drafts FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: report_drafts report_drafts: teacher/ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "report_drafts: teacher/ta만 수정" ON public.report_drafts FOR UPDATE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: report_drafts report_drafts: teacher/ta만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "report_drafts: teacher/ta만 조회" ON public.report_drafts FOR SELECT USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: reports; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;

--
-- Name: reports reports: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "reports: teacher·ta만 삭제" ON public.reports FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: reports reports: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "reports: teacher·ta만 생성" ON public.reports FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: reports reports: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "reports: teacher·ta만 수정" ON public.reports FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: reports reports: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "reports: 역할별 조회" ON public.reports FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: schedule_absences; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.schedule_absences ENABLE ROW LEVEL SECURITY;

--
-- Name: schedule_absences schedule_absences_self_delete; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY schedule_absences_self_delete ON public.schedule_absences FOR DELETE USING ((auth.uid() = user_id));


--
-- Name: schedule_absences schedule_absences_self_insert; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY schedule_absences_self_insert ON public.schedule_absences FOR INSERT WITH CHECK ((auth.uid() = user_id));


--
-- Name: schedule_absences schedule_absences_self_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY schedule_absences_self_select ON public.schedule_absences FOR SELECT USING ((auth.uid() = user_id));


--
-- Name: schedules; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.schedules ENABLE ROW LEVEL SECURITY;

--
-- Name: schedules schedules: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "schedules: teacher·ta만 삭제" ON public.schedules FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: schedules schedules: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "schedules: teacher·ta만 생성" ON public.schedules FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: schedules schedules: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "schedules: teacher·ta만 수정" ON public.schedules FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND ((class_id IS NULL) OR public.ta_has_class_access(class_id)))));


--
-- Name: schedules schedules: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "schedules: 역할별 조회" ON public.schedules FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR ((public.get_my_role() = 'student'::text) AND ((class_id IS NULL) OR public.i_am_in_class(class_id))) OR ((public.get_my_role() = 'parent'::text) AND ((class_id IS NULL) OR public.my_child_is_in_class(class_id)))));


--
-- Name: tests staff can manage tests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff can manage tests" ON public.tests USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text]))) WITH CHECK ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: exam_reports staff manage exam reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff manage exam reports" ON public.exam_reports USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text]))) WITH CHECK ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])));


--
-- Name: lecture_student_access staff manage lecture student access; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff manage lecture student access" ON public.lecture_student_access USING ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text]))) WITH CHECK ((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text])));


--
-- Name: qna_answers staff_all_qna_answers_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY staff_all_qna_answers_select ON public.qna_answers FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR (EXISTS ( SELECT 1
   FROM public.qna_questions
  WHERE ((qna_questions.id = qna_answers.question_id) AND (qna_questions.student_id = auth.uid()))))));


--
-- Name: qna_questions staff_all_qna_select; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY staff_all_qna_select ON public.qna_questions FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR (auth.uid() = student_id) OR (EXISTS ( SELECT 1
   FROM (public.class_members cm1
     JOIN public.class_members cm2 ON ((cm1.class_id = cm2.class_id)))
  WHERE ((cm1.student_id = auth.uid()) AND (cm2.student_id = qna_questions.student_id))))));


--
-- Name: staff_status; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.staff_status ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_status staff_status: 본인만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff_status: 본인만 삭제" ON public.staff_status FOR DELETE USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: staff_status staff_status: 본인만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff_status: 본인만 생성" ON public.staff_status FOR INSERT WITH CHECK (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: staff_status staff_status: 본인만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff_status: 본인만 수정" ON public.staff_status FOR UPDATE USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) AND (user_id = auth.uid())));


--
-- Name: staff_status staff_status: 전체 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "staff_status: 전체 조회" ON public.staff_status FOR SELECT USING (true);


--
-- Name: lecture_student_access student read own lecture access; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "student read own lecture access" ON public.lecture_student_access FOR SELECT USING ((auth.uid() = student_id));


--
-- Name: student_contact_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.student_contact_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: student_inquiries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.student_inquiries ENABLE ROW LEVEL SECURITY;

--
-- Name: student_todos; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.student_todos ENABLE ROW LEVEL SECURITY;

--
-- Name: tests students can read their class tests; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "students can read their class tests" ON public.tests FOR SELECT USING (((public.get_my_role() = 'student'::text) AND public.i_am_in_class(class_id)));


--
-- Name: exam_reports students read own exam reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "students read own exam reports" ON public.exam_reports FOR SELECT USING (((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())));


--
-- Name: subjects; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.subjects ENABLE ROW LEVEL SECURITY;

--
-- Name: ta_class_access; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ta_class_access ENABLE ROW LEVEL SECURITY;

--
-- Name: ta_class_access ta_class_access: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ta_class_access: teacher만 삭제" ON public.ta_class_access FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: ta_class_access ta_class_access: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ta_class_access: teacher만 생성" ON public.ta_class_access FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: ta_class_access ta_class_access: teacher만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ta_class_access: teacher만 수정" ON public.ta_class_access FOR UPDATE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: ta_class_access ta_class_access: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ta_class_access: 역할별 조회" ON public.ta_class_access FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND (ta_id = auth.uid()))));


--
-- Name: subjects teacher/ta만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "teacher/ta만 등록" ON public.subjects FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: textbooks teacher/ta만 등록; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "teacher/ta만 등록" ON public.textbooks FOR INSERT WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: subjects teacher/ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "teacher/ta만 삭제" ON public.subjects FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: textbooks teacher/ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "teacher/ta만 삭제" ON public.textbooks FOR DELETE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: textbooks teacher/ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "teacher/ta만 수정" ON public.textbooks FOR UPDATE USING ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text]))))) WITH CHECK ((auth.uid() IN ( SELECT users.id
   FROM public.users
  WHERE (users.role = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])))));


--
-- Name: test_scores; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.test_scores ENABLE ROW LEVEL SECURITY;

--
-- Name: test_scores test_scores: teacher·ta만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "test_scores: teacher·ta만 삭제" ON public.test_scores FOR DELETE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: test_scores test_scores: teacher·ta만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "test_scores: teacher·ta만 생성" ON public.test_scores FOR INSERT WITH CHECK (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: test_scores test_scores: teacher·ta만 수정; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "test_scores: teacher·ta만 수정" ON public.test_scores FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id))));


--
-- Name: test_scores test_scores: 역할별 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "test_scores: 역할별 조회" ON public.test_scores FOR SELECT USING (((public.get_my_role() = 'teacher'::text) OR ((public.get_my_role() = ANY (ARRAY['ta_desk'::text, 'ta_assistant'::text])) AND public.ta_has_class_access(class_id)) OR ((public.get_my_role() = 'student'::text) AND (student_id = auth.uid())) OR ((public.get_my_role() = 'parent'::text) AND public.is_my_child(student_id))));


--
-- Name: tests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.tests ENABLE ROW LEVEL SECURITY;

--
-- Name: textbooks; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.textbooks ENABLE ROW LEVEL SECURITY;

--
-- Name: users; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

--
-- Name: users users: staff 전체 조회, 나머지는 본인만; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "users: staff 전체 조회, 나머지는 본인만" ON public.users FOR SELECT USING (((public.get_my_role() = ANY (ARRAY['teacher'::text, 'ta_desk'::text, 'ta_assistant'::text])) OR (id = auth.uid())));


--
-- Name: users users: teacher는 전체 수정, 나머지는 본인만; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "users: teacher는 전체 수정, 나머지는 본인만" ON public.users FOR UPDATE USING (((public.get_my_role() = 'teacher'::text) OR (id = auth.uid())));


--
-- Name: users users: teacher만 삭제; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "users: teacher만 삭제" ON public.users FOR DELETE USING ((public.get_my_role() = 'teacher'::text));


--
-- Name: users users: teacher만 생성; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "users: teacher만 생성" ON public.users FOR INSERT WITH CHECK ((public.get_my_role() = 'teacher'::text));


--
-- Name: consultations 누구나 등록 가능; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "누구나 등록 가능" ON public.consultations FOR INSERT WITH CHECK (true);


--
-- Name: subjects 로그인 유저 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "로그인 유저 조회" ON public.subjects FOR SELECT USING ((auth.role() = 'authenticated'::text));


--
-- Name: textbooks 로그인 유저 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "로그인 유저 조회" ON public.textbooks FOR SELECT USING ((auth.role() = 'authenticated'::text));


--
-- Name: notifications 본인 알림만 조회; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "본인 알림만 조회" ON public.notifications USING ((auth.uid() = user_id));


--
-- Name: consultations 조회 불가; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "조회 불가" ON public.consultations FOR SELECT USING (false);


--
-- PostgreSQL database dump complete
--

\unrestrict L65ydawoQvzC2dHlepH0kuCkevCfIiagHY3GfuHmpbEHkQJ7uLqdjTZxXBcpOvu


--
-- 위 덤프는 public 스키마만 포함합니다. storage/cron 스키마의 설정은 pg_dump --schema=public에
-- 잡히지 않아 아래에 별도로 보강합니다.
--

-- Storage 버킷 (이미지 첨부용, 전부 public read)
INSERT INTO storage.buckets (id, name, public) VALUES ('qna-images', 'qna-images', true) ON CONFLICT (id) DO NOTHING;
INSERT INTO storage.buckets (id, name, public) VALUES ('course-materials', 'course-materials', true) ON CONFLICT (id) DO NOTHING;
INSERT INTO storage.buckets (id, name, public) VALUES ('notice-images', 'notice-images', true) ON CONFLICT (id) DO NOTHING;
INSERT INTO storage.buckets (id, name, public) VALUES ('message-images', 'message-images', true) ON CONFLICT (id) DO NOTHING;

CREATE POLICY "Public Access" ON storage.objects FOR SELECT USING ( bucket_id = 'qna-images' );
CREATE POLICY "Auth Insert" ON storage.objects FOR INSERT WITH CHECK ( bucket_id = 'qna-images' AND auth.role() = 'authenticated' );
CREATE POLICY "Auth Delete" ON storage.objects FOR DELETE USING ( bucket_id = 'qna-images' AND auth.role() = 'authenticated' );

CREATE POLICY "Public read course materials" ON storage.objects FOR SELECT USING (bucket_id = 'course-materials');
CREATE POLICY "Authenticated upload course materials" ON storage.objects FOR INSERT TO authenticated WITH CHECK (bucket_id = 'course-materials');
CREATE POLICY "Authenticated delete course materials" ON storage.objects FOR DELETE TO authenticated USING (bucket_id = 'course-materials');

CREATE POLICY "Notice Images Public Access" ON storage.objects FOR SELECT USING ( bucket_id = 'notice-images' );
CREATE POLICY "Notice Images Auth Insert" ON storage.objects FOR INSERT WITH CHECK ( bucket_id = 'notice-images' AND auth.role() = 'authenticated' );
CREATE POLICY "Notice Images Auth Delete" ON storage.objects FOR DELETE USING ( bucket_id = 'notice-images' AND auth.role() = 'authenticated' );

CREATE POLICY "Message Images Public Access" ON storage.objects FOR SELECT USING ( bucket_id = 'message-images' );
CREATE POLICY "Message Images Auth Insert" ON storage.objects FOR INSERT WITH CHECK ( bucket_id = 'message-images' AND auth.role() = 'authenticated' );
CREATE POLICY "Message Images Auth Delete" ON storage.objects FOR DELETE USING ( bucket_id = 'message-images' AND auth.role() = 'authenticated' );

-- 로그 보존 정책 (pg_cron, 없는 환경이면 조용히 건너뜀 — 앱 레벨 정리로 대체됨)
DO $$
BEGIN
  CREATE EXTENSION IF NOT EXISTS pg_cron;
  PERFORM cron.schedule('purge-audit-logs', '0 19 * * *',
    $sql$ DELETE FROM public.audit_logs WHERE created_at < now() - interval '3 months' $sql$);
  PERFORM cron.schedule('purge-error-logs', '30 19 * * *',
    $sql$ DELETE FROM public.error_logs WHERE created_at < now() - interval '1 month' $sql$);
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'pg_cron unavailable — log purge falls back to lazy cleanup in app';
END $$;
