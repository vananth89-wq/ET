/**
 * Read the real reason out of a failed Edge Function call.
 *
 * supabase-js turns a non-2xx Edge Function response into `error`, sets `data`
 * to null, and gives `error.message` the generic string
 * "Edge Function returned a non-2xx status code". The JSON body our functions
 * send — `{ ok: false, error: "Employee has no business_email" }` — is still
 * there, on `error.context`, which is the untouched `Response`.
 *
 * Callers that only read `data?.error` therefore see nothing on exactly the
 * failures that carry an explanation, and the explanation is what gets written
 * to `mark_invite_failed`.
 */
export async function edgeErrorMessage(
  error: unknown,
  data: unknown,
  fallback = 'Unknown error',
): Promise<string> {
  // A 2xx response with ok:false — supabase-js parsed the body for us.
  const body = data as { error?: string; email_error?: string } | null;
  if (typeof body?.email_error === 'string' && body.email_error) return body.email_error;
  if (typeof body?.error === 'string' && body.error) return body.error;

  const ctx = (error as { context?: unknown } | null)?.context;
  if (ctx instanceof Response) {
    const status = ctx.status;
    try {
      const parsed = await ctx.clone().json();
      const reason = parsed?.error ?? parsed?.email_error;
      if (typeof reason === 'string' && reason) return `${reason} (HTTP ${status})`;
    } catch {
      // Not JSON — a gateway or runtime error page. The text is still useful.
      try {
        const text = (await ctx.clone().text()).trim();
        if (text) return `${text.slice(0, 300)} (HTTP ${status})`;
      } catch (readErr) {
        console.warn('edgeErrorMessage: could not read response body', readErr);
      }
    }
    return `${(error as Error)?.message ?? fallback} (HTTP ${status})`;
  }

  const msg = (error as Error)?.message;
  return typeof msg === 'string' && msg ? msg : fallback;
}
