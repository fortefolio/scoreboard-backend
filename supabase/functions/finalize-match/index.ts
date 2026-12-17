import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"

interface SetEntry {
  team1: number
  team2: number
}

function assertValidScores(p1: unknown, p2: unknown): [number, number] {
  if (
    typeof p1 !== "number" ||
    typeof p2 !== "number" ||
    !Number.isInteger(p1) ||
    !Number.isInteger(p2) ||
    p1 < 0 ||
    p2 < 0
  ) {
    throw new AppError(400, "Invalid score values: scores must be non-negative integers.")
  }
  return [p1, p2]
}

function normalizeSportKey(sport: string | null | undefined): string {
  return String(sport ?? "").toLowerCase().trim().replace(/\s+/g, "_")
}

function validateMatchCompletion(
  rawSportType: string,
  setHistory: SetEntry[],
  rules: Record<string, any>,
  allowDraw = false
): { t1Sets: number; t2Sets: number; winnerIdx: number | null } {
  if (setHistory.length === 0) {
    throw new AppError(400, "Invalid request: setHistory cannot be empty.")
  }

  const sportType = normalizeSportKey(rawSportType)

  // Points/goals-based sports (Football, Futsal, Basketball)
  if (sportType === "football" || sportType === "futsal" || sportType === "basketball") {
    let t1Total = 0
    let t2Total = 0
    for (const entry of setHistory) {
      const [p1, p2] = assertValidScores(entry.team1, entry.team2)
      t1Total += p1
      t2Total += p2
    }
    if (t1Total === t2Total) {
      if (allowDraw) {
        return { t1Sets: t1Total, t2Sets: t2Total, winnerIdx: null }
      }
      throw new AppError(400, `Cannot finalize a tied ${sportType} match (${t1Total}-${t2Total}) for bracket advancement.`)
    }
    return {
      t1Sets: t1Total,
      t2Sets: t2Total,
      winnerIdx: t1Total > t2Total ? 0 : 1,
    }
  }

  // Set-based sports (Tennis, Padel, Volleyball, Beach Volleyball, Pickleball, Badminton, Table Tennis)
  const defaultMaxSets =
    sportType === "table_tennis" ? 5 : 3
  const maxSets = Number(rules.max_sets) || defaultMaxSets
  const setsToWin = Math.ceil(maxSets / 2)
  let t1Sets = 0
  let t2Sets = 0

  if (sportType === "tennis" || sportType === "padel") {
    const gamesPerSet = Number(rules.games_per_set) || 6
    const isAdvantageSet = rules.set_type === "advantage"
    const hasMatchTiebreak = Boolean(rules.match_tiebreak)
    const matchTiebreakPoints = Number(rules.match_tiebreak_points) || 10

    for (let i = 0; i < setHistory.length; i++) {
      const [p1, p2] = assertValidScores(setHistory[i].team1, setHistory[i].team2)
      if (p1 === p2) {
        throw new AppError(400, `Set ${i + 1} cannot end in a tie (${p1}-${p2}).`)
      }
      const winnerScore = Math.max(p1, p2)
      const loserScore = Math.min(p1, p2)
      const lead = winnerScore - loserScore
      const isDecidingSet = maxSets > 1 && t1Sets === setsToWin - 1 && t2Sets === setsToWin - 1

      if (isDecidingSet && hasMatchTiebreak) {
        if (winnerScore < matchTiebreakPoints || lead < 2) {
          throw new AppError(
            400,
            `Match tiebreak not finished: ${p1}-${p2}. Need ${matchTiebreakPoints} and win by 2.`
          )
        }
      } else {
        const isTiebreakWin =
          !isAdvantageSet && winnerScore === gamesPerSet + 1 && loserScore === gamesPerSet
        if (winnerScore < gamesPerSet) {
          throw new AppError(400, `Set not finished: ${p1}-${p2}. Target is ${gamesPerSet} games.`)
        }
        if (!isTiebreakWin && lead < 2) {
          throw new AppError(400, `Invalid tennis/padel set score: ${p1}-${p2}.`)
        }
      }

      if (p1 > p2) t1Sets++
      else t2Sets++
    }
  } else {
    // Rally-set sports: Volleyball, Beach Volleyball, Pickleball, Badminton, Table Tennis
    const defaultTarget =
      sportType === "pickleball" || sportType === "table_tennis"
        ? 11
        : sportType === "beach_volleyball" || sportType === "badminton"
        ? 21
        : 25
    const defaultDeciding =
      sportType === "pickleball" || sportType === "table_tennis"
        ? 11
        : sportType === "badminton"
        ? 21
        : 15
    const regularTarget = Number(rules.points_per_set) || defaultTarget
    const decidingTarget = Number(rules.deciding_set_points) || defaultDeciding
    const cap = rules.point_cap
      ? Number(rules.point_cap)
      : sportType === "badminton"
      ? 30
      : undefined

    for (let i = 0; i < setHistory.length; i++) {
      const [p1, p2] = assertValidScores(setHistory[i].team1, setHistory[i].team2)
      const isDecidingSet = maxSets > 1 && t1Sets === setsToWin - 1 && t2Sets === setsToWin - 1
      const target = isDecidingSet ? decidingTarget : regularTarget
      const winnerScore = Math.max(p1, p2)
      const loserScore = Math.min(p1, p2)
      const lead = winnerScore - loserScore

      if (winnerScore < target && (!cap || winnerScore < cap)) {
        throw new AppError(
          400,
          `Set not finished: ${p1}-${p2}. Target is ${target}${cap ? ` (Cap: ${cap})` : ""}.`
        )
      }
      if (cap && winnerScore === cap) {
        if (p1 > cap || p2 > cap) {
          throw new AppError(400, `Score exceeds cap ${cap}.`)
        }
      } else {
        if (lead < 2) {
          throw new AppError(400, "Must win by 2 unless Cap is reached.")
        }
        if (winnerScore > target && lead !== 2) {
          throw new AppError(400, `Impossible score: ${p1}-${p2}.`)
        }
      }
      if (p1 > p2) t1Sets++
      else t2Sets++
    }
  }

  if (t1Sets < setsToWin && t2Sets < setsToWin) {
    throw new AppError(
      400,
      `Match not yet finished. Sets: ${t1Sets}-${t2Sets}. Need ${setsToWin} to win.`
    )
  }

  return {
    t1Sets,
    t2Sets,
    winnerIdx: t1Sets > t2Sets ? 0 : 1,
  }
}

serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    // Verify caller identity BEFORE querying the database (prevents pre-auth existence oracle)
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

    const body = await req.json()
    const matchId = body?.matchId
    const isWalkover = Boolean(body?.walkover)
    const walkoverWinnerIdx = body?.winnerIndex
    const walkoverReason =
      typeof body?.walkoverReason === "string" ? body.walkoverReason.trim().slice(0, 200) : undefined
    const setHistory = body?.setHistory

    if (!matchId) {
      throw new AppError(400, "Invalid request: matchId is required.")
    }
    if (isWalkover) {
      if (walkoverWinnerIdx !== 0 && walkoverWinnerIdx !== 1) {
        throw new AppError(400, "Invalid walkover: winnerIndex must be 0 or 1.")
      }
    } else if (!Array.isArray(setHistory)) {
      throw new AppError(400, "Invalid request: setHistory is required.")
    }

    // Fetch Match and Tournament Rules
    const { data: match, error: fetchError } = await supabase
      .from("matches")
      .select("*, tournaments(*)")
      .eq("id", matchId)
      .single()

    if (fetchError || !match) {
      throw new AppError(404, "Match not found.")
    }

    const isOrganizer = user.id === match.organizer_id
    const isAcceptedUmpire = user.id === match.umpire_id && match.umpire_invite_status === "accepted"

    if (!isOrganizer && !isAcceptedUmpire) {
      return jsonError(
        403,
        "Forbidden: Only the match organizer or accepted umpire can finalize this match",
        corsHeaders
      )
    }

    if (match.status === "completed") {
      return jsonError(409, "Conflict: Match is already completed", corsHeaders)
    }
    if (match.status === "cancelled") {
      return jsonError(409, "Conflict: Cannot finalize a cancelled match", corsHeaders)
    }

    // Priority: Match settings > Tournament Round overrides > Tournament Default settings > Sport defaults
    const sportDefaults: Record<string, Record<string, unknown>> = {
      Tennis: { max_sets: 3, points_per_set: 6 },
      Padel: { max_sets: 3, points_per_set: 6, no_ad: true },
      Volleyball: { max_sets: 5, points_per_set: 25, deciding_set_points: 15 },
      "Beach Volleyball": { max_sets: 3, points_per_set: 21, deciding_set_points: 15 },
      Pickleball: { max_sets: 3, points_per_set: 11, deciding_set_points: 11 },
      Badminton: { max_sets: 3, points_per_set: 21, deciding_set_points: 21, point_cap: 30 },
      "Table Tennis": { max_sets: 5, points_per_set: 11, deciding_set_points: 11 },
      Football: { period_duration: 45, half_minutes: 45 },
      Futsal: { period_duration: 20, half_minutes: 20 },
      Basketball: { period_duration: 10 },
    }
    const baseDefaults = sportDefaults[match.sport_type] || { max_sets: 3, points_per_set: 25 }
    const tournamentSettings = match.tournaments?.settings || {}
    const rules =
      match.settings && Object.keys(match.settings).length > 0
        ? { ...baseDefaults, ...match.settings }
        : {
            ...baseDefaults,
            ...(tournamentSettings.default || {}),
            ...(tournamentSettings.overrides?.[match.round_number] || {}),
          }

    let t1Sets = 0
    let t2Sets = 0
    let winnerIdx: number | null = null

    if (isWalkover) {
      winnerIdx = walkoverWinnerIdx
    } else {
      const validated = validateMatchCompletion(
        match.sport_type,
        setHistory,
        rules,
        Boolean(match.group_label)
      )
      t1Sets = validated.t1Sets
      t2Sets = validated.t2Sets
      winnerIdx = validated.winnerIdx
    }

    // 3. SECURE ADVANCEMENT
    const loserIdx = winnerIdx === null ? null : winnerIdx === 0 ? 1 : 0
    const winner = winnerIdx !== null ? match.participants?.[winnerIdx] : null
    const loser = loserIdx !== null ? match.participants?.[loserIdx] : null

    if (!isWalkover && winnerIdx !== null && !winner) {
      throw new AppError(400, "Could not determine winner from participants list.")
    }
    if (isWalkover && !winner) {
      throw new AppError(400, "Could not determine walkover winner from participants list.")
    }

    const updatedScores = isWalkover
      ? {
          ...(match.scores || {}),
          walkover: true,
          winner_index: winnerIdx,
          ...(walkoverReason ? { walkover_reason: walkoverReason } : {}),
        }
      : {
          ...(match.scores || {}),
          final_history: setHistory,
          final_sets: [t1Sets, t2Sets],
        }

    // Atomic conditional update prevents TOCTOU race where two concurrent requests both see non-completed
    const { data: updatedMatch, error: updateError } = await supabase
      .from("matches")
      .update({
        status: "completed",
        scores: updatedScores,
      })
      .eq("id", matchId)
      .neq("status", "completed")
      .select("id")
      .maybeSingle()

    if (updateError) {
      console.error("[finalize-match] Failed to update match:", updateError)
      throw new AppError(500, "Failed to update match.")
    }

    if (!updatedMatch) {
      return jsonError(409, "Conflict: Match is already completed", corsHeaders)
    }

    const advanceSlot = async (
      targetMatchId: string,
      slotIdx: number | null,
      participant: unknown,
      findEmptySlot = false
    ) => {
      const { error: rpcErr } = await supabase.rpc("set_match_participant_slot", {
        p_match_id: targetMatchId,
        p_slot_idx: slotIdx,
        p_participant: participant,
        p_find_empty_slot: findEmptySlot,
      })
      if (rpcErr) {
        console.error("[finalize-match] Failed to advance participant:", rpcErr)
        throw new AppError(500, "Failed to advance bracket participant.")
      }
    }

    const tournamentType = match.tournaments?.settings?.stage_1?.type

    // --- CASE A: WINNERS BRACKET (DOUBLE ELIMINATION) ---
    if (match.bracket_type === "main" && tournamentType === "double_elimination") {
      const nextRound = match.round_number + 1
      const nextOrder = Math.ceil(match.match_order / 2)
      const { data: nextWinnersMatch } = await supabase
        .from("matches")
        .select("id")
        .eq("tournament_id", match.tournament_id)
        .eq("bracket_type", "main")
        .eq("round_number", nextRound)
        .eq("match_order", nextOrder)
        .maybeSingle()

      if (nextWinnersMatch) {
        const slotIdx = match.match_order % 2 === 1 ? 0 : 1
        await advanceSlot(nextWinnersMatch.id, slotIdx, winner)
      } else {
        const { data: grandFinal } = await supabase
          .from("matches")
          .select("id")
          .eq("tournament_id", match.tournament_id)
          .eq("bracket_type", "grand_final")
          .maybeSingle()
        if (grandFinal) {
          await advanceSlot(grandFinal.id, 0, winner)
        }
      }

      // 2. Loser drops to Losers Bracket
      let destinationRound: number
      let destinationOrder: number

      if (match.round_number === 1) {
        destinationRound = 1
        destinationOrder = Math.ceil(match.match_order / 2)
      } else {
        destinationRound = match.round_number * 2 - 2
        destinationOrder = match.match_order
      }

      const { data: losersMatch } = await supabase
        .from("matches")
        .select("id")
        .eq("tournament_id", match.tournament_id)
        .eq("bracket_type", "losers")
        .eq("round_number", destinationRound)
        .eq("match_order", destinationOrder)
        .maybeSingle()

      if (losersMatch && loser) {
        await advanceSlot(losersMatch.id, null, loser, true)
      }
    }
    // --- CASE B: LOSERS BRACKET (DOUBLE ELIMINATION) ---
    else if (match.bracket_type === "losers" && tournamentType === "double_elimination") {
      const nextRound = match.round_number + 1
      const isDroppingInRound = match.round_number % 2 === 1
      const nextOrder = isDroppingInRound ? match.match_order : Math.ceil(match.match_order / 2)

      const { data: nextLosersMatch } = await supabase
        .from("matches")
        .select("id")
        .eq("tournament_id", match.tournament_id)
        .eq("bracket_type", "losers")
        .eq("round_number", nextRound)
        .eq("match_order", nextOrder)
        .maybeSingle()

      if (nextLosersMatch) {
        const slotIdx = isDroppingInRound ? 1 : match.match_order % 2 === 1 ? 0 : 1
        await advanceSlot(nextLosersMatch.id, slotIdx, winner)
      } else {
        const { data: grandFinal } = await supabase
          .from("matches")
          .select("id")
          .eq("tournament_id", match.tournament_id)
          .eq("bracket_type", "grand_final")
          .maybeSingle()
        if (grandFinal) {
          await advanceSlot(grandFinal.id, 1, winner)
        }
      }
    }
    // --- CASE C: SINGLE ELIMINATION / MAIN ---
    else if (!match.group_label && match.tournaments?.settings?.stage_1?.type !== "league") {
      const nextRound = match.round_number + 1
      const nextOrder = Math.ceil(match.match_order / 2)
      const { data: nextMatch } = await supabase
        .from("matches")
        .select("id")
        .eq("tournament_id", match.tournament_id)
        .eq("bracket_type", match.bracket_type)
        .eq("round_number", nextRound)
        .eq("match_order", nextOrder)
        .maybeSingle()

      if (nextMatch) {
        const slotIdx = match.match_order % 2 === 1 ? 0 : 1
        await advanceSlot(nextMatch.id, slotIdx, winner)
      }
    }

    return jsonResponse({ success: true }, 200, corsHeaders)
  } catch (err) {
    return handleEdgeError(err, "finalize-match", corsHeaders)
  }
})
