import { splitSetCookieHeader } from "better-auth/cookies";
import type { HttpRouter } from "convex/server";
import { httpAction } from "./_generated/server";
import { internal } from "./_generated/api";
import { createAuth } from "./auth";

const valid = (s: string | null): s is string =>
  !!s && /^[A-Za-z0-9_-]{43}$/.test(s);
const base64url = (bytes: Uint8Array) =>
  btoa(String.fromCharCode(...bytes))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const sha = async (s: string) =>
  base64url(
    new Uint8Array(
      await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)),
    ),
  );
const headers = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
};
const error = (message: string, status = 400) =>
  Response.json({ message }, { status, headers });
const scheme = "jotringauth://login/complete";
const googleEnabled = () =>
  !!(process.env.GOOGLE_CLIENT_ID && process.env.GOOGLE_CLIENT_SECRET);

function flowCookie(origin: string) {
  const secure = origin.startsWith("https://");
  return {
    name: secure ? "__Host-jotring-login" : "jotring-login",
    flags: "; Path=/; HttpOnly; SameSite=Lax" + (secure ? "; Secure" : ""),
  };
}

export function registerNativeLogin(http: HttpRouter) {
  http.route({
    path: "/v1/login/providers",
    method: "GET",
    handler: httpAction(async () =>
      Response.json(
        {
          google: googleEnabled(),
          apple: process.env.JOTRING_APPLE_BUNDLE_ID || null,
        },
        { headers },
      ),
    ),
  });
  http.route({
    path: "/v1/login/google",
    method: "GET",
    handler: httpAction(async (ctx, req) => {
      const params = new URL(req.url).searchParams;
      const challenge = params.get("challenge"),
        state = params.get("state");
      if (!valid(challenge) || !valid(state))
        return error("Invalid sign-in request.");
      if (!googleEnabled())
        return new Response(null, {
          status: 302,
          headers: {
            ...headers,
            Location: scheme + "?error=unavailable&state=" + state,
          },
        });
      const origin = process.env.CONVEX_SITE_URL!;
      const callbackURL = new URL("/v1/login/complete", origin);
      // Only Better Auth gets the completion nonce before the provider callback.
      // An existing browser session alone cannot finish a newly started Google flow.
      const finish = base64url(crypto.getRandomValues(new Uint8Array(32)));
      callbackURL.search = new URLSearchParams({
        challenge,
        state,
        finish,
      }).toString();
      const res = await createAuth(ctx).api.signInSocial({
        body: {
          provider: "google",
          callbackURL: callbackURL.href,
          errorCallbackURL: origin + "/v1/login/error?state=" + state,
          disableRedirect: true,
        },
        asResponse: true,
      });
      const { url } = await res.json();
      if (
        !res.ok ||
        typeof url !== "string" ||
        new URL(url).origin !== "https://accounts.google.com"
      )
        return error("Google sign-in could not start.", 502);
      const out = new Headers({ ...headers, Location: url });
      // Forward Better Auth's state/PKCE cookies to the system browser.
      for (const cookie of splitSetCookieHeader(
        res.headers.get("set-cookie") || "",
      ))
        out.append("Set-Cookie", cookie);
      const flow = flowCookie(origin);
      out.append(
        "Set-Cookie",
        flow.name +
          "=" +
          (await sha(state + "." + challenge + "." + finish)) +
          flow.flags +
          "; Max-Age=600",
      );
      return new Response(null, { status: 302, headers: out });
    }),
  });
  http.route({
    path: "/v1/login/error",
    method: "GET",
    handler: httpAction(async (_, req) => {
      const state = new URL(req.url).searchParams.get("state");
      if (!valid(state)) return error("Invalid sign-in request.");
      return new Response(null, {
        status: 302,
        headers: {
          ...headers,
          Location: scheme + "?error=declined&state=" + state,
        },
      });
    }),
  });
  http.route({
    path: "/v1/login/complete",
    method: "GET",
    handler: httpAction(async (ctx, req) => {
      const params = new URL(req.url).searchParams;
      const challenge = params.get("challenge"),
        state = params.get("state");
      if (!valid(challenge) || !valid(state))
        return error("Invalid sign-in request.");
      const finish = params.get("finish");
      if (!valid(finish)) return error("Invalid sign-in request.");
      const flow = flowCookie(process.env.CONVEX_SITE_URL!);
      const expected =
        flow.name + "=" + (await sha(state + "." + challenge + "." + finish));
      if (
        !req.headers
          .get("cookie")
          ?.split(";")
          .some((cookie) => cookie.trim() === expected)
      )
        return error("Sign-in expired.", 401);
      const { token } = await createAuth(ctx).api.generateOneTimeToken({
        headers: new Headers({ cookie: req.headers.get("cookie")! }),
      });
      const code = base64url(crypto.getRandomValues(new Uint8Array(32)));
      await ctx.runMutation(internal.loginGrants.create, {
        hash: await sha(code),
        challenge,
        token,
      });
      return new Response(null, {
        status: 302,
        headers: {
          ...headers,
          "Set-Cookie": flow.name + "=" + flow.flags + "; Max-Age=0",
          Location: scheme + "?" + new URLSearchParams({ code, state }),
        },
      });
    }),
  });
  http.route({
    path: "/v1/login/exchange",
    method: "POST",
    handler: httpAction(async (ctx, req) => {
      const body = await req.json().catch(() => null);
      if (!valid(body?.code) || !valid(body?.verifier))
        return error("Invalid sign-in request.");
      const token = await ctx.runMutation(internal.loginGrants.consume, {
        hash: await sha(body.code),
        challenge: await sha(body.verifier),
      });
      if (!token) return error("Sign-in expired. Try again.", 401);
      const res = await createAuth(ctx).api.verifyOneTimeToken({
        body: { token },
        asResponse: true,
      });
      const bearer = res.headers.get("set-auth-token");
      if (!res.ok || !bearer) return error("Sign-in expired. Try again.", 401);
      const { user } = await res.json();
      return Response.json(
        { user: { id: user.id, email: user.email } },
        { headers: { ...headers, "set-auth-token": bearer } },
      );
    }),
  });
}
