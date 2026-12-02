-- Doable baseline. Creates the planner schema on a fresh Supabase database.

CREATE SCHEMA doable;

REVOKE ALL ON SCHEMA doable FROM public, anon;

GRANT usage ON SCHEMA doable TO authenticated;

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA extensions;

-- Category validation, storage, and indexes.

CREATE FUNCTION doable.is_valid_category_details(name text, color text, icon text)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  STRICT
  SET search_path = ''
  AS $$
  SELECT length(btrim(name)) BETWEEN 1 AND 40
    AND color IN ('sage', 'sky', 'sand', 'lavender', 'rose', 'teal', 'peach', 'indigo', 'amber', 'slate')
    AND length(btrim(icon)) BETWEEN 1 AND 80;
$$;

REVOKE ALL ON FUNCTION doable.is_valid_category_details(text, text, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION doable.is_valid_category_details(text, text, text) TO authenticated;

CREATE FUNCTION doable.is_valid_categories(categories jsonb)
  RETURNS boolean
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path = ''
  AS $$
DECLARE
  category jsonb;
  category_id uuid;
  seen uuid[] := '{}';
BEGIN
  IF categories IS NULL OR jsonb_typeof(categories) <> 'array' THEN
    RETURN FALSE;
  END IF;
  IF jsonb_array_length(categories) NOT BETWEEN 1 AND 8 THEN
    RETURN FALSE;
  END IF;

  FOR category IN SELECT value FROM jsonb_array_elements(categories) LOOP
    IF jsonb_typeof(category) IS DISTINCT FROM 'object'
      OR jsonb_typeof(category -> 'id') IS DISTINCT FROM 'string'
      OR jsonb_typeof(category -> 'name') IS DISTINCT FROM 'string'
      OR jsonb_typeof(category -> 'color') IS DISTINCT FROM 'string'
      OR jsonb_typeof(category -> 'icon') IS DISTINCT FROM 'string'
      OR category - ARRAY['id', 'name', 'color', 'icon'] <> '{}'::jsonb THEN
      RETURN FALSE;
    END IF;

    category_id := (category ->> 'id')::uuid;
    IF category_id = ANY (seen) OR NOT doable.is_valid_category_details(
      category ->> 'name', category ->> 'color', category ->> 'icon'
    ) THEN
      RETURN FALSE;
    END IF;
    seen := array_append(seen, category_id);
  END LOOP;

  RETURN TRUE;
EXCEPTION
  WHEN invalid_text_representation THEN
    RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION doable.is_valid_categories(jsonb) FROM public, anon;

GRANT EXECUTE ON FUNCTION doable.is_valid_categories(jsonb) TO authenticated;

CREATE TABLE doable.planner_settings(
  owner_id uuid PRIMARY KEY DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  timezone text NOT NULL DEFAULT 'Africa/Lagos',
  target_minutes integer NOT NULL DEFAULT 480 CHECK (target_minutes BETWEEN 15 AND 1440 AND target_minutes % 15 = 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE doable.task_categories (
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  id uuid NOT NULL,
  name text NOT NULL,
  color text NOT NULL,
  icon text NOT NULL,
  sort_order smallint,
  archived_at timestamptz,
  PRIMARY KEY (owner_id, id),
  CONSTRAINT task_categories_sort_order_check CHECK (
    (archived_at IS NULL AND sort_order IS NOT NULL AND sort_order BETWEEN 1 AND 8)
    OR (archived_at IS NOT NULL AND sort_order IS NULL)
  ),
  CONSTRAINT task_categories_owner_sort_order_key UNIQUE (owner_id, sort_order) DEFERRABLE INITIALLY DEFERRED,
  CONSTRAINT task_categories_details_check CHECK (doable.is_valid_category_details(name, color, icon))
);

CREATE TABLE doable.daily_plans(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  date date NOT NULL,
  timezone text NOT NULL DEFAULT 'Africa/Lagos',
  target_minutes integer NOT NULL DEFAULT 480 CHECK (target_minutes BETWEEN 15 AND 1440 AND target_minutes % 15 = 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (owner_id, date),
  UNIQUE (owner_id, id)
);

CREATE TABLE doable.scheduled_tasks(
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_id uuid NOT NULL DEFAULT auth.uid() REFERENCES auth.users(id) ON DELETE CASCADE,
  plan_id uuid NOT NULL,
  category_id uuid NOT NULL,
  title text NOT NULL CHECK (length(btrim(title)) BETWEEN 1 AND 200),
  notes text NOT NULL DEFAULT '',
  start_time time NOT NULL,
  scheduled_during tstzrange NOT NULL,
  duration_minutes integer NOT NULL CHECK (duration_minutes BETWEEN 15 AND 240 AND duration_minutes % 15 = 0),
  status text NOT NULL DEFAULT 'planned' CHECK (status IN ('planned', 'in_progress', 'completed', 'skipped')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (owner_id, plan_id) REFERENCES doable.daily_plans(owner_id, id) ON DELETE CASCADE,
  CONSTRAINT scheduled_tasks_category_fk FOREIGN KEY (owner_id, category_id) REFERENCES doable.task_categories (owner_id, id)
);

ALTER TABLE doable.scheduled_tasks
  ADD CONSTRAINT schedule_tasks_no_overlap
  EXCLUDE USING gist (owner_id WITH =, scheduled_during WITH &&);

CREATE INDEX scheduled_tasks_plan_idx ON doable.scheduled_tasks(owner_id, plan_id, start_time, id);

CREATE INDEX scheduled_tasks_category_idx ON doable.scheduled_tasks (owner_id, category_id);

-- Write guards and owner access.

CREATE FUNCTION doable.prepare_row()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path = ''
  AS $$
BEGIN
  NEW.updated_at := now();
  IF tg_table_name IN('planner_settings', 'daily_plans') THEN
    IF NOT EXISTS(
      SELECT
        1
      FROM
        pg_catalog.pg_timezone_names
      WHERE
        name = NEW.timezone) THEN
    RAISE EXCEPTION 'Unknown planner timezone'
      USING errcode = '23514';
  END IF;
END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION doable.prepare_row() FROM public, anon, authenticated;

-- Serialize task timing writes against date and timezone changes on the parent plan.
CREATE FUNCTION doable.prepare_scheduled_task_time()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path = ''
  AS $$
DECLARE
  plan_date date;
  plan_timezone text;
  local_start timestamp;
  task_start timestamptz;
BEGIN
  SELECT date, timezone
  INTO plan_date, plan_timezone
  FROM doable.daily_plans
  WHERE owner_id = NEW.owner_id AND id = NEW.plan_id
  FOR UPDATE;
  IF NOT found THEN
    RAISE EXCEPTION 'Plan does not exist or is not owned by the user'
      USING errcode = '23503';
  END IF;
  IF TG_OP = 'UPDATE' AND
    (NEW.plan_id, NEW.start_time, NEW.duration_minutes) IS NOT DISTINCT FROM
    (OLD.plan_id, OLD.start_time, OLD.duration_minutes) AND OLD.scheduled_during IS NOT NULL THEN
    NEW.scheduled_during := OLD.scheduled_during;
  ELSE
    local_start := plan_date + NEW.start_time;
    task_start := local_start AT TIME ZONE plan_timezone;
    IF NEW.start_time = time '24:00' OR task_start AT TIME ZONE plan_timezone <> local_start THEN
      RAISE EXCEPTION 'This start time does not exist on the selected day'
        USING errcode = '22007';
    END IF;
    IF task_start + make_interval(mins => NEW.duration_minutes) >
       ((plan_date + 1)::timestamp AT TIME ZONE plan_timezone) THEN
      RAISE EXCEPTION 'A task must end by midnight on its scheduled day'
        USING errcode = 'P2201';
    END IF;
    NEW.scheduled_during := tstzrange(task_start, task_start + make_interval(mins => NEW.duration_minutes), '[)');
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION doable.prepare_scheduled_task_time() FROM public, anon, authenticated;

CREATE FUNCTION doable.protect_plan_timing()
  RETURNS TRIGGER
  LANGUAGE plpgsql
  SET search_path = ''
  AS $$
BEGIN
  IF (NEW.date, NEW.timezone) IS DISTINCT FROM (OLD.date, OLD.timezone) AND EXISTS (
    SELECT 1 FROM doable.scheduled_tasks
    WHERE owner_id = OLD.owner_id AND plan_id = OLD.id
  ) THEN
    RAISE EXCEPTION 'Cannot change the date or timezone of a plan with scheduled tasks'
      USING errcode = '23514';
  END IF;
  RETURN new;
END;
$$;

REVOKE ALL ON FUNCTION doable.protect_plan_timing() FROM public, anon, authenticated;

CREATE TRIGGER scheduled_tasks_timing
  BEFORE INSERT OR UPDATE ON doable.scheduled_tasks
  FOR EACH ROW
  EXECUTE FUNCTION doable.prepare_scheduled_task_time();

CREATE TRIGGER daily_plans_timing
  BEFORE UPDATE OF date, timezone ON doable.daily_plans
  FOR EACH ROW
  EXECUTE FUNCTION doable.protect_plan_timing();

CREATE FUNCTION doable.enforce_account_start_date()
  RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
DECLARE
  plan_date date;
  plan_timezone text;
  account_start_date date;
BEGIN
  IF TG_TABLE_NAME = 'daily_plans' THEN
    plan_date := NEW.date;
    plan_timezone := NEW.timezone;
  ELSE
    SELECT date, timezone INTO STRICT plan_date, plan_timezone
    FROM doable.daily_plans
    WHERE owner_id = NEW.owner_id AND id = NEW.plan_id;
  END IF;

  SELECT (account.created_at AT TIME ZONE COALESCE(settings.timezone, plan_timezone))::date
  INTO STRICT account_start_date
  FROM auth.users AS account
  LEFT JOIN doable.planner_settings AS settings ON settings.owner_id = account.id
  WHERE account.id = NEW.owner_id;

  IF plan_date < account_start_date THEN
    RAISE EXCEPTION 'Planner dates cannot precede account creation'
      USING errcode = 'P2202';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION doable.enforce_account_start_date() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER signup_date
  BEFORE INSERT OR UPDATE ON doable.daily_plans
  FOR EACH ROW
  EXECUTE FUNCTION doable.enforce_account_start_date();

CREATE TRIGGER signup_date
  BEFORE INSERT OR UPDATE ON doable.scheduled_tasks
  FOR EACH ROW
  EXECUTE FUNCTION doable.enforce_account_start_date();

-- Serialize new category references against changes to planner defaults.
CREATE FUNCTION doable.require_active_task_category()
  RETURNS trigger
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF (NEW.owner_id, NEW.category_id) = (OLD.owner_id, OLD.category_id) THEN
      RETURN NEW;
    END IF;
  END IF;

  PERFORM 1 FROM auth.users WHERE id = NEW.owner_id FOR NO KEY UPDATE;

  IF NOT EXISTS (
    SELECT 1 FROM doable.task_categories
    WHERE (owner_id, id) = (NEW.owner_id, NEW.category_id) AND archived_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Choose an active task category' USING errcode = 'P2203';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION doable.require_active_task_category() FROM PUBLIC, anon, authenticated;

CREATE TRIGGER task_category_reference
  BEFORE INSERT OR UPDATE OF owner_id, category_id ON doable.scheduled_tasks
  FOR EACH ROW EXECUTE FUNCTION doable.require_active_task_category();

-- Explicit grants, RLS, and timestamps on every application table.
DO $$
DECLARE
  table_name text;
BEGIN
  foreach table_name IN ARRAY ARRAY['planner_settings', 'daily_plans', 'scheduled_tasks'] LOOP
    EXECUTE format('alter table doable.%I enable row level security', table_name);
    EXECUTE format('revoke all on table doable.%I from public, anon, authenticated', table_name);
    EXECUTE format('grant select on table doable.%I to authenticated', table_name);
    EXECUTE format('create policy owner_access on doable.%I for all to authenticated using (owner_id = (select auth.uid())) with check (owner_id = (select auth.uid()))', table_name);
    EXECUTE format('create trigger prepare_row before insert or update on doable.%I for each row execute function doable.prepare_row()', table_name);
  END LOOP;
END;
$$;

ALTER TABLE doable.task_categories ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON doable.task_categories FROM PUBLIC, anon, authenticated;
GRANT SELECT ON doable.task_categories TO authenticated;
CREATE POLICY owner_read ON doable.task_categories FOR SELECT TO authenticated
  USING (owner_id = (SELECT auth.uid()));

COMMENT ON TABLE doable.daily_plans IS 'Only persisted after customization or activity. Opening a day is read-only; missing days preview current defaults.';

COMMENT ON COLUMN doable.scheduled_tasks.notes IS 'Notes for this scheduled task.';

-- Planner reads.

CREATE FUNCTION doable.get_planner_defaults()
  RETURNS TABLE (timezone text, "targetMinutes" integer, categories jsonb)
  LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
  AS $$
  SELECT settings.timezone, settings.target_minutes, COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'id', category.id,
      'name', category.name,
      'color', category.color,
      'icon', category.icon,
      'archived', category.archived_at IS NOT NULL,
      'hasTasks', EXISTS (
        SELECT 1 FROM doable.scheduled_tasks AS task
        WHERE (task.owner_id, task.category_id) = (category.owner_id, category.id)
      )
    ) ORDER BY (category.archived_at IS NOT NULL),
      category.sort_order, category.name, category.id)
    FROM doable.task_categories AS category
    WHERE category.owner_id = settings.owner_id
  ), '[]'::jsonb)
  FROM doable.planner_settings AS settings
  WHERE settings.owner_id = (SELECT auth.uid());
$$;

REVOKE ALL ON FUNCTION doable.get_planner_defaults() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.get_planner_defaults() TO authenticated;

CREATE FUNCTION doable.get_plan_summary_by_month(p_month date)
  RETURNS TABLE ("daysPlanned" bigint, "targetsMet" bigint, "completedTasks" bigint, "daySummaries" jsonb)
  LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
  AS $$
  WITH bounds AS (
    SELECT date_trunc('month', p_month::timestamp)::date AS first_day
  ), day AS (
    SELECT plan.date, plan.target_minutes,
           COALESCE(sum(task.duration_minutes) FILTER (WHERE task.status <> 'skipped'), 0) AS planned_minutes,
           COALESCE(sum(task.duration_minutes) FILTER (WHERE task.status = 'completed'), 0) AS completed_minutes,
           count(*) FILTER (WHERE task.status = 'completed') AS completed_tasks
    FROM doable.daily_plans plan
    CROSS JOIN bounds
    LEFT JOIN doable.scheduled_tasks task
      ON task.owner_id = plan.owner_id AND task.plan_id = plan.id
    WHERE plan.owner_id = (SELECT auth.uid())
      AND plan.date >= bounds.first_day
      AND plan.date < bounds.first_day + interval '1 month'
    GROUP BY plan.date, plan.target_minutes
  )
  SELECT count(*) FILTER (WHERE day.planned_minutes > 0),
         count(*) FILTER (WHERE day.completed_minutes >= day.target_minutes),
         COALESCE(sum(day.completed_tasks), 0)::bigint,
         COALESCE(jsonb_agg(jsonb_build_object(
           'date', day.date,
           'targetMinutes', day.target_minutes,
           'plannedMinutes', day.planned_minutes,
           'completedMinutes', day.completed_minutes
         ) ORDER BY day.date), '[]'::jsonb)
  FROM day;
$$;

REVOKE ALL ON FUNCTION doable.get_plan_summary_by_month(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.get_plan_summary_by_month(date) TO authenticated;

CREATE FUNCTION doable.get_daily_schedule(p_date date)
  RETURNS TABLE (plan jsonb, tasks jsonb)
  LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
  AS $$
  SELECT jsonb_build_object(
           'id', saved.id,
           'date', saved.date,
           'timezone', saved.timezone,
           'targetMinutes', saved.target_minutes
         ),
         COALESCE((
           SELECT jsonb_agg(jsonb_build_object(
             'id', task.id,
             'title', task.title,
             'notes', task.notes,
             'category', jsonb_build_object(
               'id', category.id,
               'name', category.name,
               'color', category.color,
               'icon', category.icon
             ),
             'startTime', to_char(lower(task.scheduled_during) AT TIME ZONE saved.timezone, 'HH24:MI'),
             'endTime', CASE
               WHEN upper(task.scheduled_during) = ((saved.date + 1)::timestamp AT TIME ZONE saved.timezone) THEN '24:00'
               WHEN (upper(task.scheduled_during) AT TIME ZONE saved.timezone)::date > saved.date
                 THEN to_char(upper(task.scheduled_during) AT TIME ZONE saved.timezone, 'HH24:MI') || ' (next day)'
               ELSE to_char(upper(task.scheduled_during) AT TIME ZONE saved.timezone, 'HH24:MI')
             END,
             'startOffsetMinutes', extract(epoch FROM lower(task.scheduled_during) -
               (saved.date::timestamp AT TIME ZONE saved.timezone)) / 60,
             'durationMinutes', task.duration_minutes,
             'status', task.status
           ) ORDER BY lower(task.scheduled_during), task.id)
           FROM doable.scheduled_tasks task
           JOIN doable.task_categories AS category
             ON (category.owner_id, category.id) = (task.owner_id, task.category_id)
           WHERE task.owner_id = saved.owner_id AND task.plan_id = saved.id
         ), '[]'::jsonb)
  FROM doable.daily_plans saved
  WHERE saved.owner_id = (SELECT auth.uid()) AND saved.date = p_date;
$$;

REVOKE ALL ON FUNCTION doable.get_daily_schedule(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.get_daily_schedule(date) TO authenticated;

-- Planner writes.

CREATE FUNCTION doable.change_planner_defaults(
  p_timezone text, p_target_minutes integer, p_categories jsonb
)
  RETURNS doable.planner_settings
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
DECLARE
  owner_uuid uuid := auth.uid();
  saved doable.planner_settings;
BEGIN
  PERFORM 1 FROM auth.users WHERE id = owner_uuid FOR NO KEY UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Authentication required' USING errcode = '42501';
  END IF;
  IF NOT doable.is_valid_categories(p_categories) THEN
    RAISE EXCEPTION 'Invalid planner categories' USING errcode = '23514';
  END IF;

  INSERT INTO doable.task_categories (owner_id, id, name, color, icon, sort_order)
  SELECT owner_uuid, (category->>'id')::uuid, category->>'name', category->>'color',
    category->>'icon', position::smallint
  FROM jsonb_array_elements(p_categories) WITH ORDINALITY AS ordered(category, position)
  ON CONFLICT (owner_id, id) DO UPDATE
  SET name = EXCLUDED.name, color = EXCLUDED.color, icon = EXCLUDED.icon,
    sort_order = EXCLUDED.sort_order, archived_at = NULL;

  INSERT INTO doable.planner_settings (owner_id, timezone, target_minutes)
  VALUES (owner_uuid, p_timezone, p_target_minutes)
  ON CONFLICT (owner_id) DO UPDATE
  SET timezone = EXCLUDED.timezone, target_minutes = EXCLUDED.target_minutes
  RETURNING * INTO saved;

  WITH removed AS (
    SELECT id FROM doable.task_categories
    WHERE owner_id = owner_uuid AND archived_at IS NULL
    EXCEPT
    SELECT (category->>'id')::uuid FROM jsonb_array_elements(p_categories) AS category
  ), deleted AS (
    DELETE FROM doable.task_categories AS category
    USING removed
    WHERE (category.owner_id, category.id) = (owner_uuid, removed.id)
      AND NOT EXISTS (
        SELECT 1 FROM doable.scheduled_tasks AS task
        WHERE (task.owner_id, task.category_id) = (category.owner_id, category.id)
      )
    RETURNING category.id
  )
  UPDATE doable.task_categories AS category
  SET archived_at = now(), sort_order = NULL
  FROM removed
  WHERE (category.owner_id, category.id) = (owner_uuid, removed.id)
    AND NOT EXISTS (SELECT 1 FROM deleted WHERE deleted.id = category.id);

  RETURN saved;
END;
$$;

CREATE FUNCTION doable.add_scheduled_task(
  p_date date, p_category_id uuid, p_title text, p_notes text, p_start_time time, p_duration_minutes integer
) RETURNS void
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
DECLARE
  owner_uuid uuid := auth.uid();
  plan_uuid uuid;
BEGIN
  IF owner_uuid IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING errcode = '42501';
  END IF;
  IF p_duration_minutes IS NULL OR p_duration_minutes NOT BETWEEN 15 AND 240 OR p_duration_minutes % 15 <> 0 THEN
    RAISE EXCEPTION 'Choose a valid task duration' USING errcode = '22023';
  END IF;
  INSERT INTO doable.daily_plans(owner_id, date, timezone, target_minutes)
  SELECT owner_uuid, p_date, settings.timezone, settings.target_minutes
  FROM doable.planner_settings AS settings
  WHERE settings.owner_id = owner_uuid
  ON CONFLICT (owner_id, date) DO NOTHING;

  SELECT id INTO plan_uuid FROM doable.daily_plans WHERE owner_id = owner_uuid AND date = p_date;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Set up your planner before adding tasks' USING errcode = 'P0002';
  END IF;

  INSERT INTO doable.scheduled_tasks(owner_id, plan_id, category_id, title, notes, start_time, duration_minutes)
  VALUES (owner_uuid, plan_uuid, p_category_id, p_title, p_notes, p_start_time, p_duration_minutes);
END;
$$;

CREATE FUNCTION doable.edit_scheduled_task(
  p_id uuid, p_category_id uuid, p_title text, p_notes text, p_start_time time, p_duration_minutes integer
) RETURNS boolean
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
BEGIN
  UPDATE doable.scheduled_tasks AS task
  SET category_id = p_category_id,
      title = p_title,
      notes = p_notes,
      start_time = COALESCE(p_start_time, task.start_time),
      duration_minutes = p_duration_minutes
  WHERE task.owner_id = (SELECT auth.uid()) AND task.id = p_id;

  RETURN FOUND;
END;
$$;

CREATE FUNCTION doable.set_scheduled_task_completed(p_id uuid, p_completed boolean)
  RETURNS boolean
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
  AS $$
BEGIN
  UPDATE doable.scheduled_tasks AS task
  SET status = CASE p_completed WHEN true THEN 'completed' WHEN false THEN 'planned' END
  WHERE task.owner_id = (SELECT auth.uid()) AND task.id = p_id;

  RETURN FOUND;
END;
$$;

CREATE FUNCTION doable.delete_scheduled_task(p_id uuid)
  RETURNS void
  LANGUAGE sql SECURITY DEFINER SET search_path = ''
  AS $$
  DELETE FROM doable.scheduled_tasks AS task
  WHERE task.owner_id = (SELECT auth.uid()) AND task.id = p_id;
$$;

REVOKE ALL ON FUNCTION doable.change_planner_defaults(text, integer, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.change_planner_defaults(text, integer, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION doable.add_scheduled_task(date, uuid, text, text, time, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.add_scheduled_task(date, uuid, text, text, time, integer) TO authenticated;
REVOKE ALL ON FUNCTION doable.edit_scheduled_task(uuid, uuid, text, text, time, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.edit_scheduled_task(uuid, uuid, text, text, time, integer) TO authenticated;
REVOKE ALL ON FUNCTION doable.set_scheduled_task_completed(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.set_scheduled_task_completed(uuid, boolean) TO authenticated;
REVOKE ALL ON FUNCTION doable.delete_scheduled_task(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION doable.delete_scheduled_task(uuid) TO authenticated;
