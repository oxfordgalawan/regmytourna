-- Incident response: lock down SECURITY DEFINER RPCs exposed to anon/authenticated.
-- Re-apply grants after any CREATE OR REPLACE on these functions.

CREATE SCHEMA IF NOT EXISTS private;

CREATE OR REPLACE FUNCTION private.require_service_role()
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
BEGIN
  IF coalesce(auth.jwt() ->> 'role', '') <> 'service_role' THEN
    RAISE EXCEPTION 'unauthorized';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION private.require_service_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION private.require_service_role() TO postgres, service_role;

CREATE OR REPLACE FUNCTION public.request_wallet_withdrawal(
  p_user_id UUID,
  p_amount_cents INTEGER,
  p_payout_method_id UUID,
  p_min_amount_cents INTEGER DEFAULT 10000
)
RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_method public.organizer_payout_methods%ROWTYPE;
  v_available INTEGER;
  v_request_id UUID;
  v_snapshot JSONB;
  v_uid UUID := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'unauthorized';
  END IF;

  IF v_uid IS DISTINCT FROM p_user_id THEN
    RAISE EXCEPTION 'unauthorized';
  END IF;

  IF p_amount_cents < p_min_amount_cents THEN
    RAISE EXCEPTION 'amount below minimum withdrawal';
  END IF;

  SELECT * INTO v_method
  FROM public.organizer_payout_methods
  WHERE id = p_payout_method_id AND user_id = p_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'payout method not found';
  END IF;

  INSERT INTO public.organizer_wallets (user_id, available_balance_cents, pending_withdrawal_cents, currency)
  VALUES (p_user_id, 0, 0, 'PHP')
  ON CONFLICT (user_id) DO NOTHING;

  SELECT available_balance_cents INTO v_available
  FROM public.organizer_wallets
  WHERE user_id = p_user_id
  FOR UPDATE;

  IF v_available IS NULL OR v_available < p_amount_cents THEN
    RAISE EXCEPTION 'insufficient balance';
  END IF;

  v_snapshot := jsonb_build_object(
    'label', v_method.label,
    'method_type', v_method.method_type,
    'account_name', v_method.account_name,
    'account_number', v_method.account_number,
    'bank_name', v_method.bank_name,
    'notes', v_method.notes
  );

  UPDATE public.organizer_wallets
  SET
    available_balance_cents = available_balance_cents - p_amount_cents,
    pending_withdrawal_cents = pending_withdrawal_cents + p_amount_cents
  WHERE user_id = p_user_id;

  INSERT INTO public.withdrawal_requests (
    user_id, amount_cents, currency, status, payout_method_id, payout_snapshot
  ) VALUES (
    p_user_id, p_amount_cents, 'PHP', 'pending', p_payout_method_id, v_snapshot
  )
  RETURNING id INTO v_request_id;

  INSERT INTO public.wallet_transactions (
    wallet_user_id, type, amount_cents, withdrawal_request_id, description, metadata
  ) VALUES (
    p_user_id, 'payout', -p_amount_cents, v_request_id,
    'Withdrawal request (pending approval)',
    jsonb_build_object('withdrawal_request_id', v_request_id, 'status', 'pending')
  );

  RETURN v_request_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.review_wallet_withdrawal(
  p_request_id UUID,
  p_action TEXT,
  p_admin_user_id UUID,
  p_note TEXT DEFAULT NULL
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_req public.withdrawal_requests%ROWTYPE;
BEGIN
  PERFORM private.require_service_role();

  IF p_action NOT IN ('approve', 'reject') THEN
    RAISE EXCEPTION 'invalid action';
  END IF;

  SELECT * INTO v_req FROM public.withdrawal_requests WHERE id = p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'request not found'; END IF;
  IF v_req.status <> 'pending' THEN RAISE EXCEPTION 'request already reviewed'; END IF;

  IF p_action = 'approve' THEN
    UPDATE public.organizer_wallets SET pending_withdrawal_cents = pending_withdrawal_cents - v_req.amount_cents WHERE user_id = v_req.user_id;
    UPDATE public.withdrawal_requests SET status = 'approved', reviewed_by = p_admin_user_id, reviewed_at = now(), admin_note = p_note WHERE id = p_request_id;
    UPDATE public.wallet_transactions SET description = 'Withdrawal approved', metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object('status', 'approved') WHERE withdrawal_request_id = p_request_id AND type = 'payout';
  ELSE
    UPDATE public.organizer_wallets SET available_balance_cents = available_balance_cents + v_req.amount_cents, pending_withdrawal_cents = pending_withdrawal_cents - v_req.amount_cents WHERE user_id = v_req.user_id;
    UPDATE public.withdrawal_requests SET status = 'rejected', reviewed_by = p_admin_user_id, reviewed_at = now(), admin_note = p_note WHERE id = p_request_id;
    UPDATE public.wallet_transactions SET description = 'Withdrawal rejected', metadata = COALESCE(metadata, '{}'::jsonb) || jsonb_build_object('status', 'rejected') WHERE withdrawal_request_id = p_request_id AND type = 'payout';
    INSERT INTO public.wallet_transactions (wallet_user_id, type, amount_cents, withdrawal_request_id, description, metadata)
    VALUES (v_req.user_id, 'adjustment', v_req.amount_cents, p_request_id, 'Withdrawal rejected — balance restored', jsonb_build_object('withdrawal_request_id', p_request_id, 'status', 'rejected'));
  END IF;
  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.adjust_organizer_wallet_balance(
  p_user_id UUID,
  p_amount_cents INTEGER,
  p_description TEXT,
  p_admin_user_id UUID,
  p_metadata JSONB DEFAULT '{}'::jsonb
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM private.require_service_role();

  IF p_amount_cents = 0 THEN
    RAISE EXCEPTION 'adjustment amount must be non-zero';
  END IF;

  IF p_description IS NULL OR length(trim(p_description)) < 12 THEN
    RAISE EXCEPTION 'description must explain the adjustment (at least 12 characters)';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'organizer not found';
  END IF;

  INSERT INTO public.organizer_wallets (user_id, available_balance_cents, currency)
  VALUES (p_user_id, 0, 'PHP')
  ON CONFLICT (user_id) DO NOTHING;

  UPDATE public.organizer_wallets
  SET available_balance_cents = available_balance_cents + p_amount_cents
  WHERE user_id = p_user_id;

  INSERT INTO public.wallet_transactions (
    wallet_user_id, type, amount_cents, description, metadata
  ) VALUES (
    p_user_id, 'adjustment', p_amount_cents, trim(p_description),
    COALESCE(p_metadata, '{}'::jsonb) || jsonb_build_object('admin_user_id', p_admin_user_id, 'adjusted_at', now())
  );

  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.auth_emails_for_users(p_ids uuid[])
RETURNS TABLE(id uuid, email text)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  PERFORM private.require_service_role();
  RETURN QUERY
    SELECT u.id, u.email::text FROM auth.users u WHERE u.id = ANY (p_ids);
END;
$$;

CREATE OR REPLACE FUNCTION public.auth_user_id_for_email(p_email text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_id uuid;
BEGIN
  PERFORM private.require_service_role();
  SELECT u.id INTO v_id FROM auth.users u WHERE lower(u.email) = lower(trim(p_email)) LIMIT 1;
  RETURN v_id;
END;
$$;

-- Service-role-only wallet / auth helpers
DO $$
DECLARE
  fn RECORD;
BEGIN
  FOR fn IN
    SELECT
      p.oid,
      n.nspname,
      p.proname,
      pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'auth_emails_for_users',
        'auth_user_id_for_email',
        'charge_cash_platform_fee',
        'credit_organizer_wallet',
        'reverse_payment_on_entry_removal',
        'adjust_organizer_wallet_balance',
        'review_wallet_withdrawal'
      )
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %I.%I(%s) FROM PUBLIC', fn.nspname, fn.proname, fn.args);
    EXECUTE format('REVOKE ALL ON FUNCTION %I.%I(%s) FROM anon', fn.nspname, fn.proname, fn.args);
    EXECUTE format('REVOKE ALL ON FUNCTION %I.%I(%s) FROM authenticated', fn.nspname, fn.proname, fn.args);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %I.%I(%s) TO service_role', fn.nspname, fn.proname, fn.args);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.request_wallet_withdrawal(UUID, INTEGER, UUID, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.request_wallet_withdrawal(UUID, INTEGER, UUID, INTEGER) FROM anon;
REVOKE ALL ON FUNCTION public.request_wallet_withdrawal(UUID, INTEGER, UUID, INTEGER) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.request_wallet_withdrawal(UUID, INTEGER, UUID, INTEGER) TO authenticated, service_role;

-- RLS helper RPCs: authenticated only (not anon)
DO $$
DECLARE
  fn RECORD;
BEGIN
  FOR fn IN
    SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'can_manage_registration',
        'user_plays_in_registration',
        'registration_in_tournament',
        'user_owns_registration',
        'is_tournament_organizer'
      )
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%I(%s) FROM PUBLIC', fn.proname, fn.args);
    EXECUTE format('REVOKE ALL ON FUNCTION public.%I(%s) FROM anon', fn.proname, fn.args);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%I(%s) TO authenticated, service_role', fn.proname, fn.args);
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM anon;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM authenticated;

-- Revoke sessions for compromised / probe accounts
DELETE FROM auth.sessions
WHERE user_id IN (
  SELECT id FROM auth.users
  WHERE email IN ('r.aguilar2026@example.com', 'j.mercado.ph@gmail.com')
);

UPDATE auth.users
SET banned_until = '2099-01-01'::timestamptz
WHERE email = 'r.aguilar2026@example.com';

DELETE FROM auth.sessions
WHERE user_id = (SELECT id FROM auth.users WHERE email = 'neilandrewfuerzas@gmail.com' LIMIT 1);