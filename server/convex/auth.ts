import { createClient, type GenericCtx } from "@convex-dev/better-auth";
import { convex } from "@convex-dev/better-auth/plugins";
import { betterAuth } from "better-auth/minimal";
import { oneTimeToken } from "better-auth/plugins/one-time-token";
import { bearer } from "better-auth/plugins/bearer";
import { components } from "./_generated/api";
import type { DataModel } from "./_generated/dataModel";
import authConfig from "./auth.config";

export const authComponent = createClient<DataModel>(components.betterAuth);
export const createAuth = (ctx: GenericCtx<DataModel>) =>
  betterAuth({
    appName: "Jotring",
    baseURL: process.env.CONVEX_SITE_URL,
    emailAndPassword: { enabled: false },
    disabledPaths: [
      "/sign-up/email", "/sign-in/email", "/set-password", "/change-password",
      "/verify-password", "/request-password-reset", "/reset-password",
      "/one-time-token/generate", "/one-time-token/verify",
    ],
    secret: process.env.BETTER_AUTH_SECRET,
    database: authComponent.adapter(ctx),
    socialProviders: {
      ...(process.env.GOOGLE_CLIENT_ID && process.env.GOOGLE_CLIENT_SECRET
        ? {
            google: {
              clientId: process.env.GOOGLE_CLIENT_ID,
              clientSecret: process.env.GOOGLE_CLIENT_SECRET,
              prompt: "select_account",
              disableSignUp: process.env.JOTRING_DISABLE_SIGNUP === "true",
            },
          }
        : {}),
      ...(process.env.JOTRING_APPLE_BUNDLE_ID
        ? {
            apple: {
              clientId: process.env.JOTRING_APPLE_BUNDLE_ID,
              audience: [
                process.env.JOTRING_APPLE_BUNDLE_ID,
                ...(process.env.JOTRING_APPLE_MAC_BUNDLE_ID ? [process.env.JOTRING_APPLE_MAC_BUNDLE_ID] : []),
              ],
              disableSignUp: process.env.JOTRING_DISABLE_SIGNUP === "true",
            },
          }
        : {}),
    },
    session: { expiresIn: 60 * 60 * 24 * 30 },
    rateLimit: { enabled: true, storage: "database" },
    plugins: [
      oneTimeToken({
        expiresIn: 2,
        storeToken: "hashed",
        disableClientRequest: true,
      }),
      bearer({ requireSignature: true }),
      convex({ authConfig }),
    ],
  });
