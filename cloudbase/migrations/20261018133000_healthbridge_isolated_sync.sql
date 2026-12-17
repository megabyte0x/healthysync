-- Health Bridge only. Never alters existing application tables or schema-wide grants.
CREATE TABLE public.healthbridge_batches (
  device_id text NOT NULL, export_id uuid NOT NULL, body_hash text NOT NULL,
  generated_at timestamptz NOT NULL, received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  timezone text NOT NULL, source text NOT NULL, schema_version integer NOT NULL,
  date_range jsonb NOT NULL, metric_count integer NOT NULL, workout_count integer NOT NULL,
  PRIMARY KEY(device_id, export_id), CHECK (length(body_hash)=64)
);
CREATE TABLE public.healthbridge_records (
  device_id text NOT NULL, kind text NOT NULL CHECK(kind IN ('metric','workout')),
  id text NOT NULL, sample_type text NOT NULL, start_at timestamptz NOT NULL,
  end_at timestamptz NOT NULL, timezone text NOT NULL, record jsonb NOT NULL,
  export_id uuid NOT NULL, PRIMARY KEY(device_id,kind,id), CHECK(end_at >= start_at)
);
CREATE INDEX healthbridge_records_type_time ON public.healthbridge_records(kind,sample_type,start_at DESC,id,device_id);
CREATE TABLE public.healthbridge_deletions (
  device_id text NOT NULL, kind text NOT NULL CHECK(kind IN ('metric','workout')),
  id text NOT NULL, received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY(device_id,kind,id)
);
ALTER TABLE public.healthbridge_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.healthbridge_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.healthbridge_deletions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.healthbridge_batches,public.healthbridge_records,public.healthbridge_deletions FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE,DELETE ON public.healthbridge_batches,public.healthbridge_records,public.healthbridge_deletions TO service_role;

CREATE FUNCTION public.healthbridge_read(p_kind text,p_type text DEFAULT NULL,p_from timestamptz DEFAULT NULL,p_to timestamptz DEFAULT NULL,p_limit integer DEFAULT 100,p_offset integer DEFAULT 0) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v_items jsonb; v_total bigint;
BEGIN
 IF p_limit NOT BETWEEN 1 AND 500 OR p_offset<0 OR p_kind NOT IN ('metric','workout','sync') THEN
   RAISE EXCEPTION 'Invalid query' USING ERRCODE='22023';
 END IF;
 IF p_kind='sync' THEN
   SELECT count(*) INTO v_total FROM public.healthbridge_batches WHERE (p_from IS NULL OR received_at>=p_from) AND (p_to IS NULL OR received_at<p_to);
   SELECT coalesce(jsonb_agg(x.item ORDER BY x.received_at DESC,x.export_id),'[]'::jsonb) INTO v_items FROM (
     SELECT received_at,export_id,jsonb_build_object('device_id',device_id,'export_id',export_id,'generated_at',generated_at,'received_at',received_at,'timezone',timezone,'source',source,'schema_version',schema_version,'date_range_start',date_range->>'start','date_range_end',date_range->>'end','metrics_count',metric_count,'workouts_count',workout_count) item
     FROM public.healthbridge_batches WHERE (p_from IS NULL OR received_at>=p_from) AND (p_to IS NULL OR received_at<p_to)
     ORDER BY received_at DESC,export_id LIMIT p_limit OFFSET p_offset
   ) x;
 ELSE
   SELECT count(*) INTO v_total FROM public.healthbridge_records WHERE kind=p_kind AND (p_type IS NULL OR sample_type=p_type) AND (p_from IS NULL OR start_at>=p_from) AND (p_to IS NULL OR start_at<p_to);
   SELECT coalesce(jsonb_agg(x.item ORDER BY x.start_at DESC,x.id,x.device_id),'[]'::jsonb) INTO v_items FROM (
     SELECT start_at,id,device_id,record || jsonb_build_object('device_id',device_id,'export_id',export_id,'timezone',timezone,'local_date',(start_at AT TIME ZONE timezone)::date) item
     FROM public.healthbridge_records WHERE kind=p_kind AND (p_type IS NULL OR sample_type=p_type) AND (p_from IS NULL OR start_at>=p_from) AND (p_to IS NULL OR start_at<p_to)
     ORDER BY start_at DESC,id,device_id LIMIT p_limit OFFSET p_offset
   ) x;
 END IF;
 RETURN jsonb_build_object('items',v_items,'page',jsonb_build_object('limit',p_limit,'offset',p_offset,'has_more',v_total>p_offset+p_limit));
END $$;
REVOKE ALL ON FUNCTION public.healthbridge_read(text,text,timestamptz,timestamptz,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.healthbridge_read(text,text,timestamptz,timestamptz,integer,integer) TO service_role;
-- Rollback is deliberately not automatic: drop only these healthbridge_* objects after exporting their data.
