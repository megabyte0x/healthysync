-- Replaces the original proposal RPC in place for existing deployments.
CREATE OR REPLACE FUNCTION public.healthbridge_ingest(p_batch jsonb,p_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE
 v_device text := p_batch->>'device_id'; v_export uuid := (p_batch->>'export_id')::uuid;
 v_old_hash text; v_item jsonb; v_kind text; v_existing boolean;
 v_duplicates integer := 0; v_deleted integer := 0; v_rows integer;
 v_count integer := jsonb_array_length(coalesce(p_batch->'metrics','[]'::jsonb)) + jsonb_array_length(coalesce(p_batch->'workouts','[]'::jsonb));
BEGIN
 IF length(v_device) NOT BETWEEN 1 AND 128 OR length(p_hash)<>64 OR v_count>1000 THEN
   RAISE EXCEPTION 'Invalid health batch' USING ERRCODE='22023';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('healthbridge:' || v_device,0));
 SELECT body_hash INTO v_old_hash FROM public.healthbridge_batches WHERE device_id=v_device AND export_id=v_export;
 IF FOUND THEN
   IF v_old_hash<>p_hash THEN RAISE EXCEPTION 'Export ID reused with different content' USING ERRCODE='23505'; END IF;
   RETURN jsonb_build_object('ok',true,'received',v_count,'duplicates',v_count,'deleted',0);
 END IF;
 INSERT INTO public.healthbridge_batches(device_id,export_id,body_hash,generated_at,timezone,source,schema_version,date_range,metric_count,workout_count)
 VALUES(v_device,v_export,p_hash,(p_batch->>'generated_at')::timestamptz,p_batch->>'timezone',p_batch->>'source',(p_batch->>'schema_version')::integer,p_batch->'date_range',jsonb_array_length(p_batch->'metrics'),jsonb_array_length(p_batch->'workouts'));
 FOR v_item IN SELECT value FROM jsonb_array_elements(coalesce(p_batch->'deletions','[]'::jsonb)) LOOP
   INSERT INTO public.healthbridge_deletions(device_id,kind,id) VALUES(v_device,v_item->>'kind',v_item->>'id') ON CONFLICT DO NOTHING;
   DELETE FROM public.healthbridge_records WHERE device_id=v_device AND kind=v_item->>'kind' AND id=v_item->>'id';
   GET DIAGNOSTICS v_rows = ROW_COUNT; v_deleted:=v_deleted+v_rows;
 END LOOP;
 FOREACH v_kind IN ARRAY ARRAY['metric','workout'] LOOP
   FOR v_item IN SELECT value FROM jsonb_array_elements(p_batch->(CASE WHEN v_kind='metric' THEN 'metrics' ELSE 'workouts' END)) LOOP
     IF EXISTS(SELECT 1 FROM public.healthbridge_deletions WHERE device_id=v_device AND kind=v_kind AND id=v_item->>'id') THEN
       v_duplicates:=v_duplicates+1; CONTINUE;
     END IF;
     -- The device lock serializes this existence check with all ingest writes.
     SELECT EXISTS(SELECT 1 FROM public.healthbridge_records
       WHERE device_id=v_device AND kind=v_kind AND id=v_item->>'id') INTO v_existing;
     INSERT INTO public.healthbridge_records(device_id,kind,id,sample_type,start_at,end_at,timezone,record,export_id)
     VALUES(v_device,v_kind,v_item->>'id',coalesce(v_item->>'type',v_item->>'activity_type'),(v_item->>'start_at')::timestamptz,(v_item->>'end_at')::timestamptz,p_batch->>'timezone',v_item,v_export)
     ON CONFLICT (device_id,kind,id) DO UPDATE SET
       sample_type=excluded.sample_type, start_at=excluded.start_at, end_at=excluded.end_at,
       timezone=excluded.timezone, record=excluded.record, export_id=excluded.export_id;
     IF v_existing THEN v_duplicates:=v_duplicates+1; END IF;
   END LOOP;
 END LOOP;
 RETURN jsonb_build_object('ok',true,'received',v_count,'duplicates',v_duplicates,'deleted',v_deleted);
END $$;

REVOKE ALL ON FUNCTION public.healthbridge_ingest(jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.healthbridge_ingest(jsonb,text) TO service_role;
