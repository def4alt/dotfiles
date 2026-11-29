/**
 * Web Search Tool - modeled on opencode's websearch tool
 * (https://github.com/sst/opencode/blob/dev/packages/opencode/src/tool/websearch.ts)
 *
 * One tool, two MCP-based providers:
 *   - Exa (default):  https://mcp.exa.ai/mcp        (tool: web_search_exa)
 *   - Parallel (fallback): https://search.parallel.ai/mcp (tool: web_search)
 *
 * In auto mode (default) Exa is tried first; if it fails (network error,
 * non-OK response, timeout, or empty results) Parallel is used instead.
 * Override with the `provider` parameter or the PI_WEBSEARCH_PROVIDER /
 * OPENCODE_WEBSEARCH_PROVIDER environment variable.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { StringEnum } from "@earendil-works/pi-ai";
import { Type } from "typebox";

// ---------------------------------------------------------------------------
// Providers
// ---------------------------------------------------------------------------

const EXA_URL = process.env.EXA_API_KEY
  ? `https://mcp.exa.ai/mcp?exaApiKey=${encodeURIComponent(process.env.EXA_API_KEY)}`
  : "https://mcp.exa.ai/mcp";
const PARALLEL_URL = "https://search.parallel.ai/mcp";
const TIMEOUT_MS = 25_000;

type Provider = "exa" | "parallel";

function parallelAuthHeaders(): Record<string, string> {
  const headers: Record<string, string> = { "User-Agent": "pi-coding-agent" };
  if (process.env.PARALLEL_API_KEY) {
    headers.Authorization = `Bearer ${process.env.PARALLEL_API_KEY}`;
  }
  return headers;
}

// ---------------------------------------------------------------------------
// MCP client (JSON-RPC 2.0 tools/call, JSON or SSE response)
// ---------------------------------------------------------------------------

interface ParsedMcpResult {
  text: string;
  isError: boolean;
}

/** Extract the result text from an MCP tools/call response (direct JSON or SSE stream). */
export function parseResponse(body: string): ParsedMcpResult | undefined {
  const parsePayload = (payload: string): ParsedMcpResult | undefined => {
    const trimmed = payload.trim();
    if (!trimmed.startsWith("{")) return undefined;
    try {
      const data = JSON.parse(trimmed) as {
        result?: { content?: Array<{ type?: string; text?: string }>; isError?: boolean };
      };
      const text = data.result?.content?.find((item) => item.text)?.text;
      if (text === undefined) return undefined;
      return { text, isError: data.result?.isError ?? false };
    } catch {
      return undefined;
    }
  };

  const trimmed = body.trim();
  const direct = trimmed ? parsePayload(trimmed) : undefined;
  if (direct) return direct;

  for (const line of body.split("\n")) {
    if (!line.startsWith("data: ")) continue;
    const data = parsePayload(line.substring(6));
    if (data) return data;
  }
  return undefined;
}

interface McpCallArgs {
  url: string;
  tool: string;
  args: Record<string, unknown>;
  headers?: Record<string, string>;
  signal?: AbortSignal;
}

/** Call an MCP tools/call endpoint and return the extracted result text. */
async function callMcpTool({ url, tool, args, headers, signal }: McpCallArgs): Promise<string | undefined> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(new Error(`${tool} request timed out after ${TIMEOUT_MS}ms`)), TIMEOUT_MS);
  const onAbort = () => controller.abort();
  if (signal) {
    if (signal.aborted) controller.abort();
    else signal.addEventListener("abort", onAbort, { once: true });
  }

  try {
    const response = await fetch(url, {
      method: "POST",
      headers: {
        Accept: "application/json, text/event-stream",
        "Content-Type": "application/json",
        ...headers,
      },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: { name: tool, arguments: args },
      }),
      signal: controller.signal,
    });

    if (!response.ok) {
      throw new Error(`${tool} request failed with status ${response.status}`);
    }

    const parsed = parseResponse(await response.text());
    if (parsed?.isError) {
      throw new Error(`${tool} returned an error: ${parsed.text.slice(0, 300)}`);
    }
    return parsed?.text;
  } finally {
    clearTimeout(timeout);
    signal?.removeEventListener("abort", onAbort);
  }
}

// ---------------------------------------------------------------------------
// Tool
// ---------------------------------------------------------------------------

interface SearchParams {
  query: string;
  numResults?: number;
  type?: "auto" | "fast" | "deep";
  livecrawl?: "fallback" | "preferred";
  contextMaxCharacters?: number;
  provider?: "auto" | "exa" | "parallel";
}

function searchExa(params: SearchParams, signal?: AbortSignal) {
  return callMcpTool({
    url: EXA_URL,
    tool: "web_search_exa",
    args: {
      query: params.query,
      type: params.type ?? "auto",
      numResults: params.numResults ?? 8,
      livecrawl: params.livecrawl ?? "fallback",
      contextMaxCharacters: params.contextMaxCharacters,
    },
    signal,
  });
}

function searchParallel(params: SearchParams, signal?: AbortSignal) {
  return callMcpTool({
    url: PARALLEL_URL,
    tool: "web_search",
    args: {
      objective: params.query,
      search_queries: [params.query],
    },
    headers: parallelAuthHeaders(),
    signal,
  });
}

function selectProviders(params: SearchParams): Provider[] {
  const env = process.env.PI_WEBSEARCH_PROVIDER ?? process.env.OPENCODE_WEBSEARCH_PROVIDER;
  if (env === "exa" || env === "parallel") return [env];
  if (params.provider === "exa" || params.provider === "parallel") return [params.provider];
  // Default: Exa first, Parallel as fallback.
  return ["exa", "parallel"];
}

const providerLabel = (provider: Provider) => (provider === "parallel" ? "Parallel Web Search" : "Exa Web Search");

export default function (pi: ExtensionAPI) {
  pi.registerTool({
    name: "web_search",
    label: "Web Search",
    description: [
      "- Search the web using the configured web search provider - performs real-time web searches and can scrape content from specific URLs",
      "- Provides up-to-date information for current events and recent data",
      "- Supports configurable result counts and returns the content from the most relevant websites",
      "- Use this tool for accessing information beyond knowledge cutoff",
      "- Searches are performed automatically within a single API call",
      "",
      "Provider behavior: Exa is used by default and Parallel is used automatically as a fallback if Exa fails or returns no results. The `provider` parameter can force a specific provider.",
      "Usage notes:",
      "  - Live crawling modes: 'fallback' (backup if cached unavailable) or 'preferred' (prioritize live crawling)",
      "  - Search types: 'auto' (balanced), 'fast' (quick results), 'deep' (comprehensive search)",
      "  - Configurable context length for optimal LLM integration",
      "",
      `The current year is ${new Date().getFullYear()}. You MUST use this year when searching for recent information or current events`,
      `- Example: If the current year is ${new Date().getFullYear()} and the user asks for "latest AI news", search for "AI news ${new Date().getFullYear()}", NOT "AI news ${new Date().getFullYear() - 1}"`,
    ].join("\n"),
    promptSnippet: "Search the web (Exa by default, Parallel as fallback)",
    promptGuidelines: [
      "Use web_search for real-time information and current events instead of relying on training data.",
    ],
    parameters: Type.Object({
      query: Type.String({ description: "Web search query" }),
      numResults: Type.Optional(Type.Number({ description: "Number of search results to return (default: 8)" })),
      type: Type.Optional(
        StringEnum(["auto", "fast", "deep"] as const, {
          description: "Search type - 'auto': balanced search (default), 'fast': quick results, 'deep': comprehensive search",
        }),
      ),
      livecrawl: Type.Optional(
        StringEnum(["fallback", "preferred"] as const, {
          description:
            "Live crawl mode - 'fallback': use live crawling as backup if cached content unavailable, 'preferred': prioritize live crawling (default: 'fallback')",
        }),
      ),
      contextMaxCharacters: Type.Optional(
        Type.Number({ description: "Maximum characters for context string optimized for LLMs (default: 10000)" }),
      ),
      provider: Type.Optional(
        StringEnum(["auto", "exa", "parallel"] as const, {
          description: "Search provider - 'auto': Exa with Parallel fallback (default), 'exa': Exa only, 'parallel': Parallel only",
        }),
      ),
    }),

    async execute(toolCallId, params, signal, onUpdate) {
      const providers = selectProviders(params);

      let lastError: Error | undefined;

      for (const provider of providers) {
        if (signal?.aborted) {
          return { content: [{ type: "text", text: "Web search cancelled." }], details: { provider, cancelled: true } };
        }

        onUpdate?.({
          content: [{ type: "text", text: `${providerLabel(provider)}: ${params.query}` }],
          details: { provider, query: params.query, status: "searching" },
        });

        try {
          const result = provider === "exa" ? await searchExa(params, signal) : await searchParallel(params, signal);

          if (result) {
            return {
              content: [{ type: "text", text: result }],
              details: {
                provider,
                query: params.query,
                numResults: params.numResults ?? 8,
                type: params.type ?? "auto",
                livecrawl: params.livecrawl ?? "fallback",
                contextMaxCharacters: params.contextMaxCharacters,
                fallbackUsed: providers[0] !== provider,
              },
            };
          }
          lastError = new Error(`${providerLabel(provider)} returned no results`);
        } catch (error) {
          lastError = error instanceof Error ? error : new Error(String(error));
          if (providers.length === 1) throw lastError;
        }
      }

      throw new Error(`Web search failed: ${lastError?.message ?? "unknown error"}`);
    },
  });
}
