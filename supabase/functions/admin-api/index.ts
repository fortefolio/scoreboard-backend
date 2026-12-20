// supabase/functions/admin-api/index.ts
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

function createRestClient(supabaseUrl: string, serviceRoleKey: string) {
  const baseHeaders = {
    apikey: serviceRoleKey,
    Authorization: `Bearer ${serviceRoleKey}`,
    "Content-Type": "application/json",
  }

  async function request<T = any>(
    path: string,
    init: RequestInit = {}
  ): Promise<T> {
    const res = await fetch(`${supabaseUrl}${path}`, {
      ...init,
      signal: AbortSignal.timeout(5000),
      headers: {
        ...baseHeaders,
        ...(init.headers || {}),
      },
    })
    const text = await res.text()
    let parsed: any = null
    if (text) {
      try {
        parsed = JSON.parse(text)
      } catch {
        parsed = null
      }
    }
    if (!res.ok) {
      const msg = parsed?.message || parsed?.msg || parsed?.error || `HTTP ${res.status}`
      throw new AppError(res.status >= 500 ? 502 : res.status, msg)
    }
    return parsed as T
  }

  return {
    get: <T = any>(tableAndQuery: string) =>
      request<T>(`/rest/v1/${tableAndQuery}`, { method: "GET" }),
    rpc: <T = any>(fnName: string, body: Record<string, unknown> = {}) =>
      request<T>(`/rest/v1/rpc/${fnName}`, {
        method: "POST",
        body: JSON.stringify(body),
      }),
    insert: (table: string, row: Record<string, unknown>) =>
      request(`/rest/v1/${table}`, {
        method: "POST",
        headers: { Prefer: "return=minimal" },
        body: JSON.stringify(row),
      }),
    patch: (tableAndFilter: string, payload: Record<string, unknown>) =>
      request(`/rest/v1/${tableAndFilter}`, {
        method: "PATCH",
        headers: { Prefer: "return=minimal" },
        body: JSON.stringify(payload),
      }),
    updateAuthBan: (userId: string, banDuration: string) =>
      request(`/auth/v1/admin/users/${encodeURIComponent(userId)}`, {
        method: "PUT",
        body: JSON.stringify({ ban_duration: banDuration }),
      }),
  }
}

Deno.serve(async (req) => {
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
    const db = createRestClient(supabaseUrl, serviceRoleKey)

    const body = await req.json().catch(() => ({}))
    const action = typeof body?.action === "string" ? body.action.trim() : ""

    switch (action) {
      case "overview": {
        const sinceDate = new Date(Date.now() - 14 * 86400_000).toISOString().slice(0, 10)
        const [overview, usageHistory, webhooks, opsErrors, auditLogs] = await Promise.all([
          db.rpc("admin_dashboard_overview"),
          db
            .get<any[]>(
              `daily_usage_counters?select=metric_date,metric_key,count,alert_sent&metric_date=gte.${sinceDate}&order=metric_date.desc`
            )
            .catch(() => []),
          db
            .get<any[]>(
              "webhook_events?select=id,provider,event_id,event_type,status,error_message,created_at&order=created_at.desc&limit=30"
            )
            .catch(() => []),
          db
            .get<any[]>(
              "ops_error_logs?select=id,source,message,metadata,created_at&order=created_at.desc&limit=30"
            )
            .catch(() => []),
          db
            .get<any[]>(
              "admin_audit_logs?select=id,admin_email,action,target_type,target_id,reason,created_at&order=created_at.desc&limit=40"
            )
            .catch(() => []),
        ])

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
        const rawStatus = typeof body?.status === "string" ? body.status.trim() : "open"
        const allowedStatuses = new Set(["open", "reviewed", "dismissed", "all"])
        const statusFilter = allowedStatuses.has(rawStatus) ? rawStatus : "open"
        const statusParam = statusFilter !== "all" ? `&status=eq.${encodeURIComponent(statusFilter)}` : ""
        const reports = await db.get<any[]>(
          `content_reports?select=id,reporter_id,entity_type,entity_id,reason,details,status,reviewed_by,reviewed_at,resolution_note,created_at${statusParam}&order=created_at.desc&limit=50`
        )

        const userIds = Array.from(
          new Set((reports ?? []).filter((r) => r.entity_type === "user" && UUID_RE.test(r.entity_id)).map((r) => r.entity_id))
        )
        const matchIds = Array.from(
          new Set((reports ?? []).filter((r) => r.entity_type === "match" && UUID_RE.test(r.entity_id)).map((r) => r.entity_id))
        )
        const tourneyIds = Array.from(
          new Set((reports ?? []).filter((r) => r.entity_type === "tournament" && UUID_RE.test(r.entity_id)).map((r) => r.entity_id))
        )

        const [usersData, matchesData, tourneysData] = await Promise.all([
          userIds.length
            ? db.get<any[]>(`users?select=id,username,display_name,suspended_at&id=in.(${userIds.join(",")})`)
            : Promise.resolve([]),
          matchIds.length
            ? db.get<any[]>(
                `matches?select=id,sport_type,status,court,participants,moderated_at&id=in.(${matchIds.join(",")})`
              )
            : Promise.resolve([]),
          tourneyIds.length
            ? db.get<any[]>(
                `tournaments?select=id,name,sport_type,status,moderated_at&id=in.(${tourneyIds.join(",")})`
              )
            : Promise.resolve([]),
        ])

        const userMap = new Map((usersData ?? []).map((u: any) => [u.id, u]))
        const matchMap = new Map((matchesData ?? []).map((m: any) => [m.id, m]))
        const tourneyMap = new Map((tourneysData ?? []).map((t: any) => [t.id, t]))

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
        const rawQ = typeof body?.query === "string" ? body.query.trim().slice(0, 100) : ""
        const isUuidQuery = UUID_RE.test(rawQ)
        const q = isUuidQuery ? rawQ : rawQ.replace(/[,().]/g, " ").trim()
        const targetType = typeof body?.targetType === "string" ? body.targetType.trim() : "all"
        const results: Record<string, any[]> = { users: [], matches: [], tournaments: [] }

        if (q.length === 1 && !isUuidQuery) {
          return jsonResponse({ results }, 200, corsHeaders)
        }

        const escaped = encodeURIComponent(`%${q.replace(/[%_]/g, "\\$&")}%`)

        const tasks: Promise<void>[] = []
        if (targetType === "all" || targetType === "user") {
          const filter = q
            ? UUID_RE.test(q)
              ? `&id=eq.${q}`
              : `&or=(username.ilike.${escaped},display_name.ilike.${escaped})`
            : ""
          tasks.push(
            db
              .get<any[]>(
                `users?select=id,username,display_name,subscription_tier,suspended_at,suspended_reason,created_at&deleted_at=is.null${filter}&order=created_at.desc&limit=20`
              )
              .then((d) => {
                results.users = d ?? []
              })
          )
        }
        if (targetType === "all" || targetType === "match") {
          const filter = q
            ? UUID_RE.test(q)
              ? `&id=eq.${q}`
              : `&or=(sport_type.ilike.${escaped},court.ilike.${escaped})`
            : ""
          tasks.push(
            db
              .get<any[]>(
                `matches?select=id,sport_type,status,court,participants,organizer_id,moderated_at,moderation_reason,created_at${filter}&order=created_at.desc&limit=20`
              )
              .then((d) => {
                results.matches = d ?? []
              })
          )
        }
        if (targetType === "all" || targetType === "tournament") {
          const filter = q
            ? UUID_RE.test(q)
              ? `&id=eq.${q}`
              : `&or=(name.ilike.${escaped},sport_type.ilike.${escaped})`
            : ""
          tasks.push(
            db
              .get<any[]>(
                `tournaments?select=id,name,sport_type,status,organizer_id,moderated_at,moderation_reason,created_at${filter}&order=created_at.desc&limit=20`
              )
              .then((d) => {
                results.tournaments = d ?? []
              })
          )
        }

        await Promise.all(tasks)
        return jsonResponse({ results }, 200, corsHeaders)
      }

      case "suspend_user": {
        const userId = requireUuid(body?.userId, "userId")
        const reason = requireReason(body?.reason)

        await db.patch(`users?id=eq.${userId}`, {
          suspended_at: new Date().toISOString(),
          suspended_reason: reason,
          suspended_by: adminEmail,
        })
        await db.updateAuthBan(userId, "876000h")
        await db.patch(`content_reports?entity_type=eq.user&entity_id=eq.${userId}&status=eq.open`, {
          status: "reviewed",
          reviewed_by: adminEmail,
          reviewed_at: new Date().toISOString(),
          resolution_note: `User suspended: ${reason}`,
        })
        await db.insert("admin_audit_logs", {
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

        await db.patch(`users?id=eq.${userId}`, {
          suspended_at: null,
          suspended_reason: null,
          suspended_by: null,
        })
        await db.updateAuthBan(userId, "none")
        await db.insert("admin_audit_logs", {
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

        await db.patch(`matches?id=eq.${matchId}`, updatePayload)
        await db.patch(`content_reports?entity_type=eq.match&entity_id=eq.${matchId}&status=eq.open`, {
          status: "reviewed",
          reviewed_by: adminEmail,
          reviewed_at: new Date().toISOString(),
          resolution_note: `Match removed: ${reason}`,
        })
        await db.insert("admin_audit_logs", {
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

        await db.patch(`matches?id=eq.${matchId}`, {
          moderated_at: null,
          moderation_reason: null,
        })
        await db.insert("admin_audit_logs", {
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

        await db.patch(`tournaments?id=eq.${tournamentId}`, updatePayload)
        await db.patch(
          `content_reports?entity_type=eq.tournament&entity_id=eq.${tournamentId}&status=eq.open`,
          {
            status: "reviewed",
            reviewed_by: adminEmail,
            reviewed_at: new Date().toISOString(),
            resolution_note: `Tournament removed: ${reason}`,
          }
        )
        await db.insert("admin_audit_logs", {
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

        await db.patch(`tournaments?id=eq.${tournamentId}`, {
          moderated_at: null,
          moderation_reason: null,
        })
        await db.insert("admin_audit_logs", {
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

        await db.patch(`content_reports?id=eq.${reportId}`, {
          status: nextStatus,
          reviewed_by: adminEmail,
          reviewed_at: new Date().toISOString(),
          resolution_note: reason,
        })
        await db.insert("admin_audit_logs", {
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
