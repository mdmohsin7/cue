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
import type * as lib_calendarEvent from "../lib/calendarEvent.js";
import type * as lib_checklist from "../lib/checklist.js";
import type * as lib_firmware from "../lib/firmware.js";
import type * as lib_speech from "../lib/speech.js";
import type * as loginGrants from "../loginGrants.js";
import type * as models from "../models.js";
import type * as nativeLogin from "../nativeLogin.js";
import type * as notes from "../notes.js";
import type * as screenshots from "../screenshots.js";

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
  "lib/calendarEvent": typeof lib_calendarEvent;
  "lib/checklist": typeof lib_checklist;
  "lib/firmware": typeof lib_firmware;
  "lib/speech": typeof lib_speech;
  loginGrants: typeof loginGrants;
  models: typeof models;
  nativeLogin: typeof nativeLogin;
  notes: typeof notes;
  screenshots: typeof screenshots;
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
