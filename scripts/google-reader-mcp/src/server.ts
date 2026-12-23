// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

// The five read-only MCP tools, matching the v1 Open WebUI tool.
import { McpServer } from "@modelcontextprotocol/server";
import { z } from "zod";
import { GoogleReader, ReaderError, type Fetch } from "./reader.ts";

const READ_ONLY = {
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: true,
} as const;
const link = z
  .string()
  .describe("A docs.google.com Sheets or Docs link shared as Anyone with the link");
const tab = z
  .string()
  .optional()
  .describe("Tab title or gid; default is the tab in the link, else the first tab");

export function buildServer(fetcher: Fetch, key: string): McpServer {
  const reader = new GoogleReader(fetcher, key);
  const server = new McpServer({ name: "google-reader", version: "2.0.0" });

  const run = async (fn: () => Promise<string>) => {
    try {
      return { content: [{ type: "text" as const, text: await fn() }] };
    } catch (e) {
      const msg = e instanceof ReaderError ? e.message : "internal error reading the file";
      return {
        content: [{ type: "text" as const, text: "error: " + reader.scrub(msg) }],
        isError: true,
      };
    }
  };

  server.registerTool(
    "google_sheet_tabs",
    {
      title: "List sheet tabs",
      description:
        "List the tabs (title and gid) of a Google Sheet. Without a server API key only the tab in the link is known.",
      inputSchema: z.object({ link }),
      annotations: READ_ONLY,
    },
    async ({ link }) =>
      run(async () =>
        key
          ? (await reader.tabs(link)).map((t) => `${t.title} (gid ${t.gid})`).join("\n")
          : `This server has no Google API key, so tab names are unknown. The link points at gid ${(await reader.tabs(link))[0].gid}; ` +
            "pass another tab's gid (from its URL, #gid=…) as the tab argument.",
      ),
  );

  server.registerTool(
    "google_sheet_schema",
    {
      title: "Sheet tab schema",
      description:
        "Call this first for any Google Sheet: lists the tab's columns with their query letters (A, B, …), " +
        "header labels and types, the row count and 15 sample rows.",
      inputSchema: z.object({ link, tab }),
      annotations: READ_ONLY,
    },
    async ({ link, tab }) => run(() => reader.schema(link, tab ?? "")),
  );

  server.registerTool(
    "google_sheet_query",
    {
      title: "Query a sheet tab",
      description:
        "Run a Google Visualization (gviz) query on one tab, e.g. `select A, sum(D) where C > 10 group by A order by sum(D) desc`. " +
        "Refer to columns by letter from google_sheet_schema, not by header text. Returns at most 200 rows: " +
        "aggregate or filter instead of selecting everything. Read-only.",
      inputSchema: z.object({
        link,
        query: z.string().describe("gviz query, e.g. select A, B where C = 'x'"),
        tab,
      }),
      annotations: READ_ONLY,
    },
    async ({ link, query, tab }) => run(() => reader.query(link, query, tab ?? "")),
  );

  server.registerTool(
    "google_doc_outline",
    {
      title: "Doc outline",
      description:
        "List a Google Doc's numbered headings with section sizes. Call before google_doc_section.",
      inputSchema: z.object({ link }),
      annotations: READ_ONLY,
    },
    async ({ link }) => run(() => reader.outline(link)),
  );

  server.registerTool(
    "google_doc_section",
    {
      title: "Doc section",
      description:
        "Read one section of a Google Doc as Markdown, by number or heading from google_doc_outline (max 50,000 characters).",
      inputSchema: z.object({
        link,
        section: z.string().describe("Section number or heading text"),
      }),
      annotations: READ_ONLY,
    },
    async ({ link, section }) => run(() => reader.section(link, section)),
  );

  return server;
}
