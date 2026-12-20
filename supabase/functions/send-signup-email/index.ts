import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import { timingSafeEqual } from "../_shared/auth.ts"
import { logOpsError, trackDailyUsage } from "../_shared/telemetry.ts"

const RESEND_API_KEY = Deno.env.get('RESEND_API_KEY')

const escapeHtml = (unsafe: string) =>
  String(unsafe ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#039;')

serve(async (req) => {
  const authHeader = req.headers.get('Authorization') ?? ''
  const webhookSecret = req.headers.get('X-Webhook-Secret') ?? ''
  const expectedSecret = Deno.env.get('INTERNAL_WEBHOOK_SECRET')
  const expectedServiceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')

  const isServiceRole = Boolean(
    expectedServiceKey && timingSafeEqual(authHeader, `Bearer ${expectedServiceKey}`)
  )
  const isValidSecret = Boolean(
    expectedSecret && timingSafeEqual(webhookSecret, expectedSecret)
  )

  if (!isServiceRole && !isValidSecret) {
    return new Response(JSON.stringify({ error: 'Unauthorized: internal callers only' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  const { record } = await req.json()

  if (!record || !record.contact_email) {
    return new Response('No contact email provided', { status: 400 })
  }

  // Initialize Supabase Client to fetch tournament details
  const supabase = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? ''
  )

  const { data: tournament, error: tError } = await supabase
    .from('tournaments')
    .select('name')
    .eq('id', record.tournament_id)
    .single()

  if (tError || !tournament) {
    console.error('Error fetching tournament:', tError)
    return new Response('Error fetching tournament', { status: 500 })
  }

  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Authorization': `Bearer ${RESEND_API_KEY}`,
    },
    body: JSON.stringify({
      from: Deno.env.get('RESEND_FROM_EMAIL') ?? 'ScoreBoard <noreply@skorbrd.com>',
      to: [record.contact_email],
      subject: `Registration Confirmed: ${tournament.name}`,
      html: `
        <h1>Welcome to ${escapeHtml(tournament.name)}!</h1>
        <p>Hi ${escapeHtml(record.name)},</p>
        <p>Your registration for <strong>${escapeHtml(tournament.name)}</strong> has been confirmed.</p>
        <p>We'll notify you when the bracket is generated and matches are scheduled.</p>
        <br />
        <p>Good luck!</p>
        <p>The ScoreBoard Team</p>
      `,
    }),
  })

  const data = await res.json()

  if (res.ok) {
    await trackDailyUsage(supabase, 'resend_emails')
  } else {
    await logOpsError(supabase, 'send-signup-email', `Resend returned ${res.status}`, {
      tournamentId: record.tournament_id,
      response: data,
    })
  }

  return new Response(JSON.stringify(data), {
    headers: { 'Content-Type': 'application/json' },
    status: res.status,
  })
})
