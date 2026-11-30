-- Migration : 20261125867_a_stalled_email_change_can_be_seen_and_re_sent.sql
--
-- Purpose   : Make a stalled login-address change recoverable, and visible.
--
-- The gap this closes :
--   761 made business_email the system of record and had the trigger mint a
--   one-time token, store only its sha256, and post the raw token to
--   send-email-change-verification. That is right. What it left is a state with
--   no way out: if the post fails, or the mail never arrives, the raw token is
--   gone -- Postgres kept only the hash -- and the row sits `pending` until the
--   7-day expiry job notices.
--
--   The documented remedy, re-saving business_email, does not work. The
--   trigger's first test is
--     NEW.business_email IS NOT DISTINCT FROM OLD.business_email -> RETURN NEW
--   and by then the field already holds the new address, so saving it again is
--   a no-op. Recovery today means setting the address back, saving, setting it
--   forward, saving -- through a window where HR shows an address nobody can
--   sign in with. Nothing in src/ reads employee_email_changes, so none of this
--   is visible either.
--
-- Shape of the fix :
--   1. The mint-and-post body moves OUT of the trigger into
--      issue_employee_email_change(). The trigger keeps the "did it actually
--      change?" test and calls it. ONE copy of the payload, the headers and the
--      net.http_post call.
--   2. resend_employee_email_change() calls the same function, superseding the
--      dead request and minting a fresh token.
--   3. cancel_employee_email_change() abandons the request AND puts
--      business_email back to the address that actually signs in, so the record
--      stops disagreeing with the login.
--
--   Why one shared function and not a second copy: open-items records the same
--   shape as live debt from 865 -- trg_email_notification holds its own copy of
--   the payload and headers alongside send_notification_email(), they must agree
--   and nothing enforces it. Adding a third copy here would be that mistake,
--   deliberately, twice.
--
-- Base of the rewrite :
--   762, not 761. 762 is the NEWEST migration touching trg_employee_email_change
--   (761 -> 762; 759 is older and 761 folded it in). It fixed the pg_net call --
--   `net` not `extensions`, jsonb body with no ::text cast -- and that fix is
--   carried forward verbatim below. A CREATE OR REPLACE built from 761 would
--   revert it: the defect behind 734, 736 and 737. The assertion at the foot
--   proves net.http_post survived.
--
-- Safety :
--   Idempotent. CREATE OR REPLACE throughout, no anchored replace() whose anchor
--   could survive into its own replacement. Wrapped BEGIN/COMMIT so a failure
--   partway leaves nothing behind. Every UPDATE carries a WHERE (pg_safeupdate).
-- =============================================================================

BEGIN;

-- ── 1. The one copy of raise-and-send ────────────────────────────────────────
-- Returns the new change id, or NULL when there is nothing to raise: no login
-- yet (a Draft or un-activated hire -- activate-employee will create the auth
-- user from business_email when the time comes), or the address already IS the
-- login.
--
-- No permission check here. It is internal: the trigger runs as the row's
-- writer, and both RPCs below gate before calling it. EXECUTE is revoked from
-- every client role at the foot.

CREATE OR REPLACE FUNCTION public.issue_employee_email_change(
  p_employee_id  uuid,
  p_new_email    text,
  p_requested_by uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, net, extensions, auth
AS $fn$
DECLARE
  v_profile_id  uuid;
  v_auth_email  text;
  v_emp_name    text;
  v_token       text;
  v_change_id   uuid;
  v_expires     timestamptz := now() + interval '7 days';
  v_url         text;
  v_secret      text;
BEGIN
  -- The ONE deliberate behaviour change in this migration, named here so it is
  -- not a surprise. The old trigger tested only `IS NULL`, so blanking
  -- business_email raised a real change row to '' and posted a verification
  -- email to nobody. That row then sat 'pending' and -- via the partial unique
  -- index employee_email_changes_one_pending -- blocked the employee's next
  -- genuine change until someone cancelled it by hand, which until now was not
  -- possible from the UI. Refusing the blank is the correction. Everything the
  -- old trigger did for a non-blank address is unchanged; proved by the
  -- differential matrix in the comment at the foot of this file.
  IF p_new_email IS NULL OR btrim(p_new_email) = '' THEN
    IF p_new_email IS NOT NULL THEN
      RAISE WARNING 'employee % : business_email was blanked; no email change raised '
                    '(a blank address cannot be verified)', p_employee_id;
    END IF;
    RETURN NULL;
  END IF;

  SELECT p.id, u.email, e.name
  INTO   v_profile_id, v_auth_email, v_emp_name
  FROM   employees e
  JOIN   profiles p   ON p.employee_id = e.id
  JOIN   auth.users u ON u.id = p.id
  WHERE  e.id = p_employee_id
  LIMIT  1;

  -- No login to move.
  IF v_profile_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Already the login. An admin retyping the same address, or this flow's own
  -- confirmation writing business_email into line.
  IF lower(coalesce(v_auth_email, '')) = lower(p_new_email) THEN
    UPDATE employee_email_changes
    SET    status = 'superseded', resolved_at = now()
    WHERE  employee_id = p_employee_id AND status = 'pending';
    RETURN NULL;
  END IF;

  -- A newer request invalidates the older link.
  UPDATE employee_email_changes
  SET    status = 'superseded', resolved_at = now()
  WHERE  employee_id = p_employee_id AND status = 'pending';

  v_token := encode(gen_random_bytes(32), 'hex');

  INSERT INTO employee_email_changes
    (employee_id, profile_id, old_email, new_email, token_hash,
     requested_by, expires_at)
  VALUES
    (p_employee_id, v_profile_id, v_auth_email, p_new_email,
     encode(digest(v_token, 'sha256'), 'hex'),
     p_requested_by, v_expires)
  RETURNING id INTO v_change_id;

  SELECT value INTO v_url    FROM app_config WHERE key = 'supabase_functions_url';
  SELECT value INTO v_secret FROM app_config WHERE key = 'webhook_secret';

  IF v_url IS NULL OR v_url = '' THEN
    -- The row stands and can be re-sent; what must not happen is the edit
    -- succeeding while nobody is ever told the login did not move.
    UPDATE employee_email_changes
    SET    email_status = 'skipped',
           error_message = 'supabase_functions_url not configured in app_config'
    WHERE  id = v_change_id;
    RAISE WARNING
      'employee email change raised for % but no functions URL is configured — '
      'the verification email was not sent', p_new_email;
    RETURN v_change_id;
  END IF;

  -- From 762: net.http_post, and body as jsonb with no ::text cast.
  PERFORM net.http_post(
    url     := v_url || '/send-email-change-verification',
    headers := jsonb_build_object(
                 'Content-Type',     'application/json',
                 'x-webhook-secret', COALESCE(v_secret, '')
               ),
    body    := jsonb_build_object(
                 'change_id',     v_change_id,
                 'token',         v_token,
                 'employee_name', v_emp_name,
                 'old_email',     v_auth_email,
                 'new_email',     p_new_email,
                 'expires_at',    v_expires
               ),
    timeout_milliseconds := 5000
  );

  -- email_status is NOT written here. send-email-change-verification owns that
  -- column and writes 'sent' / 'failed' / 'skipped' once it knows. net.http_post
  -- only queues; claiming 'sent' at queue time would read as delivered for any
  -- request the function never answers -- the precise silent lie this migration
  -- exists to remove. NULL means "posted, no answer yet".

  RETURN v_change_id;
END
$fn$;

COMMENT ON FUNCTION public.issue_employee_email_change(uuid, text, uuid) IS
  'Raise a pending login-address change and post the one-time token to '
  'send-email-change-verification. The single copy of that payload: the trigger '
  'and resend_employee_email_change both call this. Internal — callers gate.';


-- ── 2. The trigger is now the test, not the work ─────────────────────────────

CREATE OR REPLACE FUNCTION public.trg_employee_email_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, net, extensions, auth
AS $fn$
BEGIN
  IF NEW.business_email IS NULL
     OR NEW.business_email IS NOT DISTINCT FROM OLD.business_email THEN
    RETURN NEW;
  END IF;

  PERFORM issue_employee_email_change(NEW.id, NEW.business_email, auth.uid());
  RETURN NEW;
END
$fn$;


-- ── 3. Re-send ───────────────────────────────────────────────────────────────
-- Gated on the permission that lets you set the address in the first place: if
-- you may change it, you may re-send the verification for it.

CREATE OR REPLACE FUNCTION public.resend_employee_email_change(p_employee_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, net, extensions, auth
AS $fn$
DECLARE
  v_email     text;
  v_change_id uuid;
  v_row       employee_email_changes%ROWTYPE;
BEGIN
  IF NOT user_can('employee_details', 'edit', p_employee_id) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'insufficient permissions');
  END IF;

  SELECT business_email INTO v_email FROM employees WHERE id = p_employee_id;

  IF v_email IS NULL OR btrim(v_email) = '' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'employee has no business_email');
  END IF;

  v_change_id := issue_employee_email_change(p_employee_id, v_email, auth.uid());

  IF v_change_id IS NULL THEN
    RETURN jsonb_build_object(
      'ok',     false,
      'reason', 'nothing to verify — business_email already matches the sign-in '
             || 'address, or this employee has no login yet'
    );
  END IF;

  SELECT * INTO v_row FROM employee_email_changes WHERE id = v_change_id;

  RETURN jsonb_build_object(
    'ok',            true,
    'change_id',     v_change_id,
    'new_email',     v_row.new_email,
    'old_email',     v_row.old_email,
    'expires_at',    v_row.expires_at,
    'email_status',  v_row.email_status,
    'error_message', v_row.error_message
  );
END
$fn$;


-- ── 4. Cancel ────────────────────────────────────────────────────────────────
-- Abandons the request and puts business_email back to the address that signs
-- in. Without that second half the record keeps showing an address nobody can
-- log in with, which is the state this migration exists to end.
--
-- The UPDATE re-fires the trigger, which sees NEW.business_email now equal to
-- the auth email and takes the "already the login" arm: supersede, return. One
-- level, no recursion.

CREATE OR REPLACE FUNCTION public.cancel_employee_email_change(p_employee_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, net, extensions, auth
AS $fn$
DECLARE
  v_pending    employee_email_changes%ROWTYPE;
  v_auth_email text;
BEGIN
  IF NOT user_can('employee_details', 'edit', p_employee_id) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'insufficient permissions');
  END IF;

  SELECT * INTO v_pending
  FROM   employee_email_changes
  WHERE  employee_id = p_employee_id AND status = 'pending'
  LIMIT  1;

  IF v_pending.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'no pending change');
  END IF;

  SELECT u.email INTO v_auth_email
  FROM   profiles p
  JOIN   auth.users u ON u.id = p.id
  WHERE  p.employee_id = p_employee_id
  LIMIT  1;

  UPDATE employee_email_changes
  SET    status = 'cancelled', resolved_at = now()
  WHERE  id = v_pending.id;

  IF v_auth_email IS NOT NULL THEN
    UPDATE employees
    SET    business_email = v_auth_email
    WHERE  id = p_employee_id
      AND  lower(coalesce(business_email, '')) IS DISTINCT FROM lower(v_auth_email);
  END IF;

  RETURN jsonb_build_object(
    'ok',                 true,
    'restored_to',        v_auth_email,
    'cancelled_change',   v_pending.id
  );
END
$fn$;


-- ── 5. Who may call what ─────────────────────────────────────────────────────

REVOKE ALL ON FUNCTION public.issue_employee_email_change(uuid, text, uuid)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.resend_employee_email_change(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resend_employee_email_change(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.cancel_employee_email_change(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_employee_email_change(uuid) TO authenticated;


-- ── 6. Assertions ────────────────────────────────────────────────────────────
-- Semantic, not prose: each tests a predicate that would be false if the thing
-- it names had gone wrong.

DO $assert$
DECLARE
  v_body text;
BEGIN
  -- The trigger still exists and still points at the right function.
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN   pg_class c ON c.oid = t.tgrelid
    WHERE  c.relname = 'employees'
      AND  t.tgname  = 'employees_business_email_change'
      AND  NOT t.tgisinternal
  ) THEN
    RAISE EXCEPTION 'mig 867 assert: trigger employees_business_email_change is not attached';
  END IF;

  -- 762 is not reverted: the post still resolves through net, with a jsonb body.
  v_body := pg_get_functiondef('public.issue_employee_email_change(uuid,text,uuid)'::regprocedure);
  IF position('net.http_post' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 867 assert: issue_employee_email_change does not call net.http_post — '
      'mig 762''s fix has been reverted';
  END IF;
  IF position(')::text,' in v_body) > 0 THEN
    RAISE EXCEPTION
      'mig 867 assert: a ::text cast survived into the http_post body — mig 762''s '
      'second fix has been reverted';
  END IF;

  -- The trigger body is now the test and the call, not a second copy of the work.
  v_body := pg_get_functiondef('public.trg_employee_email_change()'::regprocedure);
  IF position('net.http_post' in v_body) > 0 THEN
    RAISE EXCEPTION
      'mig 867 assert: trg_employee_email_change still contains its own http_post — '
      'the payload has not been collapsed onto issue_employee_email_change';
  END IF;
  IF position('issue_employee_email_change' in v_body) = 0 THEN
    RAISE EXCEPTION
      'mig 867 assert: trg_employee_email_change does not call issue_employee_email_change';
  END IF;

  -- The client roles can reach the two admin entry points and not the internal one.
  IF has_function_privilege('authenticated',
       'public.issue_employee_email_change(uuid,text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mig 867 assert: authenticated can execute the internal issue_ function';
  END IF;
  IF NOT has_function_privilege('authenticated',
       'public.resend_employee_email_change(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mig 867 assert: authenticated cannot execute resend_employee_email_change';
  END IF;
  IF NOT has_function_privilege('authenticated',
       'public.cancel_employee_email_change(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'mig 867 assert: authenticated cannot execute cancel_employee_email_change';
  END IF;

  RAISE NOTICE 'mig 867: a stalled email change can now be seen, re-sent and cancelled';
END
$assert$;

-- ---------------------------------------------------------------------------
-- Additive-safety record
--
-- Nothing pre-existing changes shape here: no table, column, index, constraint,
-- RLS policy, grant on an existing object, or row is touched. The migration
-- replaces two function bodies (trg_employee_email_change, which keeps the same
-- name, signature, SECURITY DEFINER and search_path, so the trigger attachment
-- is untouched) and adds three new functions with grants of their own.
--
-- email_status is deliberately NOT written at queue time. The Edge Function
-- send-email-change-verification owns that column.
--
-- Behaviour was diffed, not asserted. A PG16 replica of Dev's measured shape was
-- built twice -- once with the trigger exactly as mig 762 left it, once with 867
-- applied -- and the same ten-scenario matrix run against both, comparing the
-- employee_email_changes rows and the http_post payloads:
--
--   unchanged value ................... identical
--   set to NULL ....................... identical
--   genuine change .................... identical
--   back to the login, differing case . identical
--   two changes in a row (supersede) .. identical
--   employee with no login ............ identical
--   functions URL missing ............. identical
--   name + email in one UPDATE ........ identical
--   UPDATE of an unrelated column ..... identical
--   business_email set to '' .......... DIFFERS, on purpose; see the guard at
--                                       the head of issue_employee_email_change
--
-- 9/10 byte-identical; the tenth is the correction this migration exists to make.
-- ---------------------------------------------------------------------------

COMMIT;
