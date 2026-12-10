export interface AmericanoPlayer {
  id?: string;
  name: string;
}

export interface AmericanoPair {
  name: string;
  players: string[];
  player_ids?: (string | undefined)[];
}

export interface AmericanoMatchDraft {
  round_number: number;
  match_order: number;
  participants: [AmericanoPair, AmericanoPair];
}

export interface IndividualStanding {
  key: string;
  id?: string;
  name: string;
  points: number;
  pointsAgainst: number;
  diff: number;
  played: number;
  wins: number;
}

function makePair(a: AmericanoPlayer, b: AmericanoPlayer): AmericanoPair {
  return {
    name: `${a.name} / ${b.name}`,
    players: [a.name, b.name],
    ...(a.id || b.id ? { player_ids: [a.id, b.id] } : {}),
  };
}

/**
 * Generates Americano rotating-partner rounds.
 * - For multiples of 4 (4, 8, 12, 16...), generates N-1 rounds using Berger rotation
 *   where every court has 4 players (roster[i] + roster[n-1-i] vs roster[i+1] + roster[n-2-i]).
 * - For non-multiples of 4 (5, 6, 7, ...), rotates sit-outs fairly so every court is a full 2v2 match.
 */
export function buildAmericanoRounds(players: AmericanoPlayer[]): AmericanoMatchDraft[] {
  const n = players.length;
  if (n < 4) return [];

  const drafts: AmericanoMatchDraft[] = [];

  if (n % 4 === 0) {
    const roster = [...players];
    const numRounds = n - 1;
    const courts = n / 4;

    for (let r = 0; r < numRounds; r++) {
      let matchOrder = 1;
      for (let c = 0; c < courts; c++) {
        const idxA = c * 2;
        const idxB = n - 1 - c * 2;
        const idxC = c * 2 + 1;
        const idxD = n - 2 - c * 2;
        drafts.push({
          round_number: r + 1,
          match_order: matchOrder++,
          participants: [
            makePair(roster[idxA], roster[idxB]),
            makePair(roster[idxC], roster[idxD]),
          ],
        });
      }
      const last = roster.pop()!;
      roster.splice(1, 0, last);
    }
    return drafts;
  }

  // Non-multiple of 4: rotate sit-outs across N rounds so each round has floor(N/4) full courts
  const sitOutCount = n % 4;
  const activeCount = n - sitOutCount;
  const courts = activeCount / 4;

  for (let r = 0; r < n; r++) {
    const sittingIndices = new Set<number>();
    for (let s = 0; s < sitOutCount; s++) {
      sittingIndices.add((r * sitOutCount + s) % n);
    }
    const active = players.filter((_, idx) => !sittingIndices.has(idx));
    let matchOrder = 1;
    for (let c = 0; c < courts; c++) {
      const base = c * 4;
      const offset = r % 3;
      const p0 = active[base];
      const p1 = active[base + 1];
      const p2 = active[base + 2];
      const p3 = active[base + 3];
      const pair1 =
        offset === 0 ? makePair(p0, p1) : offset === 1 ? makePair(p0, p2) : makePair(p0, p3);
      const pair2 =
        offset === 0 ? makePair(p2, p3) : offset === 1 ? makePair(p1, p3) : makePair(p1, p2);
      drafts.push({
        round_number: r + 1,
        match_order: matchOrder++,
        participants: [pair1, pair2],
      });
    }
  }

  return drafts;
}

/**
 * Computes individual player standings from Americano / Mexicano matches.
 */
export function computeIndividualStandings(
  players: AmericanoPlayer[],
  matches: any[]
): IndividualStanding[] {
  const map = new Map<string, IndividualStanding>();

  const ensure = (name: string, id?: string): IndividualStanding => {
    const key = id || name.trim().toLowerCase();
    let entry = map.get(key);
    if (!entry) {
      entry = {
        key,
        id,
        name: name.trim(),
        points: 0,
        pointsAgainst: 0,
        diff: 0,
        played: 0,
        wins: 0,
      };
      map.set(key, entry);
    }
    return entry;
  };

  players.forEach((p) => ensure(p.name, p.id));

  for (const m of matches) {
    if (m.status !== "completed") continue;
    const homePts = Number(m.scores?.current?.home ?? 0);
    const awayPts = Number(m.scores?.current?.away ?? 0);
    const homeWon = homePts > awayPts;
    const awayWon = awayPts > homePts;

    const p0 = m.participants?.[0];
    const p1 = m.participants?.[1];

    const homePlayers: string[] = Array.isArray(p0?.players)
      ? p0.players
      : String(p0?.name || "")
          .split("/")
          .map((s) => s.trim())
          .filter(Boolean);
    const homeIds: (string | undefined)[] = Array.isArray(p0?.player_ids) ? p0.player_ids : [];

    const awayPlayers: string[] = Array.isArray(p1?.players)
      ? p1.players
      : String(p1?.name || "")
          .split("/")
          .map((s) => s.trim())
          .filter(Boolean);
    const awayIds: (string | undefined)[] = Array.isArray(p1?.player_ids) ? p1.player_ids : [];

    homePlayers.forEach((name, idx) => {
      const st = ensure(name, homeIds[idx]);
      st.points += homePts;
      st.pointsAgainst += awayPts;
      st.diff = st.points - st.pointsAgainst;
      st.played += 1;
      if (homeWon) st.wins += 1;
    });

    awayPlayers.forEach((name, idx) => {
      const st = ensure(name, awayIds[idx]);
      st.points += awayPts;
      st.pointsAgainst += homePts;
      st.diff = st.points - st.pointsAgainst;
      st.played += 1;
      if (awayWon) st.wins += 1;
    });
  }

  return Array.from(map.values()).sort((a, b) => {
    if (b.points !== a.points) return b.points - a.points;
    if (b.diff !== a.diff) return b.diff - a.diff;
    if (b.wins !== a.wins) return b.wins - a.wins;
    return a.name.localeCompare(b.name);
  });
}

/**
 * Generates a single Mexicano round (1st + 3rd vs 2nd + 4th per court).
 */
export function buildMexicanoRound(
  players: AmericanoPlayer[],
  existingMatches: any[],
  roundNumber: number
): AmericanoMatchDraft[] {
  const n = players.length;
  if (n < 4) return [];

  let ordered: AmericanoPlayer[];
  if (roundNumber === 1 || existingMatches.length === 0) {
    ordered = [...players];
  } else {
    const standings = computeIndividualStandings(players, existingMatches);
    // If N is not divisible by 4, sit out players with the most matches played (or lowest rank on tie)
    if (n % 4 !== 0) {
      const sitOutCount = n % 4;
      const byMostPlayed = [...standings].sort((a, b) => {
        if (b.played !== a.played) return b.played - a.played;
        return a.points - b.points;
      });
      const sittingKeys = new Set(byMostPlayed.slice(0, sitOutCount).map((s) => s.key));
      ordered = standings
        .filter((s) => !sittingKeys.has(s.key))
        .map((s) => ({ id: s.id, name: s.name }));
    } else {
      ordered = standings.map((s) => ({ id: s.id, name: s.name }));
    }
  }

  const courts = Math.floor(ordered.length / 4);
  const drafts: AmericanoMatchDraft[] = [];
  for (let c = 0; c < courts; c++) {
    const base = c * 4;
    const p1 = ordered[base];
    const p2 = ordered[base + 1];
    const p3 = ordered[base + 2];
    const p4 = ordered[base + 3];
    // Official Mexicano pairing: #1 + #3 vs #2 + #4
    drafts.push({
      round_number: roundNumber,
      match_order: c + 1,
      participants: [makePair(p1, p3), makePair(p2, p4)],
    });
  }

  return drafts;
}
