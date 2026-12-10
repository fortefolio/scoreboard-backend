import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { timingSafeEqual } from "../_shared/auth.ts";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function mapStoreToProvider(store?: string): "apple" | "google" {
  return store === "PLAY_STORE" ? "google" : "apple";
}

function mapProductToPlanType(productId?: string): "monthly" | "annual" {
  const id = (productId || "").toLowerCase();
  if (id.includes("annual") || id.includes("year") || id.includes("yearly")) {
    return "annual";
  }
  return "monthly";
}

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), {
      status: 405,
      headers: { "Content-Type": "application/json" },
    });
  }

  const expectedSecret = Deno.env.get("REVENUECAT_WEBHOOK_SECRET")?.trim();
  const authHeader = req.headers.get("Authorization") ?? "";
  if (!expectedSecret || !timingSafeEqual(authHeader, `Bearer ${expectedSecret}`)) {
    return new Response(JSON.stringify({ error: "Unauthorized" }), {
      status: 401,
      headers: { "Content-Type": "application/json" },
    });
  }

  const payload = await req.json().catch(() => null);
  const event = payload?.event;
  if (!event || typeof event !== "object") {
    return new Response(JSON.stringify({ error: "Invalid webhook payload" }), {
      status: 400,
      headers: { "Content-Type": "application/json" },
    });
  }

  const userId = String(event.app_user_id || "").trim();
  if (!UUID_RE.test(userId)) {
    // Ignore anonymous RevenueCat IDs ($RCAnonymousID:...) gracefully
    return new Response(JSON.stringify({ received: true, ignored: "non_uuid_user" }), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
  );

  const provider = mapStoreToProvider(event.store);
  const planType = mapProductToPlanType(event.product_id);
  const periodEndIso =
    typeof event.expiration_at_ms === "number"
      ? new Date(event.expiration_at_ms).toISOString()
      : null;
  const nowIso = new Date().toISOString();

  switch (event.type) {
    case "INITIAL_PURCHASE":
    case "RENEWAL":
    case "PRODUCT_CHANGE":
    case "UNCANCELLATION":
    case "NON_RENEWING_PURCHASE": {
      await supabase.from("subscriptions").upsert(
        {
          user_id: userId,
          provider,
          status: "active",
          plan_type: planType,
          current_period_end: periodEndIso,
          cancel_at_period_end: false,
          updated_at: nowIso,
        },
        { onConflict: "user_id,provider" }
      );
      break;
    }
    case "CANCELLATION": {
      await supabase
        .from("subscriptions")
        .update({
          cancel_at_period_end: true,
          ...(periodEndIso ? { current_period_end: periodEndIso } : {}),
          updated_at: nowIso,
        })
        .eq("user_id", userId)
        .eq("provider", provider);
      break;
    }
    case "BILLING_ISSUE": {
      await supabase
        .from("subscriptions")
        .update({ status: "past_due", updated_at: nowIso })
        .eq("user_id", userId)
        .eq("provider", provider);
      break;
    }
    case "EXPIRATION":
    case "SUBSCRIPTION_PAUSED": {
      await supabase
        .from("subscriptions")
        .update({ status: "expired", updated_at: nowIso })
        .eq("user_id", userId)
        .eq("provider", provider);
      break;
    }
    default:
      break;
  }

  // Recompute user's subscription_tier from all active subscriptions
  const { data: subs } = await supabase
    .from("subscriptions")
    .select("id, status, current_period_end")
    .eq("user_id", userId)
    .eq("status", "active");

  const now = new Date();
  const hasActiveSub = (subs ?? []).some(
    (s: any) => !s.current_period_end || new Date(s.current_period_end) > now
  );

  await supabase
    .from("users")
    .update({ subscription_tier: hasActiveSub ? "pro" : "free", updated_at: nowIso })
    .eq("id", userId);

  return new Response(JSON.stringify({ received: true }), {
    status: 200,
    headers: { "Content-Type": "application/json" },
  });
});
