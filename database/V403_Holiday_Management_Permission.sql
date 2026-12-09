BEGIN;

ALTER TABLE public.pjt_profiles
  ADD COLUMN IF NOT EXISTS can_manage_staff_holidays boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.staff_can_manage_holidays()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.pjt_profiles p
    WHERE p.id = auth.uid()
      AND p.approved AND p.can_use_staff_portal AND p.can_manage_staff_holidays
  );
$$;

CREATE OR REPLACE FUNCTION public.staff_schedule_holiday_save(p_date date, p_name text, p_holiday boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NOT public.staff_can_manage_holidays() THEN
    RAISE EXCEPTION 'Holiday management permission is required.' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.staff_inspection_holidays(holiday_date, name, is_holiday, updated_by)
  VALUES (p_date, trim(p_name), p_holiday, auth.uid())
  ON CONFLICT (holiday_date) DO UPDATE
  SET name = excluded.name, is_holiday = excluded.is_holiday,
      updated_at = now(), updated_by = auth.uid();
  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.staff_schedule_holiday_delete(p_date date)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF NOT public.staff_can_manage_holidays() THEN
    RAISE EXCEPTION 'Holiday management permission is required.' USING ERRCODE = '42501';
  END IF;
  DELETE FROM public.staff_inspection_holidays WHERE holiday_date = p_date;
  RETURN jsonb_build_object('ok', true, 'deleted', found);
END;
$$;

CREATE OR REPLACE FUNCTION public.staff_user_admin_list_v403()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  staff_rows jsonb;
BEGIN
  IF NOT public.staff_can_manage_users() THEN
    RAISE EXCEPTION 'User management permission is required.' USING ERRCODE = '42501';
  END IF;
  staff_rows := public.staff_user_admin_list_v355();
  RETURN (
    SELECT coalesce(jsonb_agg(
      u.row_data || jsonb_build_object('can_manage_staff_holidays', p.can_manage_staff_holidays)
      ORDER BY u.position
    ), '[]'::jsonb)
    FROM jsonb_array_elements(staff_rows) WITH ORDINALITY AS u(row_data, position)
    JOIN public.pjt_profiles p ON p.id = (u.row_data->>'id')::uuid
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.staff_save_user_permissions_v403(p_user_id uuid, p_permissions jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  saved jsonb;
  holiday_permission boolean;
BEGIN
  IF NOT public.staff_can_manage_users() THEN
    RAISE EXCEPTION 'User management permission is required.' USING ERRCODE = '42501';
  END IF;
  IF p_permissions ? 'can_manage_staff_holidays' AND NOT public.staff_is_admin() THEN
    RAISE EXCEPTION 'Only a portal administrator can assign holiday management permission.' USING ERRCODE = '42501';
  END IF;

  saved := public.staff_save_user_permissions_v355(p_user_id, p_permissions - 'can_manage_staff_holidays');
  IF p_permissions ? 'can_manage_staff_holidays' THEN
    UPDATE public.pjt_profiles
    SET can_manage_staff_holidays = (p_permissions->>'can_manage_staff_holidays')::boolean
    WHERE id = p_user_id;
  END IF;
  SELECT p.can_manage_staff_holidays INTO holiday_permission
  FROM public.pjt_profiles p WHERE p.id = p_user_id;
  RETURN saved || jsonb_build_object('can_manage_staff_holidays', holiday_permission);
END;
$$;

REVOKE ALL ON FUNCTION public.staff_can_manage_holidays(),
  public.staff_schedule_holiday_save(date,text,boolean), public.staff_schedule_holiday_delete(date),
  public.staff_user_admin_list_v403(), public.staff_save_user_permissions_v403(uuid,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.staff_schedule_holiday_save(date,text,boolean),
  public.staff_schedule_holiday_delete(date), public.staff_user_admin_list_v403(),
  public.staff_save_user_permissions_v403(uuid,jsonb) TO authenticated;

NOTIFY pgrst, 'reload schema';

COMMIT;
