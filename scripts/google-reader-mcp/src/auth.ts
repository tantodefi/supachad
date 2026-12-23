// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

// Bearer-token check for the Worker; kept separate so Node tests can load it.
export interface Env {
  MCP_BEARER_TOKEN?: string;
  GOOGLE_API_KEY?: string;
  ALLOWED_HOSTNAMES?: string;
}

const enc = new TextEncoder();

// Constant-time compare via SHA-256 digests (equal length, no early exit).
export async function tokenMatches(given: string, expected: string): Promise<boolean> {
  const [a, b] = await Promise.all(
    [given, expected].map(
      async (s) => new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(s))),
    ),
  );
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

export async function authorize(request: Request, env: Env): Promise<Response | null> {
  const expected = env.MCP_BEARER_TOKEN ?? "";
  if (expected.length < 16) {
    return Response.json(
      { error: "server not configured: set the MCP_BEARER_TOKEN secret" },
      { status: 503 },
    );
  }
  const m = /^Bearer\s+(.+)$/i.exec(request.headers.get("authorization") ?? "");
  if (!m || !(await tokenMatches(m[1].trim(), expected))) {
    return Response.json(
      { error: "unauthorized" },
      { status: 401, headers: { "www-authenticate": 'Bearer realm="google-reader"' } },
    );
  }
  return null;
}
