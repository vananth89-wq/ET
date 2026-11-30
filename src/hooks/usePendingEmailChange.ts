import { useState, useCallback, useEffect } from 'react';
import { supabase } from '../lib/supabase';

/**
 * A login-address change that has been raised but not yet confirmed.
 *
 * mig 761 made employees.business_email the system of record, but deliberately
 * does not move auth.users.email until the new address is verified — so between
 * the edit and the click, the record and the login disagree. Nothing used to
 * show that. This is how a screen finds out.
 *
 * Readable directly: employee_email_changes carries a SELECT policy gated on
 * user_can('employee_details','view'), and no write policies at all.
 */
export type PendingEmailChange = {
  id:            string;
  employee_id:   string;
  old_email:     string;   // the address that actually signs in, today
  new_email:     string;   // where it is going, once confirmed
  requested_at:  string;
  expires_at:    string;
  email_status:  string | null;   // 'sent' | 'skipped' | null
  error_message: string | null;
};

const COLUMNS =
  'id, employee_id, old_email, new_email, requested_at, expires_at, email_status, error_message';

/** Pending change for one employee, or null. */
export function usePendingEmailChange(employeeId: string | null | undefined) {
  const [change,  setChange]  = useState<PendingEmailChange | null>(null);
  const [loading, setLoading] = useState(false);
  const [busy,    setBusy]    = useState(false);

  const reload = useCallback(async () => {
    if (!employeeId) { setChange(null); return; }
    setLoading(true);
    const { data } = await supabase
      .from('employee_email_changes')
      .select(COLUMNS)
      .eq('employee_id', employeeId)
      .eq('status', 'pending')
      .maybeSingle();
    setChange((data as PendingEmailChange) ?? null);
    setLoading(false);
  }, [employeeId]);

  useEffect(() => { reload(); }, [reload]);

  /** Mint a fresh token and re-send. The old link dies. */
  const resend = useCallback(async (): Promise<{ ok: boolean; message: string }> => {
    if (!employeeId) return { ok: false, message: 'No employee selected.' };
    setBusy(true);
    try {
      const { data, error } = await supabase.rpc('resend_employee_email_change', {
        p_employee_id: employeeId,
      });
      if (error) return { ok: false, message: error.message };
      const r = data as { ok?: boolean; reason?: string; new_email?: string;
                          email_status?: string; error_message?: string } | null;
      if (!r?.ok) return { ok: false, message: r?.reason ?? 'Could not re-send.' };
      if (r.email_status === 'skipped') {
        return { ok: false, message: r.error_message ?? 'The verification email was not sent.' };
      }
      return { ok: true, message: `Verification email sent to ${r.new_email}.` };
    } finally {
      setBusy(false);
      await reload();
    }
  }, [employeeId, reload]);

  /** Abandon the change and put business_email back to the address that signs in. */
  const cancel = useCallback(async (): Promise<{ ok: boolean; message: string }> => {
    if (!employeeId) return { ok: false, message: 'No employee selected.' };
    setBusy(true);
    try {
      const { data, error } = await supabase.rpc('cancel_employee_email_change', {
        p_employee_id: employeeId,
      });
      if (error) return { ok: false, message: error.message };
      const r = data as { ok?: boolean; reason?: string; restored_to?: string } | null;
      if (!r?.ok) return { ok: false, message: r?.reason ?? 'Could not cancel.' };
      return { ok: true, message: `Business Email restored to ${r.restored_to}.` };
    } finally {
      setBusy(false);
      await reload();
    }
  }, [employeeId, reload]);

  return { change, loading, busy, reload, resend, cancel };
}

/**
 * Which of a set of employees have a change pending — one query for a whole
 * list, so the Employees table can mark its rows without N round trips.
 */
export function usePendingEmailChangeIds(employeeIds: string[]) {
  const [ids, setIds] = useState<Set<string>>(new Set());

  const key = employeeIds.join(',');
  const reload = useCallback(async () => {
    if (!employeeIds.length) { setIds(new Set()); return; }
    const { data } = await supabase
      .from('employee_email_changes')
      .select('employee_id')
      .eq('status', 'pending')
      .in('employee_id', employeeIds);
    setIds(new Set(((data ?? []) as { employee_id: string }[]).map(r => r.employee_id)));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key]);

  useEffect(() => { reload(); }, [reload]);

  return { pendingIds: ids, reload };
}
