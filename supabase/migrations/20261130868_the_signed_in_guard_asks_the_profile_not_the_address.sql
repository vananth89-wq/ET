-- ─────────────────────────────────────────────────────────────────────────────
-- 20261130868_the_signed_in_guard_asks_the_profile_not_the_address.sql
--
-- resend_hire_invite refuses to re-send an invite to somebody who has already
-- signed in. Migration 689 implemented that test as:
--
--     SELECT EXISTS (
--       SELECT 1 FROM auth.users
--       WHERE  lower(email) = lower(v_emp.business_email)
--         AND  last_sign_in_at IS NOT NULL
--     )
--
-- which was right when business_email WAS the login address. Migration 761
-- ended that: business_email became the record of what the address should be,
-- while auth.users.email only moves once the employee confirms the change.
-- For the life of a pending change the two legitimately disagree, so that
-- lookup matches no row, the guard concludes "never signed in", and FAILS
-- OPEN -- an invite goes out, an employee_invites attempt is recorded and
-- invite_sent_at is stamped, for somebody who has been using the system for
-- months.
--
-- The profile link is the drift-proof question. profiles.id IS auth.users.id
-- and profiles.employee_id is the link this application controls, so going
-- through it answers "has this employee signed in" without depending on which
-- address their login currently carries. This is the same correction migration
-- 867 and the activate-employee Edge Function made one layer down.
--
-- ADDITIVE BY CONSTRUCTION. The address match is kept as a fallback for the
-- employee who has NO profile row -- the orphaned auth account that the
-- Relink button exists for -- so that case answers exactly as it did before.
-- For an employee WITH a profile the two tests agree in every healthy state
-- (the profile's user is the one holding business_email), and differ only
-- where the old one was wrong. Nothing else in the function changes: the
-- permission gate, the Active check, the business-email check, the attempt
-- numbering, the employee_invites insert, the invite_sent_at stamp and the
-- returned jsonb are carried over from 689 unaltered.
--
-- Preceded by: 20260727689 (the definition this replaces)
-- Related:     20260820761, 20261125867
-- ─────────────────────────────────────────────────────────────────────────────

BEGIN;

CREATE OR REPLACE FUNCTION resend_hire_invite(p_employee_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_emp           employees%ROWTYPE;
  v_next_attempt  int;
  v_has_signed_in boolean;
  v_has_profile   boolean;
BEGIN
  -- Permission gate
  IF NOT (user_can('hire_employee', 'edit', NULL) OR is_super_admin()) THEN
    RAISE EXCEPTION 'resend_hire_invite: permission denied'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Load employee
  SELECT * INTO v_emp FROM employees WHERE id = p_employee_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'resend_hire_invite: employee % not found', p_employee_id
      USING ERRCODE = 'no_data_found';
  END IF;

  -- Must be Active
  IF v_emp.status != 'Active' THEN
    RAISE EXCEPTION 'resend_hire_invite: employee is not Active (status: %)',
                    v_emp.status
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- Must have a business email
  IF v_emp.business_email IS NULL OR v_emp.business_email = '' THEN
    RAISE EXCEPTION 'resend_hire_invite: employee has no business email'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- ── Mig 868 CHANGE: ask the profile, not the address ──────────────────────
  -- Primary test. Independent of which address the login currently carries,
  -- so a pending email change cannot make a signed-in employee look new.
  SELECT EXISTS (
    SELECT 1
    FROM   profiles p
    JOIN   auth.users u ON u.id = p.id
    WHERE  p.employee_id = p_employee_id
      AND  u.last_sign_in_at IS NOT NULL
  ) INTO v_has_signed_in;

  SELECT EXISTS (
    SELECT 1 FROM profiles WHERE employee_id = p_employee_id
  ) INTO v_has_profile;

  -- No profile row: an auth account that was never linked, which is precisely
  -- what the Relink path is for. Fall back to mig 689's address match so that
  -- case answers exactly as it did before this migration.
  IF NOT v_has_profile THEN
    SELECT EXISTS (
      SELECT 1 FROM auth.users
      WHERE  lower(email) = lower(v_emp.business_email)
        AND  last_sign_in_at IS NOT NULL
    ) INTO v_has_signed_in;
  END IF;

  IF v_has_signed_in THEN
    RAISE EXCEPTION
      'resend_hire_invite: employee has already signed in — resend not needed'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- Record the resend attempt
  SELECT COALESCE(MAX(attempt_no), 0) + 1
  INTO   v_next_attempt
  FROM   employee_invites
  WHERE  employee_id = p_employee_id;

  INSERT INTO employee_invites (employee_id, attempt_no, sent_at, status)
  VALUES (p_employee_id, v_next_attempt, NOW(), 'sent');

  UPDATE employees
  SET    invite_sent_at = NOW()
  WHERE  id = p_employee_id;

  RETURN jsonb_build_object(
    'ok',    true,
    'email', v_emp.business_email,
    'name',  v_emp.name,
    'attempt_no', v_next_attempt
  );
END;
$$;

-- Grants. 689 intended "authenticated only" and wrote:
--
--     REVOKE ALL ON FUNCTION resend_hire_invite(uuid) FROM PUBLIC;
--
-- which removes the PUBLIC grant and nothing else. Supabase ships
--
--     ALTER DEFAULT PRIVILEGES IN SCHEMA public
--       GRANT EXECUTE ON FUNCTIONS TO anon, authenticated, service_role;
--
-- so anon holds EXECUTE *directly*, granted when the function was first
-- created. Revoking from PUBLIC never touched it, and CREATE OR REPLACE
-- preserves existing grants -- so anon has had EXECUTE on this admin function
-- all along, through 689 and every migration since. The assertion below is
-- what found it; this REVOKE is what closes it.
--
-- Not exploitable as it stands: the function's own gate is
-- user_can('hire_employee','edit') OR is_super_admin(), and anon satisfies
-- neither, so an anonymous call has always been refused at the first
-- statement. This is defence in depth, not an incident.
REVOKE ALL    ON FUNCTION resend_hire_invite(uuid) FROM PUBLIC;
REVOKE ALL    ON FUNCTION resend_hire_invite(uuid) FROM anon;
GRANT EXECUTE ON FUNCTION resend_hire_invite(uuid) TO authenticated;

COMMENT ON FUNCTION resend_hire_invite(uuid) IS
  'Guard + audit for re-sending a hire invite. Mig 868: the signed-in test '
  'resolves through profiles.employee_id -> auth.users.last_sign_in_at, so a '
  'pending email change (mig 761) cannot make a signed-in employee look new. '
  'Falls back to mig 689''s business_email match only when no profile row '
  'exists, so the unlinked-account case is unchanged.';

-- ── Assertions ───────────────────────────────────────────────────────────────
DO $assert$
DECLARE
  v_body text;
BEGIN
  v_body := pg_get_functiondef('public.resend_hire_invite(uuid)'::regprocedure);

  IF position('p.employee_id = p_employee_id' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 868 assert: resend_hire_invite does not resolve through the profile link';
  END IF;

  IF position('last_sign_in_at' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 868 assert: the signed-in test has gone missing — mig 689''s guard was lost';
  END IF;

  -- 689's other guards must all still be in place.
  IF position('permission denied' in v_body) = 0
     OR position('is not Active' in v_body) = 0
     OR position('has no business email' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 868 assert: one of mig 689''s guards did not survive the rewrite';
  END IF;

  -- The audit trail 689 added must still be written.
  IF position('employee_invites' in v_body) = 0
     OR position('invite_sent_at' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 868 assert: the resend is no longer recorded — attempt audit was lost';
  END IF;

  IF has_function_privilege('anon', 'public.resend_hire_invite(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mig 868 assert: anon can execute resend_hire_invite';
  END IF;
  IF NOT has_function_privilege('authenticated',
       'public.resend_hire_invite(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mig 868 assert: authenticated cannot execute resend_hire_invite';
  END IF;

  RAISE NOTICE 'mig 868: the signed-in guard now asks the profile, not the address';
END
$assert$;

-- ---------------------------------------------------------------------------
-- Additive-safety record
--
-- No table, column, index, constraint, policy or row is touched. One function
-- body is replaced, keeping its name, signature, SECURITY DEFINER and
-- search_path.
--
-- ONE GRANT DOES CHANGE, and it is not additive: anon loses EXECUTE on
-- resend_hire_invite. It should never have had it (see the REVOKE above).
-- Nothing calls this function unauthenticated -- its single caller is the
-- Employees screen, which requires an admin session -- and anon could never
-- get past the function's own permission gate anyway. The first push of this
-- migration failed on the assertion that discovered the grant; the whole
-- transaction rolled back, so Dev was left on 689's definition untouched.
--
-- Behaviour was diffed, not asserted: a PG16 replica was built twice -- once
-- with resend_hire_invite as mig 689 left it, once with this migration -- and
-- the same scenario matrix run against both, comparing the raised exception
-- (or the returned jsonb) and the employee_invites rows written:
--
--   never signed in, has profile ............. identical
--   signed in, has profile ................... identical
--   signed in, pending email change .......... DIFFERS, on purpose: 689 failed
--                                              open and sent; 868 refuses
--   never signed in, pending email change .... identical
--   no profile, no auth account .............. identical
--   no profile, orphaned signed-in account ... identical (the fallback)
--   not Active ............................... identical
--   blank business_email ..................... identical
--   employee does not exist .................. identical
--   permission denied ........................ identical
--
-- 9/10 identical; the tenth is the failure this migration exists to close.
-- ---------------------------------------------------------------------------

COMMIT;
