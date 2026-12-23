// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

// A fake Google for the tests: answers gviz, Sheets API and doc export URLs.
export const SHEET =
  "https://docs.google.com/spreadsheets/d/1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms/edit#gid=0";
export const DOC =
  "https://docs.google.com/document/d/195j9eDD3ccgjQRttHhJPymLJUCOUjs-jmwTrekvdjFE/edit";
export const PRIVATE =
  "https://docs.google.com/spreadsheets/d/1PRIVATEPRIVATEPRIVATEPRIVATEPRIVATE/edit";
export const KEY = "AIzaFAKEKEY-0123456789abcdefghij";

export const DOC_MD = [
  "Intro line",
  "# Overview",
  "Some text.",
  "## Details",
  "x".repeat(60_000),
  "# Pricing",
  "Price list.",
].join("\n");

function gviz(obj: unknown): string {
  return "/*O_o*/\ngoogle.visualization.Query.setResponse(" + JSON.stringify(obj) + ");";
}

const COLS = [
  { id: "A", label: "Name", type: "string" },
  { id: "B", label: "Score", type: "number" },
  { id: "C", label: "", type: "string" },
];
const ROWS = Array.from({ length: 250 }, (_, i) => ({
  c: [{ v: `n${i}` }, { v: i, f: String(i) }],
}));

export type Call = { url: string };

export function fakeGoogle(calls: Call[] = []) {
  return async (url: string): Promise<Response> => {
    calls.push({ url });
    const u = new URL(url);
    const page = (body: string, status = 200, type = "text/html") =>
      new Response(body, { status, headers: { "content-type": type } });
    if (url.includes("1PRIVATE")) return page("<!DOCTYPE html><html>sign in</html>", 401);
    if (u.pathname.endsWith("/gviz/tq")) {
      const tq = u.searchParams.get("tq") ?? "";
      if (u.searchParams.get("sheet") === "Missing") {
        return page(
          gviz({
            status: "error",
            errors: [{ reason: "invalid_query", detailed_message: "Invalid query: NO_SUCH_SHEET" }],
          }),
          200,
          "application/javascript",
        );
      }
      if (tq.startsWith("selec ")) {
        return page(
          gviz({
            status: "error",
            errors: [
              {
                reason: "invalid_query",
                detailed_message: `Invalid query: PARSE_ERROR key=${KEY}\nmore`,
              },
            ],
          }),
          200,
          "application/javascript",
        );
      }
      const rows = tq.includes("limit 3") ? ROWS.slice(0, 3) : ROWS;
      return page(
        gviz({ status: "ok", table: { cols: COLS, rows } }),
        200,
        "application/javascript",
      );
    }
    if (u.hostname === "sheets.googleapis.com") {
      if (u.searchParams.get("key") !== KEY) {
        return page(
          JSON.stringify({
            error: {
              message: `API key not valid. Please pass a valid API key. ${u.searchParams.get("key")}`,
            },
          }),
          400,
          "application/json",
        );
      }
      return page(
        JSON.stringify({
          sheets: [
            { properties: { sheetId: 0, title: "Class Data", gridProperties: { rowCount: 1000 } } },
            { properties: { sheetId: 77, title: "Other" } },
          ],
        }),
        200,
        "application/json",
      );
    }
    if (url.includes("/document/d/") || u.hostname === "www.googleapis.com") {
      return page(DOC_MD, 200, "text/x-markdown");
    }
    return page("not found", 404);
  };
}
