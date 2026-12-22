// supabase/functions/get-stripe-prices/index.ts
import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import Stripe from "https://esm.sh/stripe@11.1.0?target=deno"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { handleEdgeError, jsonResponse } from "../_shared/errors.ts"

const stripe = new Stripe(Deno.env.get("STRIPE_SECRET_KEY") ?? "", {
  apiVersion: "2022-11-15",
  httpClient: Stripe.createFetchHttpClient(),
})

type PriceEntry = {
  id: string
  unitAmount: number
  currency: "eur" | "usd"
  interval: "month" | "year"
}

type PricesPayload = {
  eur: { monthly: PriceEntry | null; annual: PriceEntry | null; savingsPercent: number | null }
  usd: { monthly: PriceEntry | null; annual: PriceEntry | null; savingsPercent: number | null }
}

const CACHE_TTL_MS = 10 * 60 * 1000
let cachedPayload: { data: PricesPayload; expiresAt: number } | null = null

async function retrieveSafe(
  priceId: string | undefined,
  fallbackCurrency: "eur" | "usd",
  fallbackInterval: "month" | "year"
): Promise<PriceEntry | null> {
  const id = priceId?.trim()
  if (!id) return null
  const price = await stripe.prices.retrieve(id)
  if (typeof price.unit_amount !== "number") return null
  const currency = price.currency?.toLowerCase() === "usd" ? "usd" : fallbackCurrency
  const interval = price.recurring?.interval === "year" ? "year" : price.recurring?.interval === "month" ? "month" : fallbackInterval
  return {
    id: price.id,
    unitAmount: price.unit_amount,
    currency,
    interval,
  }
}

function calcSavings(monthly: PriceEntry | null, annual: PriceEntry | null): number | null {
  if (!monthly || !annual || monthly.unitAmount <= 0) return null
  const yearlyFromMonthly = monthly.unitAmount * 12
  const pct = Math.round(((yearlyFromMonthly - annual.unitAmount) / yearlyFromMonthly) * 100)
  return pct > 0 ? pct : null
}

serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    const now = Date.now()
    if (cachedPayload && cachedPayload.expiresAt > now) {
      return jsonResponse(cachedPayload.data, 200, {
        ...corsHeaders,
        "Cache-Control": "public, max-age=600, s-maxage=600",
      })
    }

    const [eurMonthly, eurAnnual, usdMonthly, usdAnnual] = await Promise.all([
      retrieveSafe(Deno.env.get("STRIPE_PRICE_MONTHLY_ID"), "eur", "month"),
      retrieveSafe(Deno.env.get("STRIPE_PRICE_ANNUAL_ID"), "eur", "year"),
      retrieveSafe(Deno.env.get("STRIPE_PRICE_MONTHLY_USD_ID"), "usd", "month"),
      retrieveSafe(Deno.env.get("STRIPE_PRICE_ANNUAL_USD_ID"), "usd", "year"),
    ])

    const payload: PricesPayload = {
      eur: {
        monthly: eurMonthly,
        annual: eurAnnual,
        savingsPercent: calcSavings(eurMonthly, eurAnnual),
      },
      usd: {
        monthly: usdMonthly,
        annual: usdAnnual,
        savingsPercent: calcSavings(usdMonthly, usdAnnual),
      },
    }

    cachedPayload = { data: payload, expiresAt: now + CACHE_TTL_MS }

    return jsonResponse(payload, 200, {
      ...corsHeaders,
      "Cache-Control": "public, max-age=600, s-maxage=600",
    })
  } catch (err) {
    return handleEdgeError(err, "get-stripe-prices", corsHeaders)
  }
})
