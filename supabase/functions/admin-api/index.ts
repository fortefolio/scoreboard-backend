// supabase/functions/admin-api/index.ts
import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

function timingSafeEqual(a: string, b: string): boolean {
  const enc = new TextEncoder()
  const aBytes = enc.encode(a)
  const bBytes = enc.encode(b)
  if (aBytes.length !== bBytes.length) return false
  let diff = 0
  for (let i = 0; i < aBytes.length; i++) {
    diff |= aBytes[i] ^ bBytes[i]
  }
  return diff === 0
}

function requireReason(raw: unknown): string {
  const reason = typeof raw === "string" ? raw.trim() : ""
  if (reason.length < 3 || reason.length > 500) {
    throw new AppError(400, "A moderation reason (3-500 chars) is required.")
  }
  return reason
}

function requireUuid(raw: unknown, label: string): string {
  const val = typeof raw === "string" ? raw.trim() : ""
  if (!UUID_RE.test(val)) {
    throw new AppError(400, `Invalid ${label}.`)
  }
  return val
}

serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    const expectedSecret = Deno.env.get("ADMIN_API_SECRET") ?? ""
    const providedSecret = req.headers.get("X-Admin-Secret") ?? ""
    if (!expectedSecret || !providedSecret || !timingSafeEqual(expectedSecret, providedSecret)) {
      return jsonError(401, "Unauthorized admin request", corsHeaders)
    }

    const adminEmail = (req.headers.get("X-Admin-Email") ?? "unknown-admin").trim().slice(0, 200)
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? ""
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey)

    const body = await req.json().catch(() => ({}))
    const action = typeof body?.action === "string" ? body.action.trim() : ""

    switch (action) {
      case "overview": {
        const [{ data: overview, error: ovErr }, { data: usageHistory }, { data: webhooks }, { data: opsErrors }, { data: auditLogs }] =
          await Promise.all([
            supabaseAdmin.rpc("admin_dashboard_overview"),
            supabaseAdmin
              .from("daily_usage_counters")
              .select("metric_date, metric_key, count, alert_sent")
              .gte("metric_date", new Date(Date.now() - 14 * 86400_000).toISOString().slice(0, 10))
              .order("metric_date", { ascending: false }),
            supabaseAdmin
              .from("webhook_events")
              .select("id, provider, event_id, event_type, status, error_message, created_at")
              .order("created_at", { ascending: false })
              .limit(30),
            supabaseAdmin
              .from("ops_error_logs")
              .select("id, source, message, metadata, created_at")
              .order("created_at", { ascending: false })
              .limit(30),
            supabaseAdmin
              .from("admin_audit_logs")
              .select("id, admin_email, action, target_type, target_id, reason, created_at")
              .order("created_at", { ascending: false })
              .limit(40),
          ])

        if (ovErr) throw ovErr

        return jsonResponse(
          {
            overview,
            usageHistory: usageHistory ?? [],
            webhooks: webhooks ?? [],
            opsErrors: opsErrors ?? [],
            auditLogs: auditLogs ?? [],
          },
          200,
          corsHeaders
        )
      }

      case "reports": {
        const statusFilter = typeof body?.status === "string" ? body.status.trim() : "open"
        let query = supabaseAdmin
          .from("content_reports")
          .select("id, reporter_id, entity_type, entity_id, reason, details, status, reviewed_by, reviewed_at, resolution_note, created_at")
          .order("created_at", { ascending: false })
          .limit(50)

        if (statusFilter !== "all") {
          query = query.eq("status", statusFilter)
        }

        const { data: reports, error } = await query
        if (error) throw error

        const userIds = (reports ?? []).filter((r) => r.entity_type === "user").map((r) => r.entity_id)
        const matchIds = (reports ?? []).filter((r) => r.entity_type === "match").map((r) => r.entity_id)
        const tourneyIds = (reports ?? []).filter((r) => r.entity_type === "tournament").map((r) => r.entity_id)

        const [usersRes, matchesRes, tourneysRes] = await Promise.all([
          userIds.length
            ? supabaseAdmin.from("users").select("id, username, display_name, suspended_at").in("id", userIds)
            : Promise.resolve({ data: [] }),
          matchIds.length
            ? supabaseAdmin.from("matches").select("id, sport_type, status, court, participants, moderated_at").in("id", matchIds)
            : Promise.resolve({ data: [] }),
          tourneyIds.length
            ? supabaseAdmin.from("tournaments").select("id, name, sport_type, status, moderated_at").in("id", tourneyIds)
            : Promise.resolve({ data: [] }),
        ])

        const userMap = new Map((usersRes.data ?? []).map((u: any) => [u.id, u]))
        const matchMap = new Map((matchesRes.data ?? []).map((m: any) => [m.id, m]))
        const tourneyMap = new Map((tourneysRes.data ?? []).map((t: any) => [t.id, t]))

        const enriched = (reports ?? []).map((r) => ({
          ...r,
          target:
            r.entity_type === "user"
              ? userMap.get(r.entity_id) ?? null
              : r.entity_type === "match"
              ? matchMap.get(r.entity_id) ?? null
              : tourneyMap.get(r.entity_id) ?? null,
        }))

        return jsonResponse({ reports: enriched }, 200, corsHeaders)
      }

      case "search": {
        const q = typeof body?.query === "string" ? body.query.trim().slice(0, 100) : ""
        const targetType = typeof body?.targetType === "string" ? body.targetType.trim() : "all"
        const pattern = `%${q.replace(/[%_]/g, "\\$&")}%`

        const results: Record<string, any[]> = { users: [], matches: [], tournaments: [] }

        if (targetType === "all" || targetType === "user") {
          let uq = supabaseAdmin
            .from("users")
            .select("id, username, display_name, subscription_tier, suspended_at, suspended_reason, created_at")
            .is("deleted_at", null)
            .order("created_at", { ascending: false })
            .limit(20)
          if (q) {
            uq = UUID_RE.test(q)
              ? uq.eq("id", q)
              : uq.or(`username.ilike.${pattern},display_name.ilike.${pattern}`)
          }
          const { data } = await uq
          results.users = data ?? []
        }

        if (targetType === "all" || targetType === "match") {
          let mq = supabaseAdmin
            .from("matches")
            .select("id, sport_type, status, court, participants, organizer_id, moderated_at, moderation_reason, created_at")
            .order("created_at", { ascending: false })
            .limit(20)
          if (q) {
            mq = UUID_RE.test(q)
              ? mq.eq("id", q)
              : mq.or(`sport_type.ilike.${pattern},court.ilike.${pattern}`)
          }
          const { data } = await mq
          results.matches = data ?? []
        }

        if (targetType === "all" || targetType === "tournament") {
          let tq = supabaseAdmin
            .from("tournaments")
            .select("id, name, sport_type, status, organizer_id, moderated_at, moderation_reason, created_at")
            .order("created_at", { ascending: false })
            .limit(20)
          if (q) {
            tq = UUID_RE.test(q)
              ? tq.eq("id", q)
              : tq.or(`name.ilike.${pattern},sport_type.ilike.${pattern}`)
          }
          const { data } = await tq
          results.tournaments = data ?? []
        }

        return jsonResponse({ results }, 200, corsHeaders)
      }

      case "suspend_user": {
        const userId = requireUuid(body?.userId, "userId")
        const reason = requireReason(body?.reason)

        const { error: uErr } = await supabaseAdmin
          .from("users")
          .update({
            suspended_at: new Date().toISOString(),
            suspended_reason: reason,
            suspended_by: adminEmail,
          })
          .eq("id", userId)
        if (uErr) throw uErr

        const { error: authErr } = await supabaseAdmin.auth.admin.updateUserById(userId, {
          ban_duration: "876000h",
        })
        if (authErr) throw authErr

        await supabaseAdmin
          .from("content_reports")
          .update({
            status: "reviewed",
            reviewed_by: adminEmail,
            reviewed_at: new Date().toISOString(),
            resolution_note: `User suspended: ${reason}`,
          })
          .eq("entity_type", "user")
          .eq("entity_id", userId)
          .eq("status", "open")

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "suspend_user",
          target_type: "user",
          target_id: userId,
          reason,
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "unsuspend_user": {
        const userId = requireUuid(body?.userId, "userId")
        const reason = requireReason(body?.reason)

        const { error: uErr } = await supabaseAdmin
          .from("users")
          .update({
            suspended_at: null,
            suspended_reason: null,
            suspended_by: null,
          })
          .eq("id", userId)
        if (uErr) throw uErr

        const { error: authErr } = await supabaseAdmin.auth.admin.updateUserById(userId, {
          ban_duration: "none",
        })
        if (authErr) throw authErr

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "unsuspend_user",
          target_type: "user",
          target_id: userId,
          reason,
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "remove_match": {
        const matchId = requireUuid(body?.matchId, "matchId")
        const reason = requireReason(body?.reason)
        const scrubText = Boolean(body?.scrubText)

        const updatePayload: Record<string, unknown> = {
          status: "cancelled",
          moderated_at: new Date().toISOString(),
          moderation_reason: reason,
        }
        if (scrubText) {
          updatePayload.court = "[Removed by moderation]"
          updatePayload.participants = [
            { name: "Participant 1 (Moderated)" },
            { name: "Participant 2 (Moderated)" },
          ]
        }

        const { error: mErr } = await supabaseAdmin
          .from("matches")
          .update(updatePayload)
          .eq("id", matchId)
        if (mErr) throw mErr

        await supabaseAdmin
          .from("content_reports")
          .update({
            status: "reviewed",
            reviewed_by: adminEmail,
            reviewed_at: new Date().toISOString(),
            resolution_note: `Match removed: ${reason}`,
          })
          .eq("entity_type", "match")
          .eq("entity_id", matchId)
          .eq("status", "open")

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "remove_match",
          target_type: "match",
          target_id: matchId,
          reason,
          metadata: { scrubText },
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "restore_match": {
        const matchId = requireUuid(body?.matchId, "matchId")
        const reason = requireReason(body?.reason)

        const { error: mErr } = await supabaseAdmin
          .from("matches")
          .update({
            moderated_at: null,
            moderation_reason: null,
          })
          .eq("id", matchId)
        if (mErr) throw mErr

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "restore_match",
          target_type: "match",
          target_id: matchId,
          reason,
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "remove_tournament": {
        const tournamentId = requireUuid(body?.tournamentId, "tournamentId")
        const reason = requireReason(body?.reason)
        const scrubText = Boolean(body?.scrubText)

        const updatePayload: Record<string, unknown> = {
          status: "cancelled",
          moderated_at: new Date().toISOString(),
          moderation_reason: reason,
        }
        if (scrubText) {
          updatePayload.name = "[Tournament Removed by Moderation]"
          updatePayload.description = null
        }

        const { error: tErr } = await supabaseAdmin
          .from("tournaments")
          .update(updatePayload)
          .eq("id", tournamentId)
        if (tErr) throw tErr

        await supabaseAdmin
          .from("content_reports")
          .update({
            status: "reviewed",
            reviewed_by: adminEmail,
            reviewed_at: new Date().toISOString(),
            resolution_note: `Tournament removed: ${reason}`,
          })
          .eq("entity_type", "tournament")
          .eq("entity_id", tournamentId)
          .eq("status", "open")

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "remove_tournament",
          target_type: "tournament",
          target_id: tournamentId,
          reason,
          metadata: { scrubText },
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "restore_tournament": {
        const tournamentId = requireUuid(body?.tournamentId, "tournamentId")
        const reason = requireReason(body?.reason)

        const { error: tErr } = await supabaseAdmin
          .from("tournaments")
          .update({
            moderated_at: null,
            moderation_reason: null,
          })
          .eq("id", tournamentId)
        if (tErr) throw tErr

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action: "restore_tournament",
          target_type: "tournament",
          target_id: tournamentId,
          reason,
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      case "resolve_report":
      case "dismiss_report": {
        const reportId = requireUuid(body?.reportId, "reportId")
        const reason = requireReason(body?.reason)
        const nextStatus = action === "dismiss_report" ? "dismissed" : "reviewed"

        const { error: rErr } = await supabaseAdmin
          .from("content_reports")
          .update({
            status: nextStatus,
            reviewed_by: adminEmail,
            reviewed_at: new Date().toISOString(),
            resolution_note: reason,
          })
          .eq("id", reportId)
        if (rErr) throw rErr

        await supabaseAdmin.from("admin_audit_logs").insert({
          admin_email: adminEmail,
          action,
          target_type: "report",
          target_id: reportId,
          reason,
        })

        return jsonResponse({ ok: true }, 200, corsHeaders)
      }

      default:
        throw new AppError(400, `Unknown admin action: ${action}`)
    }
  } catch (err) {
    return handleEdgeError(err, "admin-api", corsHeaders)
  }
})
