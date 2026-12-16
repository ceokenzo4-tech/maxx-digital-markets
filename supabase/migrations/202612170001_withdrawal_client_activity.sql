-- Expose only timestamped status events belonging to the signed-in user.
-- A security-definer function limits results to that user's own requests.
CREATE OR REPLACE FUNCTION public.get_my_withdrawal_activity(p_withdrawal_ids bigint[])
RETURNS TABLE (id text, withdrawal_id bigint, action text, previous_status text, new_status text, admin_note text, created_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT log.id::text, log.withdrawal_id, log.action, log.previous_status, log.new_status, log.admin_note, log.created_at
  FROM public.withdrawal_audit_logs AS log
  JOIN public.withdrawal_requests AS request ON request.id = log.withdrawal_id
  WHERE auth.uid() IS NOT NULL AND request.user_id = auth.uid()
    AND log.withdrawal_id = ANY(coalesce(p_withdrawal_ids, ARRAY[]::bigint[]))
    AND log.new_status IS NOT NULL
  ORDER BY log.created_at DESC LIMIT 500;
$$;
REVOKE ALL ON FUNCTION public.get_my_withdrawal_activity(bigint[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_my_withdrawal_activity(bigint[]) TO authenticated;
