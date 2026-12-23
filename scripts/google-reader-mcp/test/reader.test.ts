// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

import assert from "node:assert/strict";
import { test } from "node:test";
import { GoogleReader, MAX_CHARS, NOT_SHARED, ReaderError, parseLink } from "../src/reader.ts";
import { DOC, KEY, PRIVATE, SHEET, fakeGoogle, type Call } from "./fake-google.ts";

test("parseLink reads kind, id and gid", () => {
  assert.deepEqual(parseLink(SHEET), {
    kind: "sheet",
    id: "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms",
    gid: "0",
  });
  assert.equal(parseLink(DOC).kind, "doc");
  assert.throws(() => parseLink("https://example.com/x"), /not a Google Docs or Sheets link/);
  assert.throws(
    () => parseLink("https://drive.google.com/open?id=1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74"),
    /Drive file link/,
  );
  assert.throws(() => parseLink("nonsense"), ReaderError);
});

test("schema lists column letters, labels, types, row count and 15 sample rows", async () => {
  const out = await new GoogleReader(fakeGoogle()).schema(SHEET);
  assert.match(out, /250 rows, 2 columns \(1 empty columns hidden\)/);
  assert.doesNotMatch(out, /\n {2}C /);
  assert.match(out, /A {2}"Name" {2}string/);
  assert.match(out, /B {2}"Score" {2}number/);
  assert.match(out, /First 15 rows:/);
  assert.equal(out.split("\n").filter((l) => l.startsWith("| n")).length, 15);
  assert.doesNotMatch(out, /Tabs:/, "no key → no tab list");
});

test("schema with a key also lists tabs by name", async () => {
  const out = await new GoogleReader(fakeGoogle(), KEY).schema(SHEET);
  assert.match(out, /Tabs: Class Data \(gid 0\); Other \(gid 77\)/);
});

test("query passes gviz tq through and caps rows at 200", async () => {
  const calls: Call[] = [];
  const r = new GoogleReader(fakeGoogle(calls));
  const small = await r.query(SHEET, "select A, B limit 3");
  assert.equal(small.split("\n").length, 5);
  const u = new URL(calls[0].url);
  assert.equal(u.searchParams.get("tq"), "select A, B limit 3");
  assert.equal(u.searchParams.get("gid"), "0");
  const big = await r.query(SHEET, "select *");
  assert.match(big, /first 200 of 250 rows shown/);
  assert.equal(big.split("\n").filter((l) => l.startsWith("| n")).length, 200);
});

test("tab by title uses sheet=, by gid uses gid=", async () => {
  const calls: Call[] = [];
  const r = new GoogleReader(fakeGoogle(calls));
  await r.query(SHEET, "select A", "Other");
  await r.query(SHEET, "select A", "77");
  assert.equal(new URL(calls[0].url).searchParams.get("sheet"), "Other");
  assert.equal(new URL(calls[1].url).searchParams.get("gid"), "77");
});

test("query errors are short and never carry the key", async () => {
  const r = new GoogleReader(fakeGoogle(), KEY);
  await assert.rejects(r.query(SHEET, "selec garbage"), (e: Error) => {
    assert.match(e.message, /^query error: Invalid query: PARSE_ERROR/);
    assert.ok(!e.message.includes(KEY));
    assert.ok(!e.message.includes("more"), "only the first line");
    return true;
  });
  await assert.rejects(r.query(SHEET, "  "), /empty query/);
});

test("a private file gets the Anyone-with-the-link message", async () => {
  await assert.rejects(
    new GoogleReader(fakeGoogle()).schema(PRIVATE),
    (e: Error) => e.message === NOT_SHARED,
  );
  const redirected = async () => {
    const res = new Response("<html>login</html>", { headers: { "content-type": "text/html" } });
    Object.defineProperty(res, "url", {
      value: "https://accounts.google.com/ServiceLogin?continue=x",
    });
    return res;
  };
  await assert.rejects(
    new GoogleReader(redirected).outline(DOC),
    (e: Error) => e.message === NOT_SHARED,
  );
});

test("a rejected key is reported without the key", async () => {
  const r = new GoogleReader(fakeGoogle(), "AIzaWRONGKEY-zzzzzzzzzzzzzzzzzzzzzz");
  await assert.rejects(r.tabs(SHEET), (e: Error) => {
    assert.match(e.message, /Google rejected the API key/);
    assert.ok(!e.message.includes("AIzaWRONGKEY"));
    return true;
  });
});

test("network failure does not leak the URL (which holds the key)", async () => {
  const r = new GoogleReader(async () => {
    throw new TypeError(`fetch failed https://sheets.googleapis.com/?key=${KEY}`);
  }, KEY);
  await assert.rejects(r.tabs(SHEET), (e: Error) => e.message === "could not reach Google");
});

test("doc outline numbers sections; section reads by number or heading and caps at 50,000", async () => {
  const r = new GoogleReader(fakeGoogle());
  const outline = await r.outline(DOC);
  assert.match(outline, /0\. \(top\)/);
  assert.match(outline, /1\. Overview/);
  assert.match(outline, /2\. {3}Details/);
  assert.match(outline, /3\. Pricing/);
  assert.equal(await r.section(DOC, "3"), "# Pricing\nPrice list.");
  assert.equal(await r.section(DOC, "pricing"), "# Pricing\nPrice list.");
  const long = await r.section(DOC, "Details");
  assert.ok(long.length <= MAX_CHARS + 60);
  assert.match(long, /cut at 50,000 characters/);
  await assert.rejects(r.section(DOC, "nope"), /no section/);
});

test("sheet and doc tools refuse the other kind", async () => {
  const r = new GoogleReader(fakeGoogle());
  await assert.rejects(r.schema(DOC), /that link is a Google Doc/);
  await assert.rejects(r.outline(SHEET), /that link is a Google Sheet/);
});

test("with a key, docs export through Drive API; without, through docs.google.com", async () => {
  const withKey: Call[] = [];
  await new GoogleReader(fakeGoogle(withKey), KEY).outline(DOC);
  assert.match(
    withKey[0].url,
    /^https:\/\/www\.googleapis\.com\/drive\/v3\/files\/.+\/export\?mimeType=text%2Fmarkdown/,
  );
  const noKey: Call[] = [];
  await new GoogleReader(fakeGoogle(noKey)).outline(DOC);
  assert.match(noKey[0].url, /^https:\/\/docs\.google\.com\/document\/d\/.+\/export\?format=md$/);
});
