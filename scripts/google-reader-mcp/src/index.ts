// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

// Cloudflare Worker: read-only Google Sheets/Docs MCP server at /mcp
// (stateless Streamable HTTP). Every request needs `Authorization: Bearer
// <MCP_BEARER_TOKEN>`. GOOGLE_API_KEY is optional and only lists tabs by name.
import { createMcpHandler } from "agents/mcp/server";
import { authorize, type Env } from "./auth.ts";
import { buildServer } from "./server.ts";

export default {
  async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname !== "/mcp") return new Response("not found", { status: 404 });
    if (request.method === "OPTIONS") return new Response(null, { status: 204 });
    const denied = await authorize(request, env);
    if (denied) return denied;
    const key = env.GOOGLE_API_KEY ?? "";
    const allowed = (env.ALLOWED_HOSTNAMES ?? "")
      .split(",")
      .map((h) => h.trim())
      .filter(Boolean);
    const handler = createMcpHandler(() => buildServer((u, init) => fetch(u, init), key), {
      route: "/mcp",
      corsOptions: false,
      ...(allowed.length ? { allowedHostnames: allowed } : {}),
    });
    return handler(request, env, ctx);
  },
} satisfies ExportedHandler<Env>;
