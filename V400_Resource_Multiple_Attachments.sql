BEGIN;

ALTER TABLE public.staff_board_posts
  ADD COLUMN IF NOT EXISTS resource_extra_files jsonb NOT NULL DEFAULT '[]'::jsonb;

ALTER TABLE public.staff_board_posts
  DROP CONSTRAINT IF EXISTS staff_board_resource_extra_files_check;
ALTER TABLE public.staff_board_posts
  ADD CONSTRAINT staff_board_resource_extra_files_check CHECK (
    jsonb_typeof(resource_extra_files) = 'array'
    AND (kind = 'resource' OR resource_extra_files = '[]'::jsonb)
  );

CREATE INDEX IF NOT EXISTS staff_board_resource_extra_files_idx
  ON public.staff_board_posts USING gin (resource_extra_files jsonb_path_ops)
  WHERE kind = 'resource';

CREATE OR REPLACE FUNCTION public.staff_board_validate_resource_files()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  attachment jsonb;
  attachment_path text;
  attachment_size bigint;
  seen_paths text[];
BEGIN
  IF NEW.kind <> 'resource' OR NEW.resource_extra_files = '[]'::jsonb THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.resource_extra_files = OLD.resource_extra_files
     AND NEW.file_path IS NOT DISTINCT FROM OLD.file_path THEN
    RETURN NEW;
  END IF;

  seen_paths := ARRAY[NEW.file_path];
  FOR attachment IN SELECT value FROM jsonb_array_elements(NEW.resource_extra_files)
  LOOP
    attachment_path := attachment->>'file_path';
    IF jsonb_typeof(attachment) IS DISTINCT FROM 'object'
       OR jsonb_typeof(attachment->'file_path') IS DISTINCT FROM 'string'
       OR jsonb_typeof(attachment->'file_name') IS DISTINCT FROM 'string'
       OR nullif(btrim(attachment->>'file_name'), '') IS NULL
       OR jsonb_typeof(attachment->'file_size') IS DISTINCT FROM 'number'
       OR coalesce(attachment->>'file_size', '') !~ '^[0-9]{1,8}$'
       OR auth.uid() IS NULL
       OR split_part(attachment_path, '/', 1) IS DISTINCT FROM 'resource'
       OR split_part(attachment_path, '/', 2) IS DISTINCT FROM auth.uid()::text
       OR attachment_path = ANY(seen_paths) THEN
      RAISE EXCEPTION 'Invalid resource attachment.';
    END IF;

    attachment_size := (attachment->>'file_size')::bigint;
    IF attachment_size NOT BETWEEN 1 AND 20971520 OR NOT EXISTS (
      SELECT 1 FROM storage.objects o
      WHERE o.bucket_id = 'staff-board-files' AND o.name = attachment_path
        AND (o.metadata->>'size')::bigint = attachment_size
    ) THEN
      RAISE EXCEPTION 'Resource attachment upload could not be verified.';
    END IF;
    seen_paths := array_append(seen_paths, attachment_path);
  END LOOP;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.staff_board_validate_resource_files() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS staff_board_validate_resource_files ON public.staff_board_posts;
CREATE TRIGGER staff_board_validate_resource_files
  BEFORE INSERT OR UPDATE OF resource_extra_files, file_path ON public.staff_board_posts
  FOR EACH ROW EXECUTE FUNCTION public.staff_board_validate_resource_files();

DROP POLICY IF EXISTS board_resource_extra_file_read ON storage.objects;
CREATE POLICY board_resource_extra_file_read ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'staff-board-files'
    AND public.staff_board_can('resource', 'view')
    AND EXISTS (
      SELECT 1 FROM public.staff_board_posts b
      WHERE b.kind = 'resource'
        AND b.resource_extra_files @> jsonb_build_array(jsonb_build_object('file_path', objects.name))
    )
  );

CREATE OR REPLACE FUNCTION public.staff_board_resource_extra_file_linked(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.staff_board_posts b
    WHERE b.kind = 'resource'
      AND b.resource_extra_files @> jsonb_build_array(jsonb_build_object('file_path', p_path))
  );
$$;

REVOKE ALL ON FUNCTION public.staff_board_resource_extra_file_linked(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.staff_board_resource_extra_file_linked(text) TO authenticated;

DROP POLICY IF EXISTS board_resource_extra_file_remove_guard ON storage.objects;
CREATE POLICY board_resource_extra_file_remove_guard ON storage.objects AS RESTRICTIVE
  FOR DELETE TO authenticated
  USING (
    bucket_id <> 'staff-board-files'
    OR split_part(name, '/', 1) <> 'resource'
    OR NOT public.staff_board_resource_extra_file_linked(name)
  );

NOTIFY pgrst, 'reload schema';

COMMIT;
