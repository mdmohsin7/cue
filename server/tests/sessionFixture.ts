// Copy into convex/ only in a disposable loopback checkout (see Test in README).
import { internalAction } from "./_generated/server";
import { v } from "convex/values";
import { betterAuth } from "better-auth/minimal";
import { testUtils } from "better-auth/plugins";
import { createAuth } from "./auth";

export const issue = internalAction({
  args: { existingUser: v.optional(v.string()) },
  handler: async (ctx, { existingUser }) => {
    const server = process.env.CONVEX_SITE_URL!;
    if (!["localhost", "127.0.0.1", "[::1]"].includes(new URL(server).hostname))
      throw new Error("Disposable loopback deployments only");
    const options = createAuth(ctx).options;
    const auth = betterAuth({ ...options, plugins: [...options.plugins, testUtils()] });
    const { test } = await auth.$context;
    const userId = existingUser ?? (await test.saveUser(test.createUser({
      email: crypto.randomUUID() + "@example.invalid", emailVerified: true,
    }))).id;
    const { user, cookies } = await test.login({ userId });
    const cookie = cookies[0];
    return { server, user: user.id, email: user.email, token: cookie.value,
      cookie: cookie.name + "=" + cookie.value };
  },
});
