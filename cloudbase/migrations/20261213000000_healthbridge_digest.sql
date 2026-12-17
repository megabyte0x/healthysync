-- All STABLE functions below see the snapshot of the same calling statement.
-- Only the requested detail window and the daily groups cross the gateway.
CREATE INDEX healthbridge_records_page ON public.healthbridge_records(kind,start_at DESC,device_id,id);

CREATE FUNCTION public.healthbridge_digest(
 p_type text, p_from timestamptz, p_to timestamptz, p_limit integer, p_offset integer
) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 WITH pages AS MATERIALIZED (
   SELECT public.healthbridge_read_official('metric',p_type,NULL,p_from,p_to,p_limit,p_offset) AS m,
          public.healthbridge_read_official('workout',NULL,NULL,p_from,p_to,p_limit,p_offset) AS w,
          public.healthbridge_read_official('sync',NULL,NULL,p_from,p_to,p_limit,p_offset) AS s
 ), samples AS (
   SELECT (start_at AT TIME ZONE timezone)::date AS local_date, sample_type AS type,
          device_id, record->>'unit' AS unit, (record->>'value')::double precision AS value,
          coalesce(record#>>'{metadata,aggregation}' IN ('daily_sum','daily_average')
            AND left(id,-10)='healthkit:aggregate:' || sample_type || ':'
            AND right(id,10) ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$', false) AS daily
   FROM public.healthbridge_records
   WHERE kind='metric' AND (p_type IS NULL OR sample_type=p_type)
     AND (p_from IS NULL OR start_at>=p_from) AND (p_to IS NULL OR end_at<=p_to)
 ), ranked AS (
   -- As in summarize_metric_items, prefer aggregates only for the reporting device.
   SELECT *, bool_or(daily) OVER (PARTITION BY local_date,type,unit,device_id) AS has_daily
   FROM samples
 ), metrics AS (
   SELECT local_date,type,unit,count(*) AS sample_count,sum(value) AS total_value,
          avg(value) AS average_value,min(value) AS minimum_value,max(value) AS maximum_value
   FROM ranked WHERE daily OR NOT has_daily GROUP BY local_date,type,unit
 ), workouts AS (
   SELECT (start_at AT TIME ZONE timezone)::date AS local_date, sample_type AS activity_type,
          count(*) AS workout_count,sum((record->>'duration_seconds')::double precision)/60 AS duration_minutes,
          sum((record->>'distance_meters')::double precision)/1000 AS distance_km,
          sum((record->>'total_energy_kcal')::double precision) AS total_energy_kcal,
          sum((record->>'active_energy_kcal')::double precision) AS active_energy_kcal
   FROM public.healthbridge_records
   WHERE kind='workout' AND (p_from IS NULL OR start_at>=p_from) AND (p_to IS NULL OR end_at<=p_to)
   GROUP BY 1,2
 )
 SELECT jsonb_build_object(
   'metrics',m->'items','workouts',w->'items','syncs',s->'items',
   'page',jsonb_build_object('limit',p_limit,'offset',p_offset,'has_more',
     (m#>>'{page,has_more}')::boolean OR (w#>>'{page,has_more}')::boolean OR (s#>>'{page,has_more}')::boolean),
   'catalog',public.healthbridge_catalog(),
   'metric_daily_summaries',coalesce((SELECT jsonb_agg(metrics ORDER BY local_date,type,unit) FROM metrics),'[]'::jsonb),
   'workout_daily_summaries',coalesce((SELECT jsonb_agg(workouts ORDER BY local_date,activity_type) FROM workouts),'[]'::jsonb)
 ) FROM pages;
$$;
REVOKE ALL ON FUNCTION public.healthbridge_digest(text,timestamptz,timestamptz,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.healthbridge_digest(text,timestamptz,timestamptz,integer,integer) TO service_role;
