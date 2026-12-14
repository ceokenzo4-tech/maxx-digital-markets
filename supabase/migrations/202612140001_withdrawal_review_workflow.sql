-- Adds review-only states while leaving withdrawal_requests.status pending
-- until the existing admin_process_withdrawal function performs the financial
-- approval or rejection.
ALTER TABLE public.withdrawal_requests
  ADD COLUMN IF NOT EXISTS review_status text;

GRANT SELECT (review_status) ON public.withdrawal_requests TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_update_withdrawal_status(
  p_withdrawal_id bigint,
  p_status text,
  p_admin_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_request public.withdrawal_requests%ROWTYPE;
  v_current_status text;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Administrator access required.' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_request
  FROM public.withdrawal_requests
  WHERE id = p_withdrawal_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Withdrawal request not found.' USING ERRCODE = 'P0002';
  END IF;

  v_current_status := lower(coalesce(v_request.review_status, v_request.status, 'pending'));

  IF p_status = 'under_review' THEN
    IF v_current_status <> 'pending' OR lower(coalesce(v_request.status, 'pending')) <> 'pending' THEN
      RAISE EXCEPTION 'Only pending withdrawals can move to under review.' USING ERRCODE = '22023';
    END IF;
    UPDATE public.withdrawal_requests
    SET review_status = 'under_review',
        admin_note = coalesce(nullif(btrim(p_admin_note), ''), admin_note)
    WHERE id = p_withdrawal_id;

    INSERT INTO public.withdrawal_audit_logs
      (withdrawal_id, actor_id, action, previous_status, new_status, admin_note, details)
    VALUES
      (p_withdrawal_id, auth.uid(), 'status_changed', v_current_status, 'under_review',
       nullif(btrim(p_admin_note), ''), jsonb_build_object('workflow', 'withdrawal_review'));

    RETURN jsonb_build_object('id', p_withdrawal_id, 'status', 'under_review');
  END IF;

  IF p_status = 'processing' THEN
    IF v_current_status <> 'under_review' OR lower(coalesce(v_request.status, 'pending')) <> 'pending' THEN
      RAISE EXCEPTION 'Only withdrawals under review can move to processing.' USING ERRCODE = '22023';
    END IF;
    UPDATE public.withdrawal_requests
    SET review_status = 'processing',
        admin_note = coalesce(nullif(btrim(p_admin_note), ''), admin_note)
    WHERE id = p_withdrawal_id;

    INSERT INTO public.withdrawal_audit_logs
      (withdrawal_id, actor_id, action, previous_status, new_status, admin_note, details)
    VALUES
      (p_withdrawal_id, auth.uid(), 'status_changed', v_current_status, 'processing',
       nullif(btrim(p_admin_note), ''), jsonb_build_object('workflow', 'withdrawal_review'));

    RETURN jsonb_build_object('id', p_withdrawal_id, 'status', 'processing');
  END IF;

  IF p_status IN ('approved', 'rejected') THEN
    IF v_current_status NOT IN ('processing', 'under_review', 'pending')
       OR (p_status = 'approved' AND v_current_status <> 'processing') THEN
      RAISE EXCEPTION 'Withdrawal is not eligible for this final action.' USING ERRCODE = '22023';
    END IF;

    -- Keep the existing server-side balance and audit logic for final decisions.
    PERFORM public.admin_process_withdrawal(
      p_withdrawal_id,
      p_status,
      coalesce(nullif(btrim(p_admin_note), ''), 'Withdrawal ' || p_status || ' by administrator.')
    );

    SELECT * INTO v_request
    FROM public.withdrawal_requests
    WHERE id = p_withdrawal_id;
    IF lower(coalesce(v_request.status, '')) <> p_status THEN
      RAISE EXCEPTION 'The existing withdrawal processor did not complete the requested decision.' USING ERRCODE = 'P0001';
    END IF;

    UPDATE public.withdrawal_requests
    SET review_status = NULL
    WHERE id = p_withdrawal_id;

    RETURN jsonb_build_object('id', p_withdrawal_id, 'status', p_status);
  END IF;

  RAISE EXCEPTION 'Invalid withdrawal status.' USING ERRCODE = '22023';
END;
$$;

REVOKE ALL ON FUNCTION public.admin_update_withdrawal_status(bigint, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_update_withdrawal_status(bigint, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
