import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { JWT } from "https://esm.sh/google-auth-library@8.7.0";
import {
  dispatchPushNotifications,
  shouldDispatchWebhook,
  type ApnsConfig,
  type WebhookPayload,
} from "./dispatch.ts";
import { timingSafeEqual } from "../_shared/auth.ts";

const getAccessToken = async (serviceAccount: any) => {
  const jwtClient = new JWT(
    serviceAccount.client_email,
    null,
    serviceAccount.private_key,
    ["https://www.googleapis.com/auth/firebase.messaging"]
  );
  const tokens = await jwtClient.authorize();
  return tokens.access_token;
};

function loadFcmServiceAccount(): Record<string, any> | null {
  const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT")?.trim();
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch (err) {
    console.error("Invalid FIREBASE_SERVICE_ACCOUNT JSON:", err);
    return null;
  }
}

function loadApnsConfig(): ApnsConfig | null {
  const keyId = Deno.env.get("APNS_KEY_ID")?.trim() ?? "";
  const teamId = Deno.env.get("APNS_TEAM_ID")?.trim() ?? "";
  const privateKeyPem = Deno.env.get("APNS_PRIVATE_KEY")?.trim() ?? "";
  const bundleId = Deno.env.get("APNS_BUNDLE_ID")?.trim() || "com.skorbrd.scoreboard";

  if (!keyId || !teamId || !privateKeyPem) {
    return null;
  }

  return { keyId, teamId, privateKeyPem, bundleId };
}

serve(async (req) => {
  const authHeader = req.headers.get("Authorization") ?? "";
  const webhookSecret = req.headers.get("X-Webhook-Secret") ?? "";
  const expectedSecret = Deno.env.get("INTERNAL_WEBHOOK_SECRET");
  const expectedServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");

  const isServiceRole = Boolean(
    expectedServiceKey && timingSafeEqual(authHeader, `Bearer ${expectedServiceKey}`)
  );
  const isValidSecret = Boolean(
    expectedSecret && timingSafeEqual(webhookSecret, expectedSecret)
  );

  if (!isServiceRole && !isValidSecret) {
    return new Response(JSON.stringify({ error: "Unauthorized: internal callers only" }), {
      headers: { "Content-Type": "application/json" },
      status: 401,
    });
  }

  const payload: WebhookPayload = await req.json();

  if (!shouldDispatchWebhook(payload)) {
    console.info("Notification event ignored", {
      type: payload.type,
      table: payload.table,
      read_at: payload.record?.read_at ?? null,
    });
    return new Response("Notification event ignored", { status: 200 });
  }

  const notification = payload.record!;
  const userId = notification.user_id;

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? ""
  );

  const [{ data: tokenData, error: tokenError }, { count: unreadCount }] = await Promise.all([
    supabase
      .from("user_tokens")
      .select("fcm_token")
      .eq("user_id", userId),
    supabase
      .from("notifications")
      .select("id", { count: "exact", head: true })
      .eq("user_id", userId)
      .is("read_at", null),
  ]);

  if (tokenError || !tokenData) {
    console.error("Error fetching tokens:", tokenError);
    return new Response("Error fetching tokens", { status: 500 });
  }

  const tokens = [...new Set(tokenData.map((t) => t.fcm_token))];
  if (tokens.length === 0) {
    return new Response("No tokens found for user", { status: 200 });
  }

  const serviceAccount = loadFcmServiceAccount();
  const apnsConfig = loadApnsConfig();
  const vapidPublicKey = Deno.env.get("VAPID_PUBLIC_KEY")?.trim() ?? "";
  const vapidPrivateKey = Deno.env.get("VAPID_PRIVATE_KEY")?.trim() ?? "";
  const vapidSubject = Deno.env.get("VAPID_SUBJECT")?.trim() || "mailto:support@skorbrd.com";

  let sendWebPush:
    | ((subscriptionJson: string, payload: string) => Promise<{ ok: boolean; invalidToken?: boolean; error?: string }>)
    | undefined;

  if (vapidPublicKey && vapidPrivateKey) {
    const webpush = (await import("https://esm.sh/web-push@3.6.7?target=deno")).default;
    webpush.setVapidDetails(vapidSubject, vapidPublicKey, vapidPrivateKey);
    sendWebPush = async (subscriptionJson, payload) => {
      try {
        const sub = JSON.parse(subscriptionJson);
        await webpush.sendNotification(sub, payload);
        return { ok: true };
      } catch (err: any) {
        const statusCode = err?.statusCode ?? err?.status;
        return {
          ok: false,
          invalidToken: statusCode === 404 || statusCode === 410,
          error: `WebPush error (${statusCode ?? "unknown"}): ${err?.message ?? String(err)}`,
        };
      }
    };
  }

  const summary = await dispatchPushNotifications(tokens, notification, {
    fcmProjectId: serviceAccount?.project_id,
    getFcmAccessToken: serviceAccount ? () => getAccessToken(serviceAccount) : undefined,
    apnsConfig,
    sendWebPush,
    badgeCount: unreadCount ?? 1,
  });

  if (summary.invalidTokens.length > 0) {
    const { error: cleanupError } = await supabase
      .from("user_tokens")
      .delete()
      .eq("user_id", userId)
      .in("fcm_token", summary.invalidTokens);
    if (cleanupError) {
      console.error("Failed to prune invalid push tokens:", cleanupError);
    }
  }

  console.info("Push dispatch summary", {
    userId,
    tokens: tokens.length,
    ...summary,
  });

  if (summary.errors.length > 0) {
    console.error("Push dispatch errors:", summary.errors);
  }

  return new Response(JSON.stringify(summary), {
    headers: { "Content-Type": "application/json" },
    status: 200,
  });
});
