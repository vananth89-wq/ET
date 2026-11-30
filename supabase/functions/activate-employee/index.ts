/**
 * activate-employee
 *
 * Server-side employee activation. Replaces the client-side
 * `supabase.auth.signInWithOtp()` magic-link flow with a proper
 * password-recovery flow.
 *
 * Sequence:
 *   1. Verify caller JWT + permission (hire_employee.edit OR super admin)
 *   2. Load the employee
 *   3. Resolve their auth user by profiles.employee_id → getUserById.
 *      profiles.id IS auth.users.id, so this answers "do they have a login"
 *      without caring which address that login currently carries. Falls back
 *      to a full paginated email scan only when there is no profile row.
 *   4. Create auth.users row via admin API, but ONLY if steps 3 found nothing
 *      → handle_new_user trigger fires: creates profile, links to
 *        employee, grants ESS, stamps invite_accepted_at, marks
 *        employee_invites row as accepted
 *   5. Belt+suspenders: call link_profile_to_employee in case trigger
 *      is missing on target env (skipped when a profile row already linked)
 *   6. Generate a Supabase password-recovery link FOR THE LOGIN ADDRESS
 *   7. Email the link via Resend (uses the recovery template style —
 *      "Set your Prowess password", not "magic link")
 *   8. Return outcome, including whether business_email and the login
 *      currently disagree (an email change awaiting confirmation)
 *
 * Why not business_email: migration 761 made employees.business_email the
 * record of what the address SHOULD be, while auth.users.email only moves
 * once the employee confirms the change. The two legitimately disagree for
 * the life of a pending change, so business_email cannot be used to find or
 * to mail an existing login. It is used here for exactly two things: the
 * address to search for when no profile exists, and the address to create a
 * genuinely new account with.
 *
 * On failure: caller (client) should call mark_invite_failed RPC.
 *
 * Required secrets (set via `supabase secrets set`):
 *   RESEND_API_KEY             — Resend API key
 *   EMAIL_FROM                 — "Prowess HR <no-reply@..>"
 *   APP_BASE_URL               — Public URL for the app (dev.prowessapp.net, etc.)
 *   SUPABASE_URL               — Auto-injected
 *   SUPABASE_SERVICE_ROLE_KEY  — Auto-injected
 *   ANON_KEY                   — Anon key (SUPABASE_ prefix is reserved)
 */

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

// ─── Types ─────────────────────────────────────────────────────────────────

interface Payload {
  employee_id: string;
}

// ─── Entry point ────────────────────────────────────────────────────────────

const CORS_HEADERS = {
  'Access-Control-Allow-Origin':  '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { status: 200, headers: CORS_HEADERS });
  }
  if (req.method !== 'POST') {
    return new Response('Method Not Allowed', { status: 405, headers: CORS_HEADERS });
  }
  try {
    return await handleActivate(req);
  } catch (e) {
    // Without this, an unexpected throw reaches the browser as the bare
    // "Edge Function returned a non-2xx status code" with no body to read.
    const msg = (e as Error)?.message ?? String(e);
    console.error('activate-employee: unhandled error', msg);
    return json({ ok: false, error: `Unhandled server error: ${msg}` }, 500);
  }
});

async function handleActivate(req: Request): Promise<Response> {
  const supabaseUrl    = Deno.env.get('SUPABASE_URL')!;
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
  const resendApiKey   = Deno.env.get('RESEND_API_KEY');
  const emailFrom      = Deno.env.get('EMAIL_FROM') ?? 'Prowess HR <no-reply@example.com>';
  const appBaseUrl     = Deno.env.get('APP_BASE_URL') ?? 'https://dev.prowessapp.net';
  const anonKey        = Deno.env.get('ANON_KEY')
                        ?? Deno.env.get('SUPABASE_ANON_KEY')
                        ?? serviceRoleKey;

  // Service-role client for admin operations
  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false },
  });

  // ── 1. Authenticate the caller ──────────────────────────────────────────
  // Two entry modes:
  //   (a) JWT — from browser client (WorkflowReview, AddEmployee, etc.).
  //             Permission check runs as the caller.
  //   (b) x-service-role: true — from Postgres trigger/cron via pg_net.
  //             No JWT available. We validate a shared webhook secret
  //             and skip the JWT/permission check (the DB-side trigger
  //             is the authoritative caller — it only fires on legit
  //             workflow_instances.status='approved' transitions).
  const serviceRoleFlag  = req.headers.get('x-service-role') === 'true';
  const webhookSecretHdr = req.headers.get('x-webhook-secret') ?? '';
  const webhookSecretEnv = Deno.env.get('WEBHOOK_SECRET') ?? '';

  let userClient: ReturnType<typeof createClient> | null = null;
  let skipPermissionCheck = false;

  if (serviceRoleFlag) {
    // Trigger-initiated call: validate webhook secret
    if (!webhookSecretEnv) {
      return json({ ok: false, error: 'x-service-role call received but WEBHOOK_SECRET not configured' }, 500);
    }
    if (webhookSecretHdr !== webhookSecretEnv) {
      return json({ ok: false, error: 'Invalid webhook secret' }, 401);
    }
    skipPermissionCheck = true;
  } else {
    const authHeader = req.headers.get('Authorization') ?? '';
    const callerJwt  = authHeader.replace(/^Bearer\s+/i, '').trim();
    if (!callerJwt) {
      return json({ ok: false, error: 'Missing Authorization header' }, 401);
    }
    userClient = createClient(supabaseUrl, anonKey, {
      auth:   { persistSession: false },
      global: { headers: { Authorization: `Bearer ${callerJwt}` } },
    });
  }

  // ── 2. Parse payload ─────────────────────────────────────────────────────
  let payload: Payload;
  try {
    payload = await req.json();
  } catch {
    return json({ ok: false, error: 'Invalid JSON payload' }, 400);
  }

  const { employee_id } = payload;
  if (!employee_id) {
    return json({ ok: false, error: 'Missing employee_id' }, 400);
  }

  // ── 3. Permission check (runs as caller) ─────────────────────────────────
  //     Allow: super admin OR user_can('hire_employee', 'edit')
  //     Skipped when called from Postgres trigger (already validated by webhook secret).
  if (!skipPermissionCheck && userClient) {
    const { data: superOk }  = await userClient.rpc('is_super_admin');
    let allowed = superOk === true;

    if (!allowed) {
      const { data: hireOk } = await userClient.rpc('user_can', {
        p_module_code: 'hire_employee',
        p_action:      'edit',
        p_dept_id:     null,
      });
      allowed = hireOk === true;
    }

    if (!allowed) {
      return json({ ok: false, error: 'Insufficient permissions to activate employees' }, 403);
    }
  }

  // ── 4. Load employee ─────────────────────────────────────────────────────
  const { data: emp, error: empErr } = await adminClient
    .from('employees')
    .select('id, name, business_email, status')
    .eq('id', employee_id)
    .maybeSingle();

  if (empErr || !emp) {
    return json({ ok: false, error: 'Employee not found' }, 404);
  }
  if (!emp.business_email) {
    return json({ ok: false, error: 'Employee has no business_email' }, 400);
  }
  if (emp.status !== 'Active') {
    return json({ ok: false, error: `Employee status is ${emp.status}, not Active` }, 400);
  }

  // ── 5. Resolve the auth user ─────────────────────────────────────────────
  //
  // profiles.id IS auth.users.id, and profiles.employee_id is the link this
  // app controls. That makes the profile row the authoritative answer to
  // "does this employee have a login", and it is immune to both ways the old
  // business_email lookup got it wrong:
  //
  //   1. Migration 761 made employees.business_email the record of what the
  //      address SHOULD be, while auth.users.email only moves once the
  //      employee confirms the change. Keying off business_email during an
  //      outstanding change finds nobody, concludes the employee needs a
  //      brand new account, and creates a DUPLICATE for someone who already
  //      has a login under their old address.
  //   2. listUsers({ page: 1, perPage: 200 }) only ever saw the first 200
  //      accounts. Past that an existing user looked absent, and createUser
  //      was called for an address auth had already registered.
  //
  // The recovery link then goes to the address that actually signs in --
  // auth.users.email -- not to business_email.
  let authUserId: string | null = null;
  let authEmail:  string | null = null;

  const { data: profileRow } = await adminClient
    .from('profiles')
    .select('id')
    .eq('employee_id', employee_id)
    .maybeSingle();

  if (profileRow?.id) {
    const { data: byId, error: byIdErr } = await adminClient.auth.admin.getUserById(
      profileRow.id as string,
    );
    if (byIdErr) {
      return json({
        ok:    false,
        error: `Employee is linked to profile ${profileRow.id}, but that auth user `
             + `could not be read: ${byIdErr.message}`,
      }, 500);
    }
    if (byId?.user) {
      authUserId = byId.user.id;
      authEmail  = byId.user.email ?? null;
    }
  }

  // No profile row: a genuinely un-activated hire, or an account that was
  // never linked (which is what the Relink button exists for). Fall back to
  // an address lookup -- but across every page, not just the first.
  if (!authUserId) {
    const found = await findAuthUserByEmail(adminClient, emp.business_email);
    if (found.error) {
      return json({ ok: false, error: `Could not search existing accounts: ${found.error}` }, 500);
    }
    if (found.user) {
      authUserId = found.user.id;
      authEmail  = found.user.email ?? null;
    }
  }

  // ── 6. Create the account only if there genuinely isn't one ─────────────
  let createdNow = false;
  if (!authUserId) {
    // Create with a throwaway password — user will set their own via recovery link
    const throwaway = crypto.randomUUID() + crypto.randomUUID();
    const { data: created, error: createErr } = await adminClient.auth.admin.createUser({
      email:         emp.business_email,
      password:      throwaway,
      email_confirm: true, // skip confirmation email; recovery link handles login
      user_metadata: { full_name: emp.name },
    });
    if (createErr) {
      return json({ ok: false, error: `Failed to create auth user: ${createErr.message}` }, 500);
    }
    createdNow = true;
    authUserId = created?.user?.id ?? null;
    authEmail  = created?.user?.email ?? emp.business_email;
    // handle_new_user trigger has already fired: profile + link + ESS all done
  }

  if (!authEmail) {
    return json({ ok: false, error: 'Resolved an auth account that carries no email address' }, 500);
  }

  // business_email and the login disagreeing is not a fault -- it is an email
  // change still waiting on the employee. Worth reporting, not worth failing.
  const pendingEmailChange =
    authEmail.toLowerCase() !== emp.business_email.toLowerCase();

  // ── 7. Belt+suspenders: ensure profile is linked ─────────────────────────
  //      (In case handle_new_user trigger is missing on target env.) Skipped
  //      when we got here from a profile row, which is itself the link.
  //      Keyed on the login address, the one auth and profiles agree on.
  if (!profileRow?.id) {
    await adminClient.rpc('link_profile_to_employee', { p_email: authEmail });
  }

  // ── 8. Generate recovery link ────────────────────────────────────────────
  const { data: linkData, error: linkErr } = await adminClient.auth.admin.generateLink({
    type:  'recovery',
    email: authEmail,
    options: { redirectTo: `${appBaseUrl}/reset-password` },
  });

  if (linkErr || !linkData?.properties?.action_link) {
    return json(
      { ok: false, error: `Failed to generate recovery link: ${linkErr?.message ?? 'no link returned'}` },
      500
    );
  }

  const recoveryLink = linkData.properties.action_link;

  // ── 8. Send the email via Resend ─────────────────────────────────────────
  let emailSent = false;
  let emailErr: string | undefined;
  if (resendApiKey) {
    const result = await sendActivationEmail({
      resendApiKey,
      from:         emailFrom,
      to:           authEmail,
      name:         emp.name ?? authEmail,
      recoveryLink,
      appBaseUrl,
    });
    emailSent = result.ok;
    emailErr  = result.error;
  } else {
    emailErr = 'RESEND_API_KEY not configured';
  }

  return json({
    ok:                   emailSent,
    created_user:         createdNow,
    email_sent:           emailSent,
    email_error:          emailErr,
    // The address the link actually went to. During an outstanding email
    // change this is the OLD address -- the one that still signs in -- so the
    // caller can say so rather than reporting business_email and being wrong.
    recipient:            authEmail,
    business_email:       emp.business_email,
    pending_email_change: pendingEmailChange,
    // recoveryLink omitted from response for security
  });
}

// ─── Auth user lookup ────────────────────────────────────────────────────────

/**
 * Find an auth user by email across EVERY page.
 *
 * supabase-js v2 still has no getUserByEmail, so this remains a scan -- but a
 * complete one. The previous single `perPage: 200` call was silently blind to
 * account 201 onward: an existing user read as absent, and the caller went on
 * to create a duplicate, or failed outright because auth already held the
 * address.
 *
 * Termination is decided by GoTrue's own `nextPage`, not by whether a page
 * came back shorter than requested. GoTrue caps per_page at its MaxRows
 * setting, so asking for 1000 can legitimately return fewer -- treating that
 * as "last page" would stop the scan early and recreate the exact bug this
 * function exists to remove. MAX_PAGES is only a runaway guard.
 *
 * This is the fallback path. An employee with a profile row is resolved by id
 * and never reaches here.
 */
async function findAuthUserByEmail(
  admin: ReturnType<typeof createClient>,
  email: string,
): Promise<{ user?: { id: string; email?: string }; error?: string }> {
  const target    = email.toLowerCase();
  const PER_PAGE  = 1000;
  const MAX_PAGES = 200;

  let page: number | null = 1;
  for (let guard = 0; guard < MAX_PAGES && page !== null; guard++) {
    const { data, error } = await admin.auth.admin.listUsers({ page, perPage: PER_PAGE });
    if (error) return { error: error.message };

    const users = data?.users ?? [];
    const hit   = users.find(u => (u.email ?? '').toLowerCase() === target);
    if (hit) return { user: { id: hit.id, email: hit.email ?? undefined } };

    // nextPage is null on the final page. Absent (older gotrue) -> fall back
    // to the short-page test rather than looping forever.
    const next = (data as { nextPage?: number | null } | null)?.nextPage;
    page = next === undefined ? (users.length < PER_PAGE ? null : page + 1) : next;
  }

  if (page !== null) {
    return { error: `auth user list exceeded ${MAX_PAGES} pages — lookup abandoned` };
  }
  return {};
}

// ─── Email sender ────────────────────────────────────────────────────────────

async function sendActivationEmail(opts: {
  resendApiKey: string;
  from:         string;
  to:           string;
  name:         string;
  recoveryLink: string;
  appBaseUrl:   string;
}): Promise<{ ok: boolean; error?: string }> {
  const { resendApiKey, from, to, name, recoveryLink, appBaseUrl } = opts;
  const subject = 'Set your Prowess password to activate your account';
  const displayName = name || to;

  const html = `<!DOCTYPE html>
<html lang="en">
<head><meta charset="UTF-8"/><title>${esc(subject)}</title></head>
<body style="margin:0;padding:0;background:#F3F4F6;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;">
  <table width="100%" cellpadding="0" cellspacing="0" style="background:#F3F4F6;padding:40px 16px;">
    <tr><td align="center">
      <table width="560" cellpadding="0" cellspacing="0" style="background:#fff;border-radius:12px;overflow:hidden;box-shadow:0 1px 4px rgba(0,0,0,.08);">
        <tr><td style="background:#1E3A5F;padding:28px 36px;">
          <span style="font-size:20px;font-weight:700;color:#fff;">Prowess HR</span>
        </td></tr>
        <tr><td style="padding:36px 36px 8px;">
          <h1 style="margin:0 0 16px;font-size:22px;font-weight:700;color:#111827;">Welcome, ${esc(displayName)}!</h1>
          <div style="font-size:15px;color:#374151;line-height:1.6;">
            <p style="margin:0 0 12px;">Your Prowess HR account has been created.</p>
            <p style="margin:0 0 12px;">To activate it, click the button below to set your password. Once done you'll be able to sign in with your email and the password you choose.</p>
          </div>
          <table cellpadding="0" cellspacing="0" style="margin:28px 0;">
            <tr><td style="border-radius:8px;background:#1E3A5F;">
              <a href="${escAttr(recoveryLink)}"
                 style="display:inline-block;padding:14px 32px;font-size:15px;font-weight:600;color:#ffffff;text-decoration:none;border-radius:8px;">
                Set My Password &rarr;
              </a>
            </td></tr>
          </table>
          <div style="font-size:13px;color:#6B7280;line-height:1.6;">
            <p style="margin:0 0 6px;">This link expires in 24 hours and can only be used once.</p>
            <p style="margin:0;">If you did not expect this email, please ignore it or contact your HR administrator.</p>
          </div>
        </td></tr>
        <tr><td style="padding:0 36px;"><hr style="border:none;border-top:1px solid #E5E7EB;margin:0;"/></td></tr>
        <tr><td style="padding:20px 36px 28px;">
          <p style="margin:0;font-size:12px;color:#9CA3AF;">
            After setting your password, sign in at
            <a href="${escAttr(appBaseUrl)}" style="color:#1E3A5F;">${esc(appBaseUrl)}</a>.
          </p>
        </td></tr>
      </table>
    </td></tr>
  </table>
</body>
</html>`;

  try {
    const res = await fetch('https://api.resend.com/emails', {
      method:  'POST',
      headers: { 'Content-Type': 'application/json', 'Authorization': `Bearer ${resendApiKey}` },
      body:    JSON.stringify({ from, to: [to], subject, html }),
    });
    if (!res.ok) {
      const txt = await res.text();
      console.error(`activate-employee: Resend error ${res.status}: ${txt}`);
      return { ok: false, error: `Resend ${res.status}: ${txt}` };
    }
    return { ok: true };
  } catch (e) {
    const msg = (e as Error).message ?? String(e);
    console.error('activate-employee: email send failed', msg);
    return { ok: false, error: msg };
  }
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS_HEADERS },
  });
}

function esc(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function escAttr(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/"/g, '&quot;');
}
