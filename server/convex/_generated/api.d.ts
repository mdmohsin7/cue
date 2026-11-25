/* eslint-disable */
/**
 * Generated `api` utility.
 *
 * THIS CODE IS AUTOMATICALLY GENERATED.
 *
 * To regenerate, run `npx convex dev`.
 * @module
 */

import type * as audio from "../audio.js";
import type * as auth from "../auth.js";
import type * as capture from "../capture.js";
import type * as chat from "../chat.js";
import type * as chatStore from "../chatStore.js";
import type * as http from "../http.js";
import type * as lib_speech from "../lib/speech.js";
import type * as loginGrants from "../loginGrants.js";
import type * as mcpOAuth from "../mcpOAuth.js";
import type * as mcpStore from "../mcpStore.js";
import type * as models from "../models.js";
import type * as nativeLogin from "../nativeLogin.js";
import type * as notebookMcp from "../notebookMcp.js";
import type * as notes from "../notes.js";

import type {
  ApiFromModules,
  FilterApi,
  FunctionReference,
} from "convex/server";

declare const fullApi: ApiFromModules<{
  audio: typeof audio;
  auth: typeof auth;
  capture: typeof capture;
  chat: typeof chat;
  chatStore: typeof chatStore;
  http: typeof http;
  "lib/speech": typeof lib_speech;
  loginGrants: typeof loginGrants;
  mcpOAuth: typeof mcpOAuth;
  mcpStore: typeof mcpStore;
  models: typeof models;
  nativeLogin: typeof nativeLogin;
  notebookMcp: typeof notebookMcp;
  notes: typeof notes;
}>;

/**
 * A utility for referencing Convex functions in your app's public API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = api.myModule.myFunction;
 * ```
 */
export declare const api: FilterApi<
  typeof fullApi,
  FunctionReference<any, "public">
>;

/**
 * A utility for referencing Convex functions in your app's internal API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = internal.myModule.myFunction;
 * ```
 */
export declare const internal: FilterApi<
  typeof fullApi,
  FunctionReference<any, "internal">
>;

export declare const components: {
  betterAuth: import("@convex-dev/better-auth/_generated/component.js").ComponentApi<"betterAuth">;
};
