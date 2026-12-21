// supabase/functions/report-content/index.ts
import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const ALLOWED_ENTITY_TYPES = new Set(["match", "tournament", "user"])
const ALLOWED_REASONS = new Set([
  "spam",
  "inappropriate_name",
  "harassment",
  "impersonation",
  "other",
])

serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    const authHeader = req.headers.get("Authorization")
    if (!authHeader) {
      return jsonError(401, "Missing Authorization header", corsHeaders)
    }

    const supabase = createClient(
      Deno.env.get("SUPABASE_URL") ?? "",
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
    )

    const token = authHeader.replace(/^Bearer\s+/i, "")
    const { data: { user }, error: authError } = await supabase.auth.getUser(token)

    if (authError || !user) {
      return jsonError(401, "Invalid or expired auth token", corsHeaders)
    }

    const body = await req.json().catch(() => ({}))
    const entityType = typeof body?.entityType === "string" ? body.entityType.trim() : ""
    const entityId = typeof body?.entityId === "string" ? body.entityId.trim() : ""
    const reason = typeof body?.reason === "string" ? body.reason.trim() : ""
    const details =
      typeof body?.details === "string" && body.details.trim().length > 0
        ? body.details.trim().slice(0, 500)
        : null

    if (!ALLOWED_ENTITY_TYPES.has(entityType)) {
      throw new AppError(400, "Invalid entityType.")
    }
    if (!UUID_RE.test(entityId)) {
      throw new AppError(400, "Invalid entityId.")
    }
    if (!ALLOWED_REASONS.has(reason)) {
      throw new AppError(400, "Invalid report reason.")
    }

    const targetTable =
      entityType === "match"
        ? "matches"
        : entityType === "tournament"
        ? "tournaments"
        : "users"
    const { data: targetRow, error: targetErr } = await supabase
      .from(targetTable)
      .select("id")
      .eq("id", entityId)
      .maybeSingle()

    if (targetErr || !targetRow) {
      throw new AppError(404, "Reported item not found.")
    }

    const { error: insertErr } = await supabase.from("content_reports").insert({
      reporter_id: user.id,
      entity_type: entityType,
      entity_id: entityId,
      reason,
      details,
    })

    if (insertErr) {
      if (insertErr.code === "23505") {
        throw new AppError(409, "You have already reported this item.")
      }
      if (insertErr.message?.includes("RATE_LIMIT_EXCEEDED")) {
        throw new AppError(429, "Too many reports submitted. Please try again later.")
      }
      console.error("[report-content] Insert failed:", insertErr)
      throw new AppError(500, "Could not submit report.")
    }

    const resendKey = Deno.env.get("RESEND_API_KEY")
    const adminEmail = Deno.env.get("ADMIN_ALERT_EMAIL")
    if (resendKey && adminEmail) {
      const entityPath =
        entityType === "match"
          ? "match"
          : entityType === "tournament"
          ? "tournament"
          : "user"
      const targetUrl = `https://skorbrd.com/${entityPath}/${entityId}`

      await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${resendKey}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          from: Deno.env.get("RESEND_FROM_EMAIL") ?? "ScoreBoard <noreply@score-board.net>",
          to: [adminEmail],
          subject: `[ScoreBoard Report] ${entityType} (${reason})`,
          text: [
            `Entity: ${entityType} (${entityId})`,
            `Link: ${targetUrl}`,
            `Reason: ${reason}`,
            `Reporter: ${user.id}`,
            details ? `Details: ${details}` : null,
          ]
            .filter(Boolean)
            .join("\n"),
        }),
      }).catch((mailErr) => {
        console.warn("[report-content] Admin alert email failed:", mailErr)
      })
    }

    return jsonResponse({ reported: true }, 201, corsHeaders)
  } catch (err) {
    return handleEdgeError(err, "report-content", corsHeaders)
  }
})
