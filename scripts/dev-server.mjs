#!/usr/bin/env node
/**
 * Serves the popup harness over http.
 *
 * Vite handles the page and its modules; this adds the three things the popup
 * needs from a host and a browser cannot provide on its own:
 *
 *   /spec/*   the compiled spec collection, so completions are the real ones
 * /asset/*  the glyph set, so rows look right
 *   /api/*    filesystem and process access, so dynamic generators actually run
 *
 * Only ever bound to localhost, and only for development.
 */

import { createServer as createViteServer } from "vite";
import { spawn } from "node:child_process";
import fs from "node:fs";
import fsp from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const UI_ROOT = path.join(REPO_ROOT, "packages/autocomplete");
const ICONS = path.join(REPO_ROOT, "assets/icons");
const PORT = Number(process.env.PORT ?? 3124);

const SPEC_ROOTS = [
  path.join(process.env.HOME ?? "", ".config/figless/specs"),
  path.join(process.env.HOME ?? "", ".local/share/figless/specs"),
  path.join(REPO_ROOT, "dist/specs"),
];

const CWD = process.env.FIGLESS_HARNESS_CWD ?? REPO_ROOT;
/** Generators are real commands; cap them so a hung one does not wedge the page. */
const RUN_TIMEOUT_MS = 5000;

function readBody(request) {
  return new Promise((resolve, reject) => {
    let body = "";
    request.on("data", (chunk) => {
      body += chunk;
      if (body.length > 1_000_000) reject(new Error("body too large"));
    });
    request.on("end", () => resolve(body));
    request.on("error", reject);
  });
}

function json(response, value, status = 200) {
  const payload = JSON.stringify(value);
  response.writeHead(status, {
    "content-type": "application/json",
    "content-length": Buffer.byteLength(payload),
  });
  response.end(payload);
}

/** Reject anything that could climb out of a served root. */
function safeJoin(root, requested) {
  const resolved = path.resolve(root, "." + path.posix.normalize("/" + requested));
  return resolved.startsWith(path.resolve(root) + path.sep) || resolved === path.resolve(root)
    ? resolved
    : null;
}

function expandTilde(p) {
  return p.startsWith("~") ? path.join(process.env.HOME ?? "", p.slice(1)) : p;
}

async function serveSpec(requestPath, response) {
  const relative = requestPath.replace(/^\/spec\//, "");
  for (const root of SPEC_ROOTS) {
    const file = safeJoin(root, relative);
    if (!file) continue;
    try {
      const body = await fsp.readFile(file);
      response.writeHead(200, {
        "content-type": relative.endsWith(".json")
          ? "application/json"
          : "application/javascript",
        "access-control-allow-origin": "*",
        "cache-control": "no-store",
      });
      response.end(body);
      return true;
    } catch {
      /* try the next root */
    }
  }
  return false;
}

/**
 * The `fig:` asset scheme, over http.
 *
 * `/asset/icon?type=git`, `/asset/path/<path>` and `/asset/template?color=..`
 * mirror what AssetProvider.swift serves in the app. Path icons fall back to
 * the folder or file glyph rather than the real macOS icon: the harness is for
 * looking at layout and spacing, and the app is where the OS icons appear.
 */
async function serveAsset(url, response) {
  const rest = url.pathname.replace(/^\/asset\//, "");
  const [domain, ...tail] = rest.split("/");

  let name = "template";
  if (domain === "icon" || domain === "asset") {
    name = url.searchParams.get("type") ?? url.searchParams.get("asset") ?? "box";
  } else if (domain === "path") {
    const target = expandTilde(decodeURIComponent(tail.join("/")));
    let isDirectory = target.endsWith("/");
    try {
      isDirectory = (await fsp.stat(target)).isDirectory();
    } catch {
      /* keep the guess from the trailing slash */
    }
    name = isDirectory ? "folder" : "file";
  } else if (domain === "template") {
    name = "template";
  }

  const file = safeJoin(ICONS, `${path.basename(name)}.png`);
  const fallback = path.join(ICONS, "template.png");
  const target = file && fs.existsSync(file) ? file : fallback;
  try {
    const body = await fsp.readFile(target);
    response.writeHead(200, { "content-type": "image/png", "cache-control": "max-age=60" });
    response.end(body);
    return true;
  } catch {
    return false;
  }
}

function runCommand({ executable, arguments: args = [], cwd }) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      resolve(value);
    };

    let child;
    try {
      child = spawn(executable, args, {
        cwd: cwd && fs.existsSync(cwd) ? cwd : CWD,
        env: { ...process.env, TERM: "dumb", PAGER: "cat", GIT_PAGER: "cat", NO_COLOR: "1" },
        stdio: ["ignore", "pipe", "pipe"],
      });
    } catch (error) {
      finish({ stdout: "", stderr: String(error), exitCode: 127 });
      return;
    }

    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      if (stdout.length < 4_000_000) stdout += chunk;
    });
    child.stderr.on("data", (chunk) => {
      if (stderr.length < 1_000_000) stderr += chunk;
    });
    child.on("error", (error) =>
      finish({ stdout: "", stderr: String(error), exitCode: 127 }),
    );
    child.on("close", (code) => finish({ stdout, stderr, exitCode: code ?? 0 }));

    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      finish({ stdout, stderr: `timed out after ${RUN_TIMEOUT_MS}ms`, exitCode: 124 });
    }, RUN_TIMEOUT_MS);
    timer.unref?.();
  });
}

async function handleApi(action, request, response) {
  const body = JSON.parse((await readBody(request)) || "{}");

  switch (action) {
    case "read": {
      try {
        const text = await fsp.readFile(expandTilde(body.path), "utf8");
        json(response, { text });
      } catch (error) {
        json(response, { error: String(error) });
      }
      return;
    }
    case "list": {
      try {
        const dir = expandTilde(body.path);
        const entries = await fsp.readdir(dir, { withFileTypes: true });
        json(response, {
          names: entries.map((entry) => (entry.isDirectory() ? `${entry.name}/` : entry.name)),
        });
      } catch (error) {
        json(response, { error: String(error) });
      }
      return;
    }
    case "readlink": {
      try {
        json(response, { destination: await fsp.readlink(expandTilde(body.path)) });
      } catch (error) {
        json(response, { error: String(error) });
      }
      return;
    }
    case "run": {
      json(response, await runCommand(body));
      return;
    }
    default:
      json(response, { error: `unknown action '${action}'` }, 404);
  }
}

// Root is the package, not dev/, so postcss finds tailwind.config.js and the
// popup gets its real colours rather than unresolved utility classes.
const vite = await createViteServer({
  root: UI_ROOT,
  configFile: path.join(UI_ROOT, "vite.config.ts"),
  server: { middlewareMode: true, port: PORT },
  appType: "custom",
  resolve: { alias: { util: "util" } },
});

const server = (await import("node:http")).createServer(async (request, response) => {
  const url = new URL(request.url ?? "/", `http://localhost:${PORT}`);

  try {
    if (url.pathname.startsWith("/spec/")) {
      if (await serveSpec(url.pathname, response)) return;
      response.writeHead(404).end("spec not found");
      return;
    }
    if (url.pathname.startsWith("/asset/")) {
      if (await serveAsset(url, response)) return;
      response.writeHead(404).end("asset not found");
      return;
    }
    if (url.pathname.startsWith("/api/")) {
      await handleApi(url.pathname.slice(5), request, response);
      return;
    }

    if (url.pathname === "/" || url.pathname === "/index.html") {
      const template = await fsp.readFile(path.join(UI_ROOT, "dev/index.html"), "utf8");
      const html = (await vite.transformIndexHtml("/dev/index.html", template)).replace(
        "</head>",
        `<script>
          window.fig = { quiet: true, constants: ${JSON.stringify({
            version: "dev",
            home: process.env.HOME,
            user: process.env.USER,
            os: "macos",
            arch: process.arch,
            env: { PATH: process.env.PATH, HOME: process.env.HOME },
            defaultPath: process.env.PATH,
            newUriFormat: true,
            supportApiProto: false,
            specBaseUrl: `http://127.0.0.1:${PORT}/spec/`,
            assetBaseUrl: `http://127.0.0.1:${PORT}/asset/`,
          })} };
          window.__FIGLESS_CWD__ = ${JSON.stringify(CWD)};
        </script></head>`,
      );
      response.writeHead(200, { "content-type": "text/html" }).end(html);
      return;
    }

    vite.middlewares(request, response);
  } catch (error) {
    vite.ssrFixStacktrace?.(error);
    response.writeHead(500).end(String(error));
  }
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`figless popup harness: http://127.0.0.1:${PORT}/`);
  console.log(`  cwd for generators: ${CWD}`);
  console.log(`  try: http://127.0.0.1:${PORT}/?buffer=git%20`);
});
