// supabase/functions/delete-account/index.ts
import { serve } from "https://deno.land/std@0.168.0/http/server.ts"
import { createClient } from "https://esm.sh/@supabase/supabase-js@2"
import Stripe from "https://esm.sh/stripe@11.1.0?target=deno"
import { getCorsHeaders, handleCorsPreflight } from "../_shared/cors.ts"
import { AppError, handleEdgeError, jsonError, jsonResponse } from "../_shared/errors.ts"

const ACTIVE_STRIPE_STATUSES = ["active", "trialing", "past_due", "incomplete", "unpaid"]

serve(async (req) => {
  const preflight = handleCorsPreflight(req)
  if (preflight) return preflight

  const corsHeaders = getCorsHeaders(req)

  try {
    const authHeader = req.headers.get("Authorization")
    if (!authHeader) {
      return jsonError(401, "Missing Authorization header", corsHeaders)
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? ""
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? ""

    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey)
    const token = authHeader.replace(/^Bearer\s+/i, "")
    const { data: { user }, error: authError } = await supabaseAdmin.auth.getUser(token)

    if (authError || !user) {
      return jsonError(401, "Invalid or expired auth token", corsHeaders)
    }

    // Pre-flight checks matching delete_user_account() so we never cancel Stripe
    // if the account cannot be deleted due to active tournaments or matches.
    const { count: activeTournaments, error: tourneyErr } = await supabaseAdmin
      .from("tournaments")
      .select("id", { count: "exact", head: true })
      .eq("organizer_id", user.id)
      .in("status", ["pending", "ongoing"])

    if (tourneyErr) throw tourneyErr
    if ((activeTournaments ?? 0) > 0) {
      throw new AppError(
        400,
        "Cannot delete account while you have active or pending tournaments. Please complete or cancel them first."
      )
    }

    const { count: activeMatches, error: matchErr } = await supabaseAdmin
      .from("matches")
      .select("id", { count: "exact", head: true })
      .eq("organizer_id", user.id)
      .in("status", ["scheduled", "ongoing"])

    if (matchErr) throw matchErr
    if ((activeMatches ?? 0) > 0) {
      throw new AppError(
        400,
        "Cannot delete account while you have ongoing matches. Please finish or cancel them first."
      )
    }

    // Cancel any active Stripe subscriptions before deleting the user record
    // so the user_id <-> stripe_customer_id mapping is never severed while billing continues.
    const { data: stripeSubs, error: subErr } = await supabaseAdmin
      .from("subscriptions")
      .select("id, stripe_subscription_id, status")
      .eq("user_id", user.id)
      .eq("provider", "stripe")
      .not("stripe_subscription_id", "is", null)
      .in("status", ACTIVE_STRIPE_STATUSES)

    if (subErr) throw subErr

    if (stripeSubs && stripeSubs.length > 0) {
      const stripeSecretKey = Deno.env.get("STRIPE_SECRET_KEY")
      if (!stripeSecretKey) {
        throw new AppError(500, "Stripe configuration missing; cannot cancel active subscription.")
      }

      const stripe = new Stripe(stripeSecretKey, {
        apiVersion: "2022-11-15",
        httpClient: Stripe.createFetchHttpClient(),
      })

      for (const sub of stripeSubs) {
        const subId = sub.stripe_subscription_id as string
        try {
          const existing = await stripe.subscriptions.retrieve(subId)
          if (existing.status !== "canceled") {
            await stripe.subscriptions.cancel(subId)
          }
        } catch (stripeErr: any) {
          // If Stripe already deleted/removed the subscription, proceed; otherwise abort.
          if (stripeErr?.code !== "resource_missing" && stripeErr?.statusCode !== 404) {
            throw new AppError(502, "Failed to cancel active Stripe subscription. Account was not deleted.")
          }
        }

        await supabaseAdmin
          .from("subscriptions")
          .update({ status: "canceled", cancel_at_period_end: false, updated_at: new Date().toISOString() })
          .eq("id", sub.id)
      }
    }

    // Execute the GDPR anonymization + auth.users deletion RPC as the authenticated user
    const userClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authHeader } },
    })

    const { error: rpcError } = await userClient.rpc("delete_user_account")
    if (rpcError) {
      throw new AppError(400, rpcError.message)
    }

    return jsonResponse({ deleted: true }, 200, corsHeaders)
  } catch (err) {
    return handleEdgeError(err, "delete-account", corsHeaders)
  }
})
