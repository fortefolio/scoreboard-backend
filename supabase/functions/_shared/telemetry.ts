// supabase/functions/_shared/telemetry.ts
import type { SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2"

export async function trackDailyUsage(
  supabaseAdmin: SupabaseClient,
  metricKey: string,
  delta = 1
): Promise<void> {
  try {
    await supabaseAdmin.rpc("increment_daily_usage_counter", {
      p_metric_key: metricKey,
      p_delta: delta,
    })
  } catch (err) {
    console.warn("[telemetry] increment_daily_usage_counter failed:", err)
  }
}

export async function logWebhookEvent(
  supabaseAdmin: SupabaseClient,
  params: {
    provider: "stripe" | "revenuecat"
    eventId?: string | null
    eventType: string
    status: "processed" | "failed"
    errorMessage?: string | null
  }
): Promise<void> {
  try {
    await supabaseAdmin.from("webhook_events").insert({
      provider: params.provider,
      event_id: params.eventId ?? null,
      event_type: params.eventType,
      status: params.status,
      error_message: params.errorMessage ? params.errorMessage.slice(0, 500) : null,
    })
  } catch (err) {
    console.warn("[telemetry] logWebhookEvent failed:", err)
  }
}

export async function logOpsError(
  supabaseAdmin: SupabaseClient,
  source: string,
  message: string,
  metadata: Record<string, unknown> = {}
): Promise<void> {
  try {
    await supabaseAdmin.from("ops_error_logs").insert({
      source,
      message: message.slice(0, 500),
      metadata,
    })
  } catch (err) {
    console.warn("[telemetry] logOpsError failed:", err)
  }
}
