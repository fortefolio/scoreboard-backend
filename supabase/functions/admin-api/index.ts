// supabase/functions/admin-api/index.ts
import { timingSafeEqual } from "../_shared/auth.ts"
import { verifyCfAccessJwt } from "../_shared/cfAccess.ts"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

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
    let res: Response
    try {
      res = await fetch(`${supabaseUrl}${path}`, {
        ...init,
        signal: AbortSignal.timeout(9000),
        headers: {
          ...baseHeaders,
          ...(init.headers || {}),
        },
      })
    } catch (err) {
      console.error("[admin-api] fetch failed:", path.split("?")[0], err)
      throw err
    }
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
      console.error("[admin-api] upstream error:", res.status, parsed ?? text.slice(0, 500))
      throw new AppError(
        res.status >= 500 ? 502 : res.status,
        "Upstream database request failed."
      )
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
    listAuthUsers: (page = 1, perPage = 200) =>
      request<{ users?: Array<{ id: string; email?: string }> }>(
        `/auth/v1/admin/users?page=${page}&per_page=${perPage}`,
        { method: "GET" }
      ),
    getAuthUser: (userId: string) =>
      request<{ id: string; email?: string }>(
        `/auth/v1/admin/users/${encodeURIComponent(userId)}`,
        { method: "GET" }
      ),
  }
}

const DAY_RE = /^\d{4}-\d{2}-\d{2}$/

function buildSubscriptionSeries(subs: any[], baseDays: string[]) {
  const newCounts = new Map<string, number>()
  const cancelCounts = new Map<string, number>()

  for (const s of subs) {
    const createdDay = typeof s.created_at === "string" ? s.created_at.slice(0, 10) : ""
    if (createdDay) {
      newCounts.set(createdDay, (newCounts.get(createdDay) ?? 0) + 1)
    }
    const isCanceled = s.status === "canceled" || s.status === "expired" || s.cancel_at_period_end === true
    if (isCanceled) {
      const cancelDay = typeof s.updated_at === "string" ? s.updated_at.slice(0, 10) : ""
      if (cancelDay) {
        cancelCounts.set(cancelDay, (cancelCounts.get(cancelDay) ?? 0) + 1)
      }
    }
  }

  return baseDays.map((day) => ({
    day,
    new_subscriptions: newCounts.get(day) ?? 0,
    cancellations: cancelCounts.get(day) ?? 0,
  }))
}

async function fetchAuthEmailMap(
  db: ReturnType<typeof createRestClient>,
  userIds: string[]
): Promise<Map<string, string>> {
  const map = new Map<string, string>()
  const uniqueIds = Array.from(new Set(userIds.filter((id) => UUID_RE.test(id))))
  if (uniqueIds.length === 0) return map

  const res = await db.listAuthUsers(1, 200).catch(() => ({ users: [] }))
  for (const u of res?.users ?? []) {
    if (u?.id && u?.email) map.set(u.id, u.email)
  }

  const missing = uniqueIds.filter((id) => !map.has(id)).slice(0, 20)
  await Promise.all(
    missing.map((id) =>
      db
        .getAuthUser(id)
        .then((u) => {
          if (u?.id && u?.email) map.set(u.id, u.email)
        })
        .catch(() => {})
    )
  )
  return map
}

Deno.serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    const cfTeamDomain = (Deno.env.get("CF_ACCESS_TEAM_DOMAIN") ?? "").trim()
    const cfAud = (Deno.env.get("CF_ACCESS_AUD") ?? "").trim()
    const cfAllowedEmails = Deno.env.get("ADMIN_ALLOWED_EMAILS") ?? ""
    const requireCfJwt = (Deno.env.get("ADMIN_REQUIRE_CF_JWT") ?? "").toLowerCase() === "true"
    const cfJwt = req.headers.get("Cf-Access-Jwt-Assertion")?.trim() ?? ""

    const expectedSecret = Deno.env.get("ADMIN_API_SECRET") ?? ""
    const providedSecret = req.headers.get("X-Admin-Secret") ?? ""

    let adminEmail: string | null = null

    if (cfTeamDomain && cfAud && cfJwt) {
      const verified = await verifyCfAccessJwt(cfJwt, cfTeamDomain, cfAud, cfAllowedEmails)
      if (!verified.ok) {
        return jsonError(verified.status, verified.error, corsHeaders)
      }
      adminEmail = verified.email
    } else if (requireCfJwt) {
      return jsonError(401, "Missing Cloudflare Access token", corsHeaders)
    }

    if (!requireCfJwt) {
      if (!expectedSecret || !providedSecret || !timingSafeEqual(expectedSecret, providedSecret)) {
        return jsonError(401, "Unauthorized admin request", corsHeaders)
      }
    }

    // Prefer email derived from the verified JWT; fall back to X-Admin-Email only before CF secrets are configured.
    if (!adminEmail) {
      adminEmail = (req.headers.get("X-Admin-Email") ?? "unknown-admin").trim().slice(0, 200)
    }
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? ""
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
    const db = createRestClient(supabaseUrl, serviceRoleKey)

    const body = await req.json().catch(() => ({}))
    const action = typeof body?.action === "string" ? body.action.trim() : ""

    switch (action) {
      case "overview": {
        const sinceDate = new Date(Date.now() - 14 * 86400_000).toISOString().slice(0, 10)
        const since30dIso = new Date(Date.now() - 31 * 86400_000).toISOString()
        const [overview, usageHistory, webhooks, opsErrors, auditLogs, recentSubs] = await Promise.all([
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
          db
            .get<any[]>(
              `subscriptions?select=id,user_id,provider,status,plan_type,cancel_at_period_end,created_at,updated_at&or=(created_at.gte.${since30dIso},updated_at.gte.${since30dIso})&order=created_at.desc&limit=500`
            )
            .catch(() => []),
        ])

        const dailyDays: string[] = Array.isArray(overview?.daily_series) && overview.daily_series.length > 0
          ? overview.daily_series.map((d: any) => String(d.day))
          : Array.from({ length: 30 }, (_, i) => {
              const dt = new Date(Date.now() - (29 - i) * 86400_000)
              return dt.toISOString().slice(0, 10)
            })
        const subscriptionSeries = buildSubscriptionSeries(recentSubs ?? [], dailyDays)

        return jsonResponse(
          {
            overview,
            subscriptionSeries,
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
        const looksLikeEmail = rawQ.includes("@")
        const q = isUuidQuery ? rawQ : rawQ.replace(/[,()]/g, " ").trim()
        const targetType = typeof body?.targetType === "string" ? body.targetType.trim() : "all"
        const results: Record<string, any[]> = { users: [], matches: [], tournaments: [] }

        if (q.length < 2 && !isUuidQuery) {
          return jsonResponse({ results }, 200, corsHeaders)
        }

        const escaped = encodeURIComponent(`%${q.replace(/[%_]/g, "\\$&")}%`)

        const tasks: Promise<void>[] = []
        if (targetType === "all" || targetType === "user") {
          tasks.push(
            (async () => {
              const lowerQ = q.toLowerCase()
              const authRes = await db.listAuthUsers(1, 200).catch(() => ({ users: [] }))
              const authUsers = authRes?.users ?? []
              const emailMap = new Map<string, string>()
              const emailMatchedIds: string[] = []
              for (const au of authUsers) {
                if (au?.id && au?.email) {
                  emailMap.set(au.id, au.email)
                  if (!isUuidQuery && au.email.toLowerCase().includes(lowerQ)) {
                    emailMatchedIds.push(au.id)
                  }
                }
              }

              const safeTextQ = q.replace(/[.]/g, " ").trim()
              const textEscaped = encodeURIComponent(`%${safeTextQ.replace(/[%_]/g, "\\$&")}%`)

              const orClauses: string[] = []
              if (isUuidQuery) {
                orClauses.push(`id.eq.${q}`)
              } else {
                if (safeTextQ.length >= 2 && !looksLikeEmail) {
                  orClauses.push(`username.ilike.${textEscaped}`, `display_name.ilike.${textEscaped}`)
                } else if (safeTextQ.length >= 2) {
                  orClauses.push(`username.ilike.${textEscaped}`, `display_name.ilike.${textEscaped}`)
                }
                if (emailMatchedIds.length > 0) {
                  orClauses.push(`id.in.(${emailMatchedIds.slice(0, 20).join(",")})`)
                }
              }

              if (orClauses.length === 0) {
                results.users = []
                return
              }

              const users = await db.get<any[]>(
                `users?select=id,username,display_name,subscription_tier,suspended_at,suspended_reason,created_at&deleted_at=is.null&or=(${orClauses.join(",")})&order=created_at.desc&limit=20`
              )

              const missingIds = (users ?? [])
                .map((u) => u.id)
                .filter((id) => id && !emailMap.has(id))
                .slice(0, 20)
              await Promise.all(
                missingIds.map((id) =>
                  db
                    .getAuthUser(id)
                    .then((au) => {
                      if (au?.id && au?.email) emailMap.set(au.id, au.email)
                    })
                    .catch(() => {})
                )
              )

              results.users = (users ?? []).map((u) => ({
                ...u,
                email: emailMap.get(u.id) ?? null,
              }))
            })()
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

      case "day_details": {
        const day = typeof body?.day === "string" ? body.day.trim() : ""
        const kind = typeof body?.kind === "string" ? body.kind.trim() : ""
        if (!DAY_RE.test(day)) {
          throw new AppError(400, "Invalid day format (expected YYYY-MM-DD).")
        }
        const allowedKinds = new Set(["users", "matches", "tournaments", "subscriptions", "cancellations"])
        if (!allowedKinds.has(kind)) {
          throw new AppError(400, "Invalid day_details kind.")
        }

        const startIso = `${day}T00:00:00.000Z`
        const nextDay = new Date(`${day}T00:00:00.000Z`)
        nextDay.setUTCDate(nextDay.getUTCDate() + 1)
        const endIso = nextDay.toISOString()

        if (kind === "users") {
          const rows = await db.get<any[]>(
            `users?select=id,username,display_name,subscription_tier,suspended_at,created_at&created_at=gte.${startIso}&created_at=lt.${endIso}&order=created_at.desc&limit=100`
          )
          const emailMap = await fetchAuthEmailMap(db, (rows ?? []).map((r) => r.id))
          return jsonResponse(
            {
              day,
              kind,
              items: (rows ?? []).map((r) => ({ ...r, email: emailMap.get(r.id) ?? null })),
            },
            200,
            corsHeaders
          )
        }

        if (kind === "matches") {
          const rows = await db.get<any[]>(
            `matches?select=id,sport_type,status,court,participants,created_at&created_at=gte.${startIso}&created_at=lt.${endIso}&order=created_at.desc&limit=100`
          )
          return jsonResponse({ day, kind, items: rows ?? [] }, 200, corsHeaders)
        }

        if (kind === "tournaments") {
          const rows = await db.get<any[]>(
            `tournaments?select=id,name,sport_type,status,created_at&created_at=gte.${startIso}&created_at=lt.${endIso}&order=created_at.desc&limit=100`
          )
          return jsonResponse({ day, kind, items: rows ?? [] }, 200, corsHeaders)
        }

        if (kind === "subscriptions") {
          const rows = await db.get<any[]>(
            `subscriptions?select=id,user_id,provider,status,plan_type,current_period_end,cancel_at_period_end,created_at,updated_at&created_at=gte.${startIso}&created_at=lt.${endIso}&order=created_at.desc&limit=100`
          )
          const userIds = (rows ?? []).map((r) => r.user_id).filter(Boolean)
          const [usersData, emailMap] = await Promise.all([
            userIds.length
              ? db.get<any[]>(`users?select=id,username,display_name&id=in.(${userIds.join(",")})`)
              : Promise.resolve([]),
            fetchAuthEmailMap(db, userIds),
          ])
          const userMap = new Map((usersData ?? []).map((u: any) => [u.id, u]))
          return jsonResponse(
            {
              day,
              kind,
              items: (rows ?? []).map((r) => ({
                ...r,
                username: userMap.get(r.user_id)?.username ?? null,
                email: emailMap.get(r.user_id) ?? null,
              })),
            },
            200,
            corsHeaders
          )
        }

        // cancellations
        const rows = await db.get<any[]>(
          `subscriptions?select=id,user_id,provider,status,plan_type,current_period_end,cancel_at_period_end,created_at,updated_at&or=(status.in.(canceled,expired),cancel_at_period_end.eq.true)&updated_at=gte.${startIso}&updated_at=lt.${endIso}&order=updated_at.desc&limit=100`
        )
        const userIds = (rows ?? []).map((r) => r.user_id).filter(Boolean)
        const [usersData, emailMap] = await Promise.all([
          userIds.length
            ? db.get<any[]>(`users?select=id,username,display_name&id=in.(${userIds.join(",")})`)
            : Promise.resolve([]),
          fetchAuthEmailMap(db, userIds),
        ])
        const userMap = new Map((usersData ?? []).map((u: any) => [u.id, u]))
        return jsonResponse(
          {
            day,
            kind,
            items: (rows ?? []).map((r) => ({
              ...r,
              username: userMap.get(r.user_id)?.username ?? null,
              email: emailMap.get(r.user_id) ?? null,
            })),
          },
          200,
          corsHeaders
        )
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
