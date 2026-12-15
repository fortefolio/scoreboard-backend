import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import { handleCorsPreflight, getCorsHeaders } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"
import { buildMexicanoRound } from "../_shared/americano.ts"

Deno.serve(async (req) => {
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

    const token = authHeader.replace("Bearer ", "")
    const { data: { user }, error: authError } = await supabase.auth.getUser(token)
    if (authError || !user) {
      return jsonError(401, "Invalid or expired auth token", corsHeaders)
    }

    const { tournament_id } = await req.json()
    if (!tournament_id) {
      throw new AppError(400, "Missing tournament_id")
    }

    const { data: tournament, error: tError } = await supabase
      .from("tournaments")
      .select("id, organizer_id, sport_type, settings, status")
      .eq("id", tournament_id)
      .single()

    if (tError || !tournament) {
      throw new AppError(404, "Tournament not found")
    }
    if (tournament.organizer_id !== user.id) {
      return jsonError(403, "Forbidden: Only the tournament organizer can generate rounds", corsHeaders)
    }
    if (tournament.settings?.stage_1?.type !== "mexicano") {
      throw new AppError(400, "This endpoint is only for Mexicano tournaments.")
    }

    const [{ data: participants, error: pError }, { data: existingMatches, error: mError }] =
      await Promise.all([
        supabase
          .from("tournament_participants")
          .select("id, name")
          .eq("tournament_id", tournament_id)
          .eq("confirmation_status", "confirmed")
          .order("created_at", { ascending: true }),
        supabase
          .from("matches")
          .select("id, round_number, status, participants, scores")
          .eq("tournament_id", tournament_id)
          .order("round_number", { ascending: true }),
      ])

    if (pError) throw pError
    if (mError) throw mError

    const players = (participants || []).map((p: any) => ({ id: p.id, name: p.name }))
    if (players.length < 4) {
      throw new AppError(400, "At least 4 players are required.")
    }

    const matchesList = existingMatches || []
    const currentRound = matchesList.reduce(
      (max: number, m: any) => Math.max(max, Number(m.round_number || 0)),
      0
    )

    if (currentRound > 0) {
      const incompleteInRound = matchesList.some(
        (m: any) => Number(m.round_number) === currentRound && m.status !== "completed"
      )
      if (incompleteInRound) {
        throw new AppError(
          409,
          `Complete all Round ${currentRound} matches before generating Round ${currentRound + 1}.`
        )
      }
    }

    const nextRound = currentRound + 1
    const rawPpm = Number(tournament.settings?.stage_1?.points_per_match ?? 24)
    const pointsPerMatch = Number.isFinite(rawPpm)
      ? Math.max(8, Math.min(64, Math.round(rawPpm)))
      : 24

    const drafts = buildMexicanoRound(players, matchesList, nextRound)
    const rows = drafts.map((d) => ({
      tournament_id,
      organizer_id: tournament.organizer_id,
      sport_type: tournament.sport_type,
      group_label: "Mexicano",
      round_number: d.round_number,
      match_order: d.match_order,
      participants: d.participants,
      status: "scheduled",
      bracket_type: "main",
      settings: {
        scoring_mode: "americano",
        points_per_match: pointsPerMatch,
      },
    }))

    const { data: inserted, error: insertErr } = await supabase
      .from("matches")
      .insert(rows)
      .select()

    if (insertErr) throw insertErr

    return jsonResponse(
      { success: true, round_number: nextRound, matches: inserted || [] },
      200,
      corsHeaders
    )
  } catch (error) {
    return handleEdgeError(error, "generate-mexicano-round", corsHeaders)
  }
})
